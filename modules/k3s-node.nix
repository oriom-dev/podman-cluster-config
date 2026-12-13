# A k3s node of the Kytos cluster over the tailnet, dual-stack (migration plan
# stage 2; owner's decisions of 2026-12-13 in tests/k3s-stage1-dualstack.md).
# No node imports this yet: tests/k3s-stage1-dualstack.nix runs it, and the
# server goes on home-desktop in the next stage.
#
#   - The underlay is tailscale0 only: the node IPs are the node's tailnet
#     addresses (IPv4 and IPv6), flannel's wireguard-native tunnel runs between
#     the tailnet IPv4 addresses on 51820/udp ("Mode": "ipv4", one tunnel for
#     both families, so 51821 is never used).
#   - Pods and Services get IPv4 and a ULA IPv6 (`clusterCIDR`, `serviceCIDR`).
#     The tunnel's MTU is raised to 1280, the IPv6 minimum (tailscale0 is 1280,
#     so flannel's own choice would be 1200 and leave the Pods without IPv6); its
#     outer packets are fragmented over tailscale0.
#   - IPv6 to the outside: masqueraded by the node with a global IPv6 (kagoya-vps).
#     A node with `uplink` set (home-desktop, the red zone) keeps IPv6 off on
#     that interface: the kernel starts with IPv6
#     disabled everywhere, only interfaces created later (tailscale0, cni0, the
#     Pods' veths, flannel-wg) get it, the uplink never does, and ip6tables drops
#     anything on it. Its Pods have no IPv6 route out.
#   - Each node accepts from the tunnel only packets for the cluster's own ranges:
#     a root on one node cannot use another node as a router to the outside.
#   - As tests/net-isolation.nix: new connections from the Pod bridge and the
#     tunnel never reach the host, except Pods on the server to the API server.
{ config, lib, pkgs, ... }:
let
  cfg = config.oriom.k3s;
  v4 = cfg.clusterCIDR.v4;
  v6 = cfg.clusterCIDR.v6;
  server = cfg.role == "server";

  flannelConf = pkgs.writeText "flannel-net-conf.json" (builtins.toJSON {
    Network = v4;
    EnableIPv4 = true;
    EnableIPv6 = true;
    IPv6Network = v6;
    Backend = {
      Type = "wireguard";
      PersistentKeepaliveInterval = 25;
      Mode = "ipv4";
      # flannel subtracts 80 for WireGuard: flannel-wg and the Pods' eth0 get 1280.
      MTU = 1360;
    };
  });
