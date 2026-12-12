#!/usr/bin/env bash
# Lets ssh in WSL use the keys held by the Windows OpenSSH agent, only while that
# ssh runs. Nothing stays running and nothing is registered on Windows: each agent
# connection starts bin/win-agent-pipe.ps1 through WSL interop, and the listener
# dies with the ssh that started it.
#
#   ProxyCommand  <repo>/bin/win-agent-bridge.sh proxy %h %p %r
#   IdentityAgent ${XDG_RUNTIME_DIR}/win-agent/%r@%h_%p
#       Used by nodes/ssh_config: starts the bridge, then carries the SSH
#       connection itself over the admin tailnet (bin/admin-tailnet.sh). The TCP
#       connection leaves from WSL, not from Windows: the node VMs have no inbound
#       exception for the Windows host (10.250.0.1).
#   ProxyCommand  <repo>/bin/win-agent-bridge.sh tailnet %h %p
#       Only the admin tailnet, no bridge: for a key held by the WSL ssh-agent
#       (the owner's ML-DSA-44+Ed25519 key, nodes/README.md).
#   bin/win-agent-bridge.sh check
#       Lists the keys the Windows agent offers through the bridge (ssh-add -l).
#
# Needs socat and, for `proxy`, tailscale (both in the devShell: nix develop).
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# Passed inline (-EncodedCommand, UTF-16LE base64): no file is copied to Windows.
relay=$(grep -v '^#' "$repo/bin/win-agent-pipe.ps1" | iconv -f UTF-8 -t UTF-16LE | base64 -w 0)
dir=${XDG_RUNTIME_DIR:-/tmp/win-agent-$UID}/win-agent
powershell=${WIN_POWERSHELL:-/mnt/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe}

start_bridge() { # SOCKET: listen until this script exits
  bridge_sock=$1
  install -d -m 0700 "$dir"
  # Another ssh to the same target may already have a live bridge on this path.
  if [[ -S $bridge_sock ]] && socat -u OPEN:/dev/null UNIX-CONNECT:"$bridge_sock" 2>/dev/null; then
    return
  fi
  rm -f "$bridge_sock"
  socat UNIX-LISTEN:"$bridge_sock",fork,umask=0077 \
    EXEC:"$repo/bin/win-agent-bridge.sh relay" \
    2>/dev/null &
  bridge_pid=$!
  trap 'kill "$bridge_pid" 2>/dev/null; wait "$bridge_pid" 2>/dev/null; rm -f "$bridge_sock"' EXIT
  for _ in $(seq 50); do
    [[ -S $bridge_sock ]] && return
    sleep 0.1
  done
  echo 'win-agent-bridge: the bridge did not start' >&2
  exit 1
}

tailnet_nc() { # HOST PORT over the admin tailnet (bin/admin-tailnet.sh)
  local ts_socket=${ADMIN_TAILNET_SOCKET:-${XDG_RUNTIME_DIR:-/tmp}/oriom-admin-tailnet.sock}
  [[ -S $ts_socket ]] || { echo 'win-agent-bridge: the admin tailnet is down (bin/admin-tailnet.sh up)' >&2; exit 1; }
  tailscale --socket="$ts_socket" nc "$1" "$2"
}

case ${1:-} in
  proxy)
    [[ $# -eq 4 ]] || { echo 'usage: win-agent-bridge.sh proxy HOST PORT USER' >&2; exit 2; }
    host=$2 port=$3 user=$4
    # No colon in the socket name: socat reads it as a parameter separator.
    start_bridge "$dir/${user}@${host}_${port}"
    # Not exec: the trap must stop the bridge when the connection ends.
    tailnet_nc "$host" "$port"
    ;;
  tailnet)
    [[ $# -eq 3 ]] || { echo 'usage: win-agent-bridge.sh tailnet HOST PORT' >&2; exit 2; }
    tailnet_nc "$2" "$3"
    ;;
  relay) # one agent connection on stdin/stdout, started by the socat above
    exec "$powershell" -NoProfile -NonInteractive -EncodedCommand "$relay" 2>/dev/null
    ;;
  check)
    start_bridge "$dir/check-$$"
    SSH_AUTH_SOCK="$dir/check-$$" ssh-add -l
    ;;
  *)
    echo 'usage: win-agent-bridge.sh proxy HOST PORT USER | tailnet HOST PORT | check' >&2
    exit 2
    ;;
esac
