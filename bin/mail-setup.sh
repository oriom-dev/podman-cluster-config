#!/usr/bin/env bash
# Activate the category Sieve script for a mail account and create its
# Categories/<name> mailboxes (containers/mail/README.md, Setup). Moves an old
# "未登録" mailbox to "Unregistered".
#
#   bin/mail-setup.sh [--ssh operator@mail.oriom.dev] LOGIN [CATEGORY ...]
#
# Opens an SSH tunnel to Stalwart's 127.0.0.1:8180 on the VPS and talks JMAP as
# LOGIN. The password is asked on the terminal (not echoed) and is not stored or
# passed on the command line. Safe to run again: it updates the script and only
# creates mailboxes that are missing.
set -euo pipefail

source "$(dirname -- "${BASH_SOURCE[0]}")/../lib/vps/client.sh"
enter_vps_environment "${BASH_SOURCE[0]}" "$@"

target=operator@mail.oriom.dev
if [[ ${1:-} == --ssh ]]; then
  [[ $# -ge 2 ]] || fail 'usage: mail-setup.sh [--ssh USER@HOST] LOGIN [CATEGORY ...]'
  target=$2
  shift 2
fi
[[ $# -ge 1 && $1 != -* ]] || fail 'usage: mail-setup.sh [--ssh USER@HOST] LOGIN [CATEGORY ...]'
[[ -t 0 ]] || fail 'run this from a terminal (the password is asked interactively)'

port=$((20000 + RANDOM % 20000))
sock=$(mktemp -u "${TMPDIR:-/tmp}/oriom-mail-ssh.XXXXXX")
cleanup() { ssh -S "$sock" -O exit "$target" 2>/dev/null || true; }
trap cleanup EXIT

note "SSH tunnel to $target (127.0.0.1:$port -> 127.0.0.1:8180)"
ssh -M -S "$sock" -fNT -o ExitOnForwardFailure=yes "$SSH_KEX_OPTION" \
  -L "127.0.0.1:$port:127.0.0.1:8180" "$target"

python3 "$REPO_ROOT/lib/mail/jmap-setup.py" --url "http://127.0.0.1:$port" "$@"
