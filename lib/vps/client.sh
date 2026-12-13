#!/usr/bin/env bash

# Functions run inside $(...) (release_commit, build_system) keep set -e, so a
# failed step there stops the command substitution instead of being skipped.
shopt -s inherit_errexit

LIB_DIR=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
REPO_ROOT=$(CDPATH='' cd -- "$LIB_DIR/../.." && pwd -P)
readonly REPO_ROOT
readonly REMOTE_DIR="$LIB_DIR/remote"
readonly LOCAL_STATE_DIR=${XDG_STATE_HOME:-"$HOME/.local/state"}/oriom-vps
readonly BUILD_DIR="$REPO_ROOT/build"
readonly RESULT_LINK="$BUILD_DIR/kagoya-vps"

VPS_TARGET=
NIX_SSH_OPTIONS=
SSH_OPTIONS=()
# shellcheck source=bin/lib/ssh-kex.sh
. "$REPO_ROOT/bin/lib/ssh-kex.sh"

fail() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

note() {
  printf '==> %s\n' "$*" >&2
}

enter_vps_environment() {
  local script=$1
  shift
  [[ $(uname -s) == Linux ]] || fail 'run this command from Linux or WSL'
  case "$REPO_ROOT" in
    /mnt/*) fail 'clone the repository into the native WSL filesystem before building' ;;
  esac
  [[ ${ORIOM_VPS_ENV:-0} == 1 ]] && return
  command -v nix >/dev/null 2>&1 || fail 'Nix is required'
  exec nix \
    --extra-experimental-features 'nix-command flakes' \
    shell --no-update-lock-file --no-write-lock-file \
    --builders '' "$REPO_ROOT#vps" \
    --command env ORIOM_VPS_ENV=1 bash "$script" "$@"
}

require_local_environment() {
  git -C "$REPO_ROOT" rev-parse --is-inside-work-tree >/dev/null
  [[ -f $REMOTE_DIR/host.sh ]] || fail 'missing VPS support files'
}

# Nix builds from the working tree, so a CRLF checkout ships broken scripts.
require_lf_worktree() {
  local crlf
  crlf=$(git -C "$REPO_ROOT" ls-files --eol | awk '$2 ~ /crlf/ {print $NF}')
  [[ -z $crlf ]] || fail "working tree has CRLF files (set core.autocrlf=false and re-checkout): $(head -3 <<<"$crlf" | tr '\n' ' ')"
}

# Refuse to release while a secret still holds a `__SET_ME_*__` placeholder.
# Prints only file and variable names, never values.
require_complete_secrets() {
  local file files missing=0 plain names
  [[ -n ${SOPS_AGE_KEY_FILE:-} ]] || export SOPS_AGE_KEY_FILE="$REPO_ROOT/.config/age.txt"
  [[ -s $SOPS_AGE_KEY_FILE ]] || fail "operator age key not found: $SOPS_AGE_KEY_FILE"
  files=$(git -C "$REPO_ROOT" ls-files 'containers/*/secrets.yaml') ||
    fail 'failed to list the secrets files'
  while IFS= read -r file; do
    [[ -n $file ]] || continue
    plain=$(sops --config "$REPO_ROOT/.sops.yaml" -d "$REPO_ROOT/$file" 2>/dev/null) ||
      fail "cannot decrypt $file with $SOPS_AGE_KEY_FILE"
    names=$(grep -oE '[A-Za-z0-9_]+=__SET_ME_[A-Z0-9_]*__' <<<"$plain" | cut -d= -f1 || true)
    plain=
    if [[ -n $names ]]; then
      printf 'error: %s has unset values: %s\n' "$file" "$(tr '\n' ' ' <<<"$names")" >&2
      missing=1
    fi
  done <<< "$files"
  (( missing == 0 )) || fail 'set them with ./bin/secret-edit.sh SERVICE'
}

