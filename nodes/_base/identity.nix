# First-boot identity (node-autojoin design §1.3). The node makes its own keys; no
# private key ever leaves it, and none is backed up: a broken node is rebuilt.
#
#   /etc/ssh/ssh_host_ed25519_key   0600  sshd host key (known_hosts)
#   /etc/ssh/ssh_host_mldsa44_ed25519_key  0600  ML-DSA-44 + Ed25519 host key
#                                   (modules/ssh.nix); not in the bundle, so registered
#                                   fingerprints stay valid; pinned after a login
#                                   checked with the Ed25519 key
#   /var/lib/sops-nix/key.txt       0400  post-quantum age identity, secrets holders only
#   /var/lib/node-identity/bundle.json  0644  public registration bundle
#
# The bundle holds only public values: name, SSH host public key, age recipient,
# a hardware summary and a fingerprint. The fingerprint is the first 96 bits of
# SHA-256 over the canonical text below (lib/node-bundle.nix computes the same from
# a committed bundle), and is shown on the console (/run/issue.d) so the owner can
# compare the console with the registration PR. Hardware is not in the fingerprint:
# dynamic memory changes it from boot to boot.
{ config, lib, pkgs, ... }:
let
  cfg = config.oriom.node;
  dir = "/var/lib/node-identity";
  ageKey = "/var/lib/sops-nix/key.txt";
