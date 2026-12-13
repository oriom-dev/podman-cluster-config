#!/usr/bin/env bash
# The management terminal (WSL NixOS on desktop-1) on the Headscale tailnet as
# tag:admin, only while it is needed. tailscaled runs as the current user in
# userspace-networking mode: no root, no TUN device, nothing added to the global
# NixOS configuration and nothing on Windows. SSH reaches the nodes through
# `tailscale nc` (bin/win-agent-bridge.sh proxy, nodes/ssh_config).
#
#   bin/admin-tailnet.sh up        start; the first time it asks for a tag:admin key
#   bin/admin-tailnet.sh status
#   bin/admin-tailnet.sh down      stop (the login stays in the state directory)
#
# First login: the owner issues a key on the VPS and pipes it in, so it is never
# printed:  bin/node-preauth.sh tag:admin --stdout | bin/admin-tailnet.sh up
#
# `up` starts tailscaled with every descriptor above stderr closed, so running it
# under a deploy lock (`flock LOCK cmd`) does not keep the lock after cmd ends
# (tests/admin-tailnet-fds.sh). Other long-lived processes started under a lock
# need the same care: prefer `flock -o LOCK cmd`, which keeps the lock out of cmd.
#
# Needs tailscale and tailscaled: outside the devShell the script re-runs itself
# under `nix shell` with the repository's nixpkgs.
set -euo pipefail

if ! command -v tailscaled >/dev/null || ! command -v tailscale >/dev/null; then
  [[ -z ${ADMIN_TAILNET_REEXEC:-} ]] || { echo 'tailscaled not found' >&2; exit 1; }
  repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
  ADMIN_TAILNET_REEXEC=1 exec nix shell --inputs-from "$repo" nixpkgs#tailscale \
    --command "$repo/bin/admin-tailnet.sh" "$@"
fi

state=${XDG_STATE_HOME:-$HOME/.local/state}/oriom-admin-tailnet
socket=${ADMIN_TAILNET_SOCKET:-${XDG_RUNTIME_DIR:-/tmp}/oriom-admin-tailnet.sock}
login_server=${HEADSCALE_URL:-https://headscale.oriom.dev}
hostname=${ADMIN_TAILNET_HOSTNAME:-admin-desktop1}
ts() { tailscale --socket="$socket" "$@"; }

running() { [[ -S $socket ]] && ts status --json >/dev/null 2>&1; }

close_inherited_fds() { # every descriptor above stderr, in the calling (sub)shell
  local fd
  for fd in /proc/self/fd/*; do
    fd=${fd##*/}
    [[ $fd =~ ^[0-9]+$ ]] && ((fd > 2)) && eval "exec $fd>&-"
  done
  return 0
}

case ${1:-} in
  up)
    install -d -m 0700 "$state"
    if ! running; then
      rm -f "$socket"
      # The daemon outlives this script, so it must not keep a descriptor it
      # inherited: a caller's `flock` lock (fd 3 and up) would stay held until
      # `down`, and every later deploy would wait for it.
      (
        close_inherited_fds
        exec setsid tailscaled --tun=userspace-networking --statedir="$state" --socket="$socket" \
          --port=0 >"$state/tailscaled.log" 2>&1 < /dev/null
      ) &
      echo $! > "$state/tailscaled.pid"
      for _ in $(seq 50); do running && break; sleep 0.2; done
      running || { echo "tailscaled did not start; see $state/tailscaled.log" >&2; exit 1; }
    fi
    backend=$(ts status --json | sed -n 's/.*"BackendState": *"\([A-Za-z]*\)".*/\1/p' | head -n 1)
    opts=(--login-server="$login_server" --hostname="$hostname" --accept-dns=false
          --accept-routes=false --shields-up)
    if [[ $backend != Running ]]; then
      # Logged in before: just connect again. Otherwise a key is needed.
      if [[ $backend == NeedsLogin || $backend == NoState ]] || ! ts up "${opts[@]}" --timeout=20s; then
        if [[ -t 0 ]]; then
          read -rsp 'tag:admin pre-auth key (input hidden): ' key; echo
        else
          read -r key || true
        fi
        [[ -n $key ]] || { echo 'no tag:admin key received (did bin/node-preauth.sh fail?)' >&2; exit 1; }
        f=$(mktemp); trap 'rm -f "$f"' EXIT
        printf '%s' "$key" > "$f"; unset key
        ts up "${opts[@]}" --auth-key="file:$f" --timeout=60s
      fi
    fi
    echo "admin tailnet up: $(ts ip -4)"
    ;;
  status)
    running || { echo 'down'; exit 1; }
    ts status
    ;;
  down)
    if [[ -f $state/tailscaled.pid ]]; then
      kill "$(cat "$state/tailscaled.pid")" 2>/dev/null || true
      rm -f "$state/tailscaled.pid"
    fi
    rm -f "$socket"
    echo 'admin tailnet down'
    ;;
  *)
    echo 'usage: admin-tailnet.sh up | status | down' >&2
    exit 2
    ;;
esac