configure_vps() {
  local option
  [[ $# -ge 1 && $1 != -* ]] || fail 'missing SSH target'
  VPS_TARGET=$1
  shift
  # The post-quantum key exchanges first: ssh keeps the first value of an option.
  SSH_OPTIONS=("$SSH_KEX_OPTION" "$@")
  NIX_SSH_OPTIONS=
  for option in "${SSH_OPTIONS[@]}"; do
    NIX_SSH_OPTIONS+=" $option"
  done
}

acquire_local_lock() {
  mkdir -p "$LOCAL_STATE_DIR"
  exec 8>"$LOCAL_STATE_DIR/operation.lock"
  flock -n 8 || fail 'another VPS operation is already running'
}

confirm_action() {
  local action=$1 option=${2:-} reply
  [[ $option == --yes ]] && return
  [[ -z $option ]] || fail "unknown option: $option"
  [[ -t 0 ]] || fail "$action requires an interactive terminal or --yes"
  printf 'Type %s to continue: ' "$action"
  read -r reply
  [[ $reply == "$action" ]] || fail "$action cancelled"
}

live_main_commit() {
  local line
  line=$(git -C "$REPO_ROOT" ls-remote --exit-code \
    https://github.com/oriom-dev/podman-cluster-config.git refs/heads/main) ||
    fail 'failed to resolve GitHub main'
  [[ -n $line ]] || fail 'GitHub main did not resolve to a commit'
  printf '%s\n' "${line%%[[:space:]]*}"
}

release_commit() {
  local changes branch upstream origin_url commit remote_commit
  changes=$(git -C "$REPO_ROOT" status --porcelain=v1 --untracked-files=all) ||
    fail 'failed to read the working tree status'
  [[ -z $changes ]] || fail 'deploy requires a clean working tree'
  branch=$(git -C "$REPO_ROOT" symbolic-ref --quiet --short HEAD) ||
    fail 'deploy requires an attached branch'
  [[ $branch == main ]] || fail "deploy requires branch main, found $branch"
  upstream=$(git -C "$REPO_ROOT" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null) ||
    fail 'main must track origin/main'
  [[ $upstream == origin/main ]] || fail "main must track origin/main, found $upstream"
  origin_url=$(git -C "$REPO_ROOT" remote get-url origin)
  case "$origin_url" in
    https://github.com/oriom-dev/podman-cluster-config.git|git@github.com:oriom-dev/podman-cluster-config.git) ;;
    *) fail "unexpected origin URL: $origin_url" ;;
  esac
  commit=$(git -C "$REPO_ROOT" rev-parse HEAD)
  remote_commit=$(live_main_commit)
  [[ $commit == "$remote_commit" ]] ||
    fail "local HEAD $commit is not live origin/main $remote_commit"
  printf '%s\n' "$commit"
}

build_system() {
  local system_path
  mkdir -p "$BUILD_DIR"
  note 'checking flake evaluation'
  nix --extra-experimental-features 'nix-command flakes' flake check \
    --no-update-lock-file --no-write-lock-file \
    "$REPO_ROOT" --no-build || fail 'flake check failed'
  note 'building kagoya-vps locally'
  system_path=$(nix --extra-experimental-features 'nix-command flakes' build \
    --no-update-lock-file --no-write-lock-file \
    --builders '' --print-out-paths --out-link "$RESULT_LINK" \
    "$REPO_ROOT#nixosConfigurations.kagoya-vps.config.system.build.toplevel") ||
    fail 'kagoya-vps build failed'
  [[ $system_path == /nix/store/* ]] || fail "unexpected build output: $system_path"
  [[ -x $system_path/bin/switch-to-configuration ]] ||
    fail "invalid NixOS system closure: $system_path"
  printf '%s\n' "$system_path"
}

run_remote() {
  local script=$1
  shift
  [[ -f $REMOTE_DIR/$script ]] || fail "missing remote command: $script"
  cat "$REMOTE_DIR/host.sh" "$REMOTE_DIR/$script" |
    ssh "${SSH_OPTIONS[@]}" "$VPS_TARGET" bash -s -- "$@"
}

copy_system() {
  local system_path=$1
  note "copying $system_path to $VPS_TARGET"
  NIX_SSHOPTS="$NIX_SSH_OPTIONS" \
    nix --extra-experimental-features 'nix-command flakes' \
    copy --to "ssh://$VPS_TARGET" "$system_path"
}

# Roots the copied system on the VPS before test activation. If the weekly GC
# collected it in the moment between the copy and the root, copy it once more.
stage_system() {
  local system_path=$1 status=0
  run_remote stage.sh "$system_path" || status=$?
  (( status == 0 )) && return 0
  (( status == 3 )) || fail 'failed to stage the copied system on the VPS'
  note 'the copied system is missing on the VPS; copying it again'
  copy_system "$system_path"
  run_remote stage.sh "$system_path" || fail 'failed to stage the copied system on the VPS'
}

external_health() {
  local check_deployment=${1:-} pds_health appview_status mc_internal_status
  pds_health=$(curl --fail --silent --show-error \
    --connect-timeout 5 --max-time 20 https://pds.oriom.dev/health) ||
    fail 'external PDS health check failed'
  grep -Eq '"ok"[[:space:]]*:[[:space:]]*true' <<< "$pds_health" ||
    fail 'external PDS health response is invalid'
  curl --fail --silent --show-error --output /dev/null \
    --connect-timeout 5 --max-time 20 \
    https://pds.oriom.dev/.well-known/mosimo/attest/revocations ||
    fail 'external revocation list check failed'
  appview_status=$(curl --silent --show-error --output /dev/null \
    --write-out '%{http_code}' --connect-timeout 5 --max-time 20 \
    https://appview.oriom.dev/) || fail 'external AppView check failed'
  [[ $appview_status == 303 ]] || fail "unexpected AppView status: $appview_status"
  curl --fail --silent --show-error --output /dev/null \
    --connect-timeout 5 --max-time 20 https://mosimo.oriom.dev/ ||
    fail 'external Mosimo web check failed'
  if [[ $check_deployment == deployment ]]; then
    curl --fail --silent --show-error \
      --connect-timeout 5 --max-time 20 https://hello.oriom.dev/ |
      grep -Fxq 'hello from kagoya-vps' || fail 'external cluster hello check failed'
    curl --fail --silent --show-error \
      --connect-timeout 5 --max-time 20 https://jpost.oriom.dev/health |
      grep -Fxq 'OK' || fail 'external JPost health check failed'
    curl --fail --silent --show-error \
      --connect-timeout 5 --max-time 20 https://mc.oriom.dev/health |
      grep -Fxq 'OK' || fail 'external Minecraft auth health check failed'
    mc_internal_status=$(curl --silent --show-error --output /dev/null \
      --write-out '%{http_code}' --connect-timeout 5 --max-time 20 \
      https://mc.oriom.dev/api/v1/authorize) || fail 'external Minecraft API guard check failed'
    [[ $mc_internal_status == 403 ]] ||
      fail "unexpected public Minecraft API status: $mc_internal_status"
  fi
  note 'external health checks passed'
}