in
{
  options.oriom.node.secretsHolder = lib.mkOption {
    type = lib.types.nullOr lib.types.bool;
    default = null;
    description = ''
      Whether the node has an age identity (sops recipient). Only the orchestrator
      and hosts that keep secrets outside k3s have one (design §0). Null on the
      generic image: the KVP item `oriom-secrets-holder` (1 or 0) decides.
    '';
  };

  config = {
    services.openssh.hostKeys = [
      { type = "ed25519"; path = "/etc/ssh/ssh_host_ed25519_key"; }
      { type = "mldsa44-ed25519"; path = "/etc/ssh/ssh_host_mldsa44_ed25519_key"; }
    ];
    # The key is made below, after the node knows its name; not by sshd-keygen.
    services.openssh.generateHostKeys = false;

    systemd.services.node-identity = {
      description = "Node keys and registration bundle";
      wantedBy = [ "multi-user.target" ];
      # Not before getty: the console must log in and show the state while the node
      # waits for provision.ps1; agetty re-reads /run/issue.d (agetty --reload).
      # Waiting for the name has no time limit (the owner may run provision.ps1
      # late), but it holds up only sshd and the join. The data disk is not needed.
      before = [ "sshd.service" "node-join.service" ];
      requiredBy = [ "sshd.service" ];
      after = [ "hv-kvp.service" "local-fs.target" ];
      path = with pkgs; [ coreutils gnused openssh age jq util-linux gawk config.oriom.node.kvp.package ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = "infinity";
      };
      script = ''
        set -euo pipefail
        umask 077
        install -d -m 0755 ${dir} /run/issue.d
        issue() {
          printf '%s\n' "$@" > /run/issue.d/50-node-identity.issue
          chmod 0644 /run/issue.d/50-node-identity.issue
          agetty --reload 2>/dev/null || true
        }

        name=${if cfg.name != null then lib.escapeShellArg cfg.name else ""}
        if [ -n "$name" ]; then
          # A registered node: its reviewed configuration names it. This is how a
          # node is renamed (home-desktop-next -> home-desktop after the cut-over);
          # the keys stay, the bundle and its fingerprint follow the new name.
          [[ $name =~ ^[a-z0-9-]{1,63}$ ]] || { echo "invalid node name: $name" >&2; exit 1; }
          if [ -s ${dir}/name ] && [ "$(cat ${dir}/name)" != "$name" ]; then
            echo "renaming the node from $(cat ${dir}/name) to $name"
          fi
          printf '%s\n' "$name" > ${dir}/name
        elif [ ! -s ${dir}/name ]; then
          issue "" "  node: waiting for its name from provision.ps1 (Hyper-V KVP oriom-node-name)" ""
          until name=$(kvp-get oriom-node-name); do
            echo "waiting for the KVP item oriom-node-name (provision.ps1)"
            sleep 5
          done
          [[ $name =~ ^[a-z0-9-]{1,63}$ ]] || { echo "invalid node name: $name" >&2; exit 1; }
          # The generic image keeps the first name it is given: KVP cannot change
          # the fingerprint under the owner.
          printf '%s\n' "$name" > ${dir}/name
        fi
        name=$(cat ${dir}/name)

        holder=${if cfg.secretsHolder == null then "" else if cfg.secretsHolder then "1" else "0"}
        [ -n "$holder" ] || holder=$(kvp-get oriom-secrets-holder || echo 0)

        if [ ! -s /etc/ssh/ssh_host_ed25519_key ]; then
          install -d -m 0755 /etc/ssh
          ssh-keygen -q -t ed25519 -N "" -C "$name" -f /etc/ssh/ssh_host_ed25519_key
        fi
        chmod 0600 /etc/ssh/ssh_host_ed25519_key
        chmod 0644 /etc/ssh/ssh_host_ed25519_key.pub
        ssh_pub=$(cut -d ' ' -f 1,2 /etc/ssh/ssh_host_ed25519_key.pub)
        pq_host_key=/etc/ssh/ssh_host_mldsa44_ed25519_key
        if [ ! -s "$pq_host_key" ]; then
          ssh-keygen -q -t mldsa44-ed25519 -N "" -C "$name" -f "$pq_host_key"
        fi
        chmod 0600 "$pq_host_key"
        chmod 0644 "$pq_host_key.pub"

        age_recipient=""
        if [ "$holder" = 1 ]; then
          if [ ! -s ${ageKey} ]; then
            install -d -m 0751 "$(dirname ${ageKey})"
            age-keygen -pq -o ${ageKey}.tmp 2>/dev/null
            mv ${ageKey}.tmp ${ageKey}
          fi
          chmod 0400 ${ageKey}
          age_recipient=$(age-keygen -y ${ageKey})
        fi

        canonical=$(printf 'oriom-node-bundle-v1\nname=%s\nssh=%s\nage=%s\n' "$name" "$ssh_pub" "$age_recipient")
        fingerprint=$(printf '%s\n' "$canonical" | sha256sum | cut -c 1-24 | sed 's/..../&-/g; s/-$//')
        host_fp=$(ssh-keygen -l -f /etc/ssh/ssh_host_ed25519_key.pub | cut -d ' ' -f 2)

        disks=$(lsblk -dn -b -o NAME,SIZE,TYPE | awk '$3 == "disk" { printf "%s%s=%d GiB", sep, $1, $2 / 2^30; sep = ", " }')
        jq -n \
          --arg name "$name" --arg ssh "$ssh_pub" --arg age "$age_recipient" \
          --arg fingerprint "$fingerprint" --arg hostfp "$host_fp" \
          --arg cpu "$(nproc)" --arg mem "$(awk '/MemTotal/ { print int($2 / 1024) }' /proc/meminfo)" \
          --arg disks "$disks" --arg generated "$(date -u +%FT%TZ)" \
          '{ version: 1, name: $name, ssh_host_key: $ssh, age_recipient: $age,
             fingerprint: $fingerprint, ssh_host_key_sha256: $hostfp,
             hardware: { cpus: ($cpu | tonumber), memory_mib: ($mem | tonumber), disks: $disks },
             generated: $generated }' > ${dir}/bundle.json.tmp
        chmod 0644 ${dir}/bundle.json.tmp
        mv ${dir}/bundle.json.tmp ${dir}/bundle.json

        issue "" "  node $name   registration fingerprint  $fingerprint" "  ssh host key $host_fp" ""
        echo "node $name fingerprint $fingerprint ssh $host_fp age ''${age_recipient:+yes}"
      '';
    };
  };
}
