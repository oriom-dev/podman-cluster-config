#!/usr/bin/env bash
# Gate 1 of the node-autojoin design (§2.2): the owner issues a one-time Headscale
# pre-auth key. Single use, 30 minutes, and only the tags below: tag:pending can do
# nothing on the tailnet (containers/headscale/acl.hujson), tag:admin is for the
# management terminal.
#
#   bin/node-preauth.sh tag:pending            key to the Windows clipboard, for
#                                              provision.ps1 -Action SetJoinKey
#   bin/node-preauth.sh tag:admin --stdout | bin/admin-tailnet.sh up
#
# The key is never printed to the terminal or written to the repository. In
# clipboard mode the clipboard is cleared when you press Enter.
#
# The VPS is reached by name (bin/lib/headscale-ssh.sh; HEADSCALE_SSH overrides).
set -euo pipefail

tag=${1:-}
mode=${2:-clipboard}
repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=bin/lib/headscale-ssh.sh
. "$repo/bin/lib/headscale-ssh.sh"

case $tag in
  tag:pending | tag:admin) ;;
  *) echo 'usage: node-preauth.sh tag:pending|tag:admin [--stdout]' >&2; exit 2 ;;
esac
[[ $mode == clipboard || $mode == --stdout ]] || { echo "unknown option $mode" >&2; exit 2; }

issue() {
  headscale_ssh \
    "sudo -n headscale preauthkeys create --tags $tag --expiration 30m -o json-line" |
    sed -n 's/.*"key":"\([^"]*\)".*/\1/p'
}

if [[ $mode == --stdout ]]; then
  [[ ! -t 1 ]] || { echo 'refusing to print the key to a terminal; pipe it' >&2; exit 1; }
  issue
  exit
fi

clip=/mnt/c/Windows/System32/clip.exe
key=$(issue)
[[ -n $key ]] || { echo 'no key received' >&2; exit 1; }
printf '%s' "$key" | "$clip"
unset key
echo "A $tag key (single use, 30 minutes) is on the Windows clipboard."
echo 'Paste it at the prompt of:  provision.ps1 -VmName kytos-<node name> -Action SetJoinKey'
read -rp 'Press Enter to clear the clipboard. ' _
printf '' | "$clip"
echo 'clipboard cleared'
