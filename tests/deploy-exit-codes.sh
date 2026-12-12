#!/usr/bin/env bash
# Checks that the deploy scripts exit non-zero wherever they stop, and zero on
# success, without touching the VPS or a node:
#
#   bash tests/deploy-exit-codes.sh
#
# Runs bin/vps-deploy.sh, bin/vps-rollback.sh, bin/node-deploy.sh and
# bin/home-desktop-deploy.sh from a throwaway Git repository (a copy of bin/ and
# lib/ on a branch main that tracks a fake origin/main) with stub ssh, nix,
# sops, curl and sleep on PATH. FAIL names the stub steps that fail in a case.
# Needs Linux with Nix and a NixOS system closure in the store (for the stub
# build output); reads no secrets.
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
real_git=$(command -v git)
system_path=$(readlink -e /run/current-system 2>/dev/null || true)
[[ $system_path == /nix/store/* && -x $system_path/bin/switch-to-configuration ]] ||
  { echo 'skip: needs a NixOS system closure at /run/current-system' >&2; exit 77; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sandbox=$work/repo
stubs=$work/stubs
mkdir -p "$sandbox" "$stubs" "$work/state"

# --- sandbox repository ----------------------------------------------------
cp -R "$repo/bin" "$repo/lib" "$repo/.gitignore" "$sandbox/"
mkdir -p "$sandbox/containers/demo" "$sandbox/nodes/demo-node" "$sandbox/hosts/home_desktop"
printf 'sops: placeholder, decrypted only by the stub\n' > "$sandbox/containers/demo/secrets.yaml"
printf '{ }\n' > "$sandbox/nodes/demo-node/default.nix"
printf 'creation_rules: []\n' > "$sandbox/.sops.yaml"
: > "$sandbox/nodes/ssh_config"           # ignored by .gitignore, as in a real clone
: > "$sandbox/hosts/home_desktop/ssh_config"
printf 'AGE-SECRET-KEY-STUB\n' > "$work/age.txt"
sgit() {
  "$real_git" -C "$sandbox" -c user.name=test -c user.email=test@example.invalid \
    -c commit.gpgsign=false "$@"
}
sgit init -q -b main
sgit add -A
sgit commit -q -m sandbox
sgit remote add origin https://github.com/oriom-dev/podman-cluster-config.git
sgit update-ref refs/remotes/origin/main HEAD
sgit branch -q --set-upstream-to=origin/main main

# --- stubs -------------------------------------------------------------------
# failing KEY: true when the case lists KEY in FAIL.
cat > "$stubs/lib.sh" <<'EOF'
failing() { [[ " ${FAIL:-} " == *" $1 "* ]]; }
log() { printf '%s\n' "$*" >> "$STUB_LOG"; }
EOF

cat > "$stubs/git" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  if [[ \$arg == ls-remote ]]; then
    printf '%s\trefs/heads/main\n' "\$("$real_git" -C "$sandbox" rev-parse HEAD)"
    exit 0
  fi
done
exec "$real_git" "\$@"
EOF

cat > "$stubs/sops" <<'EOF'
#!/usr/bin/env bash
source "$STUB_DIR/lib.sh"
failing decrypt && { echo 'stub sops: cannot decrypt' >&2; exit 128; }
failing placeholder && { printf 'EXAMPLE_TOKEN=__SET_ME_EXAMPLE_TOKEN__\n'; exit 0; }
printf 'EXAMPLE_TOKEN=stub\n'
EOF

cat > "$stubs/nix" <<'EOF'
#!/usr/bin/env bash
source "$STUB_DIR/lib.sh"
args=" $* "
case "$args" in
  *' flake check '*) log 'nix flake check'; ! failing check ;;
  *' build '*)
    log 'nix build'
    failing build && { echo 'stub nix: build failed' >&2; exit 1; }
    printf '%s\n' "$STUB_SYSTEM" ;;
  *' copy '*) log 'nix copy'; ! failing copy ;;
  *' shell '*' --command nixos-rebuild '*)
    action=${args#* --command nixos-rebuild }
    action=${action%% *}
    log "nixos-rebuild $action"
    ! failing "rebuild-$action" ;;
  *) echo "stub nix: unexpected call: $*" >&2; exit 99 ;;
esac
EOF

# run_remote pipes a script into `ssh TARGET bash -s -- ARGS`: name the step
# after the script it sends and its first argument.
cat > "$stubs/ssh" <<'EOF'
#!/usr/bin/env bash
source "$STUB_DIR/lib.sh"
script=
[[ -p /dev/stdin ]] && script=$(cat)
args=" $* "
step=
case "$script" in
  *'test_deploy()'*) step=deploy-${args#* bash -s -- }; step=${step%% *} ;;
  *'test_rollback()'*) step=rollback-${args#* bash -s -- }; step=${step%% *} ;;
  *'recover accepts no arguments'*) step=recover ;;
  *'stage requires the system path'*) step=stage ;;
esac
if [[ -z $step ]]; then
  case "$args" in
    *' true ') step=connect ;;
    *is-system-running*) step=health ;;
    *switch-to-configuration*) step=restore ;;
    *) echo "stub ssh: unexpected call: $*" >&2; exit 99 ;;
  esac
fi
log "ssh $step"
if failing "$step"; then
  echo "stub ssh: $step failed" >&2
  [[ $step == connect ]] && exit 255
  exit 1
fi
[[ $step == health ]] && printf 'system=running\n'
exit 0
EOF

cat > "$stubs/curl" <<'EOF'
#!/usr/bin/env bash
source "$STUB_DIR/lib.sh"
failing external-health && { echo 'stub curl: connection refused' >&2; exit 7; }
url=${*: -1}
case "$*" in
  *--write-out*)
    case "$url" in
      https://appview.oriom.dev/) printf 303 ;;
      https://mc.oriom.dev/api/v1/authorize) printf 403 ;;
      *) printf 200 ;;
    esac ;;
  *'--output /dev/null'*) ;;
  *)
    case "$url" in
      https://pds.oriom.dev/health) printf '{"ok": true}\n' ;;
      https://hello.oriom.dev/) printf 'hello from kagoya-vps\n' ;;
      *) printf 'OK\n' ;;
    esac ;;
esac
EOF

printf '#!/usr/bin/env bash\nexit 0\n' > "$stubs/sleep"
chmod +x "$stubs"/git "$stubs"/sops "$stubs"/nix "$stubs"/ssh "$stubs"/curl "$stubs"/sleep

# --- cases -------------------------------------------------------------------
failures=0
total=0

# check EXPECT FAIL SCRIPT ARGS...: EXPECT is 0 or nonzero.
check() {
  local expect=$1 fail=$2 status=0
  shift 2
  total=$((total + 1))
  : > "$work/stub.log"
  env PATH="$stubs:$PATH" STUB_DIR="$stubs" STUB_LOG="$work/stub.log" \
    STUB_SYSTEM="$system_path" FAIL="$fail" ORIOM_VPS_ENV=1 \
    XDG_STATE_HOME="$work/state" SOPS_AGE_KEY_FILE="$work/age.txt" \
    bash "$sandbox/bin/$1" "${@:2}" < /dev/null > "$work/out" 2>&1 || status=$?
  if [[ $expect == 0 && $status -eq 0 ]] || [[ $expect == nonzero && $status -ne 0 ]]; then
    printf 'ok   %-24s fail=%-28s exit=%s\n' "$1" "${fail:-none}" "$status"
  else
    printf 'FAIL %-24s fail=%-28s exit=%s (expected %s)\n' "$1" "${fail:-none}" "$status" "$expect"
    sed 's/^/     | /' "$work/out"
    failures=$((failures + 1))
  fi
}

# recovered STEP: the last case ran the automatic recovery on the VPS.
recovered() {
  total=$((total + 1))
  if grep -qx 'ssh recover' "$work/stub.log"; then
    printf 'ok   automatic recovery ran after %s\n' "$1"
  else
    printf 'FAIL automatic recovery did not run after %s\n' "$1"
    failures=$((failures + 1))
  fi
}

vps=(--yes operator@vps.invalid -o StrictHostKeyChecking=yes)
check 0       ''                      vps-deploy.sh "${vps[@]}"
check nonzero 'decrypt'               vps-deploy.sh "${vps[@]}"
check nonzero 'placeholder'           vps-deploy.sh "${vps[@]}"
check nonzero 'decrypt'               vps-build.sh
check nonzero 'check'                 vps-deploy.sh "${vps[@]}"
check nonzero 'build'                 vps-deploy.sh "${vps[@]}"
check nonzero 'connect'               vps-deploy.sh "${vps[@]}"
check nonzero 'copy'                  vps-deploy.sh "${vps[@]}"
check nonzero 'stage'                 vps-deploy.sh "${vps[@]}"
check nonzero 'deploy-test'           vps-deploy.sh "${vps[@]}"
recovered deploy-test
check nonzero 'external-health'       vps-deploy.sh "${vps[@]}"
recovered external-health
check nonzero 'deploy-switch'         vps-deploy.sh "${vps[@]}"
check nonzero 'deploy-complete'       vps-deploy.sh "${vps[@]}"
check nonzero 'deploy-test recover'   vps-deploy.sh "${vps[@]}"
check nonzero ''                      vps-deploy.sh operator@vps.invalid  # no --yes, no terminal

check 0       ''                      vps-rollback.sh "${vps[@]}"
check nonzero 'connect rollback-test' vps-rollback.sh "${vps[@]}"
check nonzero 'external-health'       vps-rollback.sh "${vps[@]}"
recovered external-health
check nonzero 'rollback-complete'     vps-rollback.sh "${vps[@]}"

for script in node-deploy.sh home-desktop-deploy.sh; do
  args=()
  [[ $script == node-deploy.sh ]] && args=(demo-node)
  check 0       ''                    "$script" "${args[@]}"
  check nonzero 'rebuild-test'        "$script" "${args[@]}"
  check nonzero 'health'              "$script" "${args[@]}"
  check nonzero 'health restore'      "$script" "${args[@]}"
  check nonzero 'rebuild-switch'      "$script" "${args[@]}"
  check 0       ''                    "$script" "${args[@]}" status
  check nonzero 'health'              "$script" "${args[@]}" status
done
check nonzero ''                      node-deploy.sh not-registered

echo "$((total - failures))/$total passed"
(( failures == 0 ))
