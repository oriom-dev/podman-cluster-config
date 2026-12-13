#!/usr/bin/env bash
# Fetches a pending node's registration bundle over the admin tailnet and puts it
# in nodes/<name>/bundle.json for the registration PR (gate 2, design §2.3).
#
#   bin/node-bundle.sh worker-1 <tailnet IP of the pending node>
#
# The fingerprint is recomputed with lib/node-bundle.nix (the same code as
# `nix flake check`). Compare it with the one on the node's console (vmconnect)
# before merging: equal fingerprints mean the bundle came from that VM.
set -euo pipefail

[[ $# -eq 2 ]] || { echo 'usage: node-bundle.sh NAME TAILNET_IP' >&2; exit 2; }
name=$1 ip=$2
[[ $name =~ ^[a-z0-9-]{1,63}$ && $ip =~ ^100\.[0-9.]+$ ]] || { echo 'invalid name or address' >&2; exit 1; }
repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
ssh_config=$repo/nodes/ssh_config
[[ -f $ssh_config ]] || { echo "missing $ssh_config (copy nodes/ssh_config.example)" >&2; exit 1; }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# A first contact: the host key is not known yet. It is pinned from the bundle
# below, and the bundle is checked against the console by the owner. Ed25519: the
# bundle holds that key (the node's ML-DSA host key is pinned after registration).
ssh -F "$ssh_config" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$tmp/known_hosts" \
  -o HostKeyAlgorithms=ssh-ed25519 \
  "operator@$ip" cat /var/lib/node-identity/bundle.json > "$tmp/bundle.json"

seen=$(cut -d ' ' -f 2,3 "$tmp/known_hosts" | sort -u)
fp=$(nix eval --raw --impure --expr "
  let
    lib = (builtins.getFlake \"$repo\").inputs.nixpkgs.lib;
    nb = import $repo/lib/node-bundle.nix { inherit lib; };
    b = lib.importJSON $tmp/bundle.json;
  in
  if b.name != \"$name\" then throw \"the node calls itself \${b.name}\"
  else if b.ssh_host_key != \"$seen\" then throw \"the bundle's SSH host key is not the one that answered\"
  else if nb.fingerprint b != b.fingerprint then throw \"fingerprint mismatch\"
  else b.fingerprint")

install -d "$repo/nodes/$name"
jq '{ version, name, ssh_host_key, age_recipient, fingerprint, ssh_host_key_sha256, hardware }' \
  "$tmp/bundle.json" > "$repo/nodes/$name/bundle.json"
echo "nodes/$name/bundle.json written"
echo
echo "  fingerprint   $fp    (must equal the console of $name)"
echo "  known_hosts   $ip $(jq -r .ssh_host_key "$tmp/bundle.json")"
age=$(jq -r .age_recipient "$tmp/bundle.json")
if [[ -n $age ]]; then
  echo "  .sops.yaml    - &${name//-/_} $age"
fi
