# Egress filter inside the node (redzone design, stage 1 step 4; isolation check
# 2026-12-13 §5-1). Packets this host sends out of the Hyper-V NIC are dropped,
# with a rate-limited kernel log line, when they are ICMP or go to an address that
# is not public IPv4: the host's LAN, desktop-1's own addresses, CGNAT outside the
# tailnet interface, link-local, multicast, reserved. Public IPv4 (DNS, the Nix
# cache, Headscale, the direct WireGuard path to peers over UDP) is untouched.
#
# Only the uplink is filtered: tailscale0 (the tailnet, 100.64/10), lo and the
# Podman bridges keep their traffic. The Hyper-V port ACL (nodes/hyperv/provision.ps1)
# stays the boundary; this is a second layer against a compromised non-root process
# or a configuration mistake. root can remove it (design §2-C).
#
# The rules live in their own chains in the mangle table, jumped to from
# POSTROUTING: that hook sees what the host itself sends and what it forwards for
# Podman containers. The NixOS firewall (filter table), Netavark (its own chains)
# and tailscale (--netfilter-mode=off) keep their rules as they are. The chains are loaded with one `iptables-restore
# --noflush`, so a firewall reload replaces them atomically. They are not removed
# when the firewall stops (fail closed); after a rollback to a generation without
# this module they stay until the next boot.
#
#   journalctl -k --grep oriom-egress-drop             # what was dropped
#   iptables -t mangle -L oriom-egress -v -n           # counters per destination
{ config, lib, ... }:
let
  cfg = config.oriom.egressFilter;

  # Everything that is not public unicast IPv4.
  blocked = [
    "0.0.0.0/8" # "this network"
    "10.0.0.0/8" # RFC 1918 (the oriom-node switch, desktop-1's gateway)
    "100.64.0.0/10" # CGNAT: the tailnet only through tailscale0
    "127.0.0.0/8" # loopback (never on the uplink; for completeness)
    "169.254.0.0/16" # link-local (metadata services)
    "172.16.0.0/12" # RFC 1918 (WSL, Default Switch)
    "192.0.0.0/24" # IETF protocol assignments
    "192.168.0.0/16" # RFC 1918 (the home LAN)
    "198.18.0.0/15" # benchmarking
    "224.0.0.0/4" # multicast (mDNS, SSDP)
    "240.0.0.0/4" # reserved, limited broadcast
  ];

  rules = ''
    *mangle
    :oriom-egress - [0:0]
    :oriom-egress-drop - [0:0]
    -A oriom-egress-drop -m limit --limit 6/minute --limit-burst 20 -j LOG --log-prefix "oriom-egress-drop: " --log-level 4 --log-uid
    -A oriom-egress-drop -j DROP
    -A oriom-egress -p icmp -j oriom-egress-drop
    ${lib.concatMapStringsSep "\n" (net: "-A oriom-egress -d ${net} -j oriom-egress-drop") blocked}
    COMMIT
  '';
in
{
  options.oriom.egressFilter = {
    enable = lib.mkEnableOption "the egress filter on the uplink";
    interface = lib.mkOption {
      type = lib.types.str;
      description = "The uplink whose outgoing traffic is filtered.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = config.networking.firewall.enable && !config.networking.nftables.enable;
      message = "oriom.egressFilter needs the iptables firewall (networking.firewall without nftables).";
    }];

    networking.firewall.extraCommands = ''
      # oriom.egressFilter (nodes/_base/egress.nix)
      iptables-restore -w --noflush <<'EOF'
      ${rules}
      EOF
      iptables -w -t mangle -C POSTROUTING -o ${cfg.interface} -j oriom-egress 2>/dev/null \
        || iptables -w -t mangle -I POSTROUTING 1 -o ${cfg.interface} -j oriom-egress
    '';
  };
}
