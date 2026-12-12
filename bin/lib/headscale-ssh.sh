# shellcheck shell=bash
# SSH to the Headscale server (kagoya-vps) for the bin/ scripts, by name, not by
# address: operator@headscale.oriom.dev, checked against the host key committed in
# nodes/known_hosts (alias kagoya-vps). HEADSCALE_SSH=<ssh destination or alias>
# overrides it (then ~/.ssh/config and ~/.ssh/known_hosts apply).
#
#   . "$repo/bin/lib/headscale-ssh.sh"; headscale_ssh 'sudo -n headscale nodes list'
headscale_ssh() {
  local repo
  repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)
  if [[ -n ${HEADSCALE_SSH:-} ]]; then
    ssh -o BatchMode=yes "$HEADSCALE_SSH" "$@"
  else
    ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o HostKeyAlias=kagoya-vps \
      -o UserKnownHostsFile="$repo/nodes/known_hosts" \
      "operator@${HEADSCALE_HOST:-headscale.oriom.dev}" "$@"
  fi
}
