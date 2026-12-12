#!/usr/bin/env bash
# Deploys the reviewed GitHub main to a registered node over the admin tailnet,
# until the pull-based deployment of the node-autojoin design (§5) exists.
#
#   bin/node-deploy.sh home-desktop          test-activate, health-check, then switch
#   bin/node-deploy.sh home-desktop status   show revision and health only
#
# Same steps as bin/home-desktop-deploy.sh, but the node is reached through
# nodes/ssh_config (tag:admin on the tailnet, keys from the Windows agent through
# bin/win-agent-bridge.sh), not through desktop-1. Needs bin/admin-tailnet.sh up.
set -euo pipefail

[[ $# -ge 1 ]] || { echo 'usage: node-deploy.sh NODE [status]' >&2; exit 2; }
node=$1
[[ $node =~ ^[a-z0-9-]{1,63}$ ]] || { echo 'invalid node name' >&2; exit 1; }
repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
[[ -f $repo/nodes/$node/default.nix ]] || { echo "nodes/$node is not a registered node" >&2; exit 1; }
ssh_config=$repo/nodes/ssh_config
[[ -f $ssh_config ]] || { echo "missing $ssh_config (copy nodes/ssh_config.example)" >&2; exit 1; }
export NIX_SSHOPTS="-F $ssh_config"
remote() { ssh -F "$ssh_config" -o BatchMode=yes "$node" "$@"; }
note() { printf '==> %s\n' "$*" >&2; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

# shellcheck disable=SC2016  # expanded on the node, not locally
health() {
  remote '
    set -u
    state=$(systemctl is-system-running 2>/dev/null || true)
    failed=$(systemctl --failed --no-legend --plain | awk "{print \$1}" | tr "\n" " ")
    ts=$(tailscale status --json 2>/dev/null | grep -o "\"Online\": *true" | head -1)
    data=$(findmnt -n -o TARGET /srv/data || true)
    printf "revision=%s\nsystem=%s\nfailed=%s\ntailscale=%s\ndata=%s\n" \
      "$(nixos-version --configuration-revision 2>/dev/null)" "$state" "${failed:-none}" \
      "${ts:+online}" "${data:-missing}"
    [ "$state" = running ] && [ -n "$ts" ] && [ -n "$data" ]
  '
}

if [[ ${2:-} == status ]]; then
  health
  exit
fi

changes=$(git -C "$repo" status --porcelain=v1 --untracked-files=all) || fail 'failed to read the working tree status'
[[ -z $changes ]] || fail 'deploy requires a clean working tree'
commit=$(git -C "$repo" rev-parse HEAD)
live=$(git -C "$repo" ls-remote https://github.com/oriom-dev/podman-cluster-config.git refs/heads/main | cut -f1)
[[ $commit == "$live" ]] || fail "local HEAD $commit is not live origin/main $live"

rebuild=(nix shell --inputs-from "$repo" nixpkgs#nixos-rebuild-ng --command nixos-rebuild)
target=(--flake "$repo#$node" --target-host "$node" --sudo --no-reexec)

note "test-activating $commit on $node"
"${rebuild[@]}" test "${target[@]}"

note 'health check'
for _ in $(seq 30); do
  if health > /dev/null 2>&1; then break; fi
  sleep 2
done
if ! health; then
  note 'unhealthy: restoring the boot profile'
  remote 'sudo /nix/var/nix/profiles/system/bin/switch-to-configuration switch' ||
    fail 'unhealthy, and restoring the boot profile failed'
  fail 'deployment rolled back'
fi

note 'switching boot profile'
"${rebuild[@]}" switch "${target[@]}"
health
note "deployed $commit to $node"
