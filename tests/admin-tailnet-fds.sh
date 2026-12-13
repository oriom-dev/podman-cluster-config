#!/usr/bin/env bash
# Checks that `bin/admin-tailnet.sh up` run under a deploy lock does not leave
# the lock held by the tailscaled it starts (the daemon outlives the deploy):
#
#   bash tests/admin-tailnet-fds.sh
#
# Uses stub tailscaled/tailscale on PATH (the stub daemon is a socat listener on
# the control socket), so it needs Linux, flock and socat (nix develop), and
# touches no tailnet.
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
command -v socat >/dev/null || { echo 'skip: needs socat (nix develop)' >&2; exit 77; }
command -v flock >/dev/null || { echo 'skip: needs flock' >&2; exit 77; }

work=$(mktemp -d)
stubs=$work/stubs
mkdir -p "$stubs" "$work/state"
export XDG_STATE_HOME=$work/state ADMIN_TAILNET_SOCKET=$work/ts.sock PATH=$stubs:$PATH
script=$repo/bin/admin-tailnet.sh
pidfile=$work/state/oriom-admin-tailnet/tailscaled.pid
lock=$work/deploy.lock
# shellcheck disable=SC2329 # run by the trap
cleanup() {
  [[ -f $pidfile ]] && kill "$(cat "$pidfile")" 2>/dev/null
  rm -rf "$work"
}
trap cleanup EXIT

cat > "$stubs/tailscaled" <<'EOF'
#!/usr/bin/env bash
for a; do [[ $a == --socket=* ]] && sock=${a#--socket=}; done
exec socat UNIX-LISTEN:"$sock",fork SYSTEM:true
EOF
cat > "$stubs/tailscale" <<'EOF'
#!/usr/bin/env bash
sock=${1#--socket=}; shift
case $1 in
  status) [[ -S $sock ]] && echo '{ "BackendState": "Running" }' ;;
  ip) echo 100.64.0.9 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$stubs/tailscaled" "$stubs/tailscale"

failed=0
check() { # NAME: the lock is free again and the daemon still runs without it
  local name=$1 pid
  pid=$(cat "$pidfile")
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "FAIL $name: the daemon is not running"; failed=1; return
  fi
  local fd
  for fd in "/proc/$pid"/fd/*; do
    if [[ $(readlink "$fd") == "$lock" ]]; then
      echo "FAIL $name: the daemon holds the lock file open (fd ${fd##*/})"; failed=1
    fi
  done
  if flock -n -w 0 "$lock" true; then
    echo "ok   $name"
  else
    echo "FAIL $name: the lock is still held after the caller exited"; failed=1
  fi
  "$script" down >/dev/null
}

# 1. The lock on a descriptor of the caller's shell (exec 9>lock; flock 9).
(
  exec 9>"$lock"
  flock 9
  "$script" up >/dev/null
)
check 'up inside ( flock 9 ) 9>lock'

# 2. flock(1) running the command (it passes its descriptor on without -o).
flock "$lock" "$script" up >/dev/null
check 'flock LOCK admin-tailnet.sh up'

# 3. A deploy script that brings the tailnet up on the way (bash -c under flock).
# shellcheck disable=SC2016 # $1 is expanded by the inner bash
flock "$lock" bash -c '"$1" up >/dev/null; echo deployed >/dev/null' _ "$script"
check 'flock LOCK bash -c "admin-tailnet.sh up; ..."'

exit "$failed"