in
{
  options.oriom.k3s = {
    enable = lib.mkEnableOption "this node as a k3s node of the cluster";
    role = lib.mkOption {
      type = lib.types.enum [ "server" "agent" ];
      description = "server (the orchestrator, home-desktop) or agent.";
    };
    nodeIP = {
      v4 = lib.mkOption { type = lib.types.str; description = "The node's tailnet IPv4 address."; };
      v6 = lib.mkOption { type = lib.types.str; description = "The node's tailnet IPv6 address."; };
    };
    serverAddr = lib.mkOption {
      type = lib.types.str;
      default = "";
      description = "Agents: the API server, https://<server tailnet IPv4>:6443.";
    };
    tokenFile = lib.mkOption { type = lib.types.path; };
    clusterCIDR = {
      v4 = lib.mkOption { type = lib.types.str; default = "10.42.0.0/16"; };
      v6 = lib.mkOption { type = lib.types.str; default = "fd8a:3c5e:9b10:4200::/56"; };
    };
    serviceCIDR = {
      v4 = lib.mkOption { type = lib.types.str; default = "10.43.0.0/16"; };
      v6 = lib.mkOption { type = lib.types.str; default = "fd8a:3c5e:9b10:4300::/112"; };
    };
    uplink = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "eth0";
      description = ''
        An interface that must never carry IPv6 (home-desktop's NIC on the red
        zone). Null on a node with an IPv6 uplink of its own (kagoya-vps).
      '';
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      services.k3s = {
        enable = true;
        inherit (cfg) role tokenFile;
        extraFlags = [
          "--node-ip ${cfg.nodeIP.v4},${cfg.nodeIP.v6}"
          "--flannel-iface tailscale0"
          "--flannel-conf ${flannelConf}"
        ] ++ lib.optionals server [
          "--cluster-cidr ${v4},${v6}"
          "--service-cidr ${cfg.serviceCIDR.v4},${cfg.serviceCIDR.v6}"
          "--flannel-backend wireguard-native"
          "--flannel-ipv6-masq"
          "--disable coredns" # our own, with forward (tests/lib/net-k3s-workload.nix)
          "--disable traefik"
          "--disable servicelb"
          "--disable local-storage"
          "--disable metrics-server"
          "--secrets-encryption"
        ];
      } // lib.optionalAttrs (!server) {
        inherit (cfg) serverAddr;
      };

      networking.dhcpcd.denyInterfaces = [ "flannel*" "cni*" "veth*" ];

      networking.firewall = {
        interfaces.tailscale0 = {
          allowedUDPPorts = [ 51820 ];
          allowedTCPPorts = lib.optionals server [ 6443 ];
        };
        extraCommands = ''
          ip46tables -I nixos-fw 1 -i flannel-wg -m conntrack --ctstate NEW -j nixos-fw-log-refuse
          ip46tables -I nixos-fw 1 -i cni0 -m conntrack --ctstate NEW -j nixos-fw-log-refuse
        '' + lib.optionalString server ''
          ip46tables -I nixos-fw 1 -i cni0 -p tcp --dport 6443 -m conntrack --ctstate NEW -j nixos-fw-accept
        '' + ''
          # From the tunnel, only the cluster's own ranges (Pods; Services are
          # translated before the tunnel). Kept in mangle, ahead of the FORWARD
          # rules k3s and kube-router manage.
          for t in "iptables ${v4}" "ip6tables ${v6}"; do
            set -- $t
            $1 -w -t mangle -N oriom-k3s-tunnel 2>/dev/null || true
            $1 -w -t mangle -F oriom-k3s-tunnel
            $1 -w -t mangle -A oriom-k3s-tunnel -d "$2" -j RETURN
            $1 -w -t mangle -A oriom-k3s-tunnel -j DROP
            $1 -w -t mangle -C PREROUTING -i flannel-wg -j oriom-k3s-tunnel 2>/dev/null \
              || $1 -w -t mangle -I PREROUTING 1 -i flannel-wg -j oriom-k3s-tunnel
          done
        '';
      };
    }

    (lib.mkIf (cfg.uplink != null) {
      # The firewall must cover IPv6 now that some interfaces carry it.
      networking.enableIPv6 = lib.mkForce true;
      # IPv6 starts disabled on every interface the kernel has at boot (the
      # uplink among them); interfaces made later get it from `default`.
      boot.kernelParams = [ "ipv6.disable_ipv6=1" ];
      boot.kernel.sysctl = {
        # Never written: writing `all` sets every existing interface, so a
        # rerun of systemd-sysctl (a switch) would either open the uplink (0)
        # or take IPv6 from tailscale0, cni0 and the Pods (1).
        "net.ipv6.conf.all.disable_ipv6" = lib.mkForce null;
        "net.ipv6.conf.default.disable_ipv6" = lib.mkForce 0;
        "net.ipv6.conf.default.accept_ra" = 0;
        # Also applied by udev when the interface (re)appears.
        "net.ipv6.conf.${cfg.uplink}.disable_ipv6" = 1;
        "net.ipv6.conf.${cfg.uplink}.accept_ra" = 0;
        "net.ipv6.conf.lo.disable_ipv6" = 0;
      };
      networking.interfaces.${cfg.uplink}.ipv6.addresses = lib.mkForce [ ];
      networking.firewall.extraCommands = ''
        ip6tables -w -t mangle -C PREROUTING -i ${cfg.uplink} -j DROP 2>/dev/null \
          || ip6tables -w -t mangle -I PREROUTING 1 -i ${cfg.uplink} -j DROP
        ip6tables -w -t mangle -C POSTROUTING -o ${cfg.uplink} -j DROP 2>/dev/null \
          || ip6tables -w -t mangle -I POSTROUTING 1 -o ${cfg.uplink} -j DROP
      '';
    })
  ]);
}
