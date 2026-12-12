#!/usr/bin/env bash
# Runs `headscale` on the VPS (bin/lib/headscale-ssh.sh), for the owner's steps:
#
#   bin/headscale.sh nodes list
#   bin/headscale.sh nodes tag -i 7 -t tag:worker
#   bin/headscale.sh nodes rename -i 7 home-desktop
set -euo pipefail
[[ $# -ge 1 ]] || { echo 'usage: headscale.sh ARGS...' >&2; exit 2; }
repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=bin/lib/headscale-ssh.sh
. "$repo/bin/lib/headscale-ssh.sh"
headscale_ssh "sudo -n headscale $(printf '%q ' "$@")"
