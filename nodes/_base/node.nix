# The generic node (node-autojoin design §1): one configuration for every new node,
# with nothing node-specific in it. A node built from `.#node-image-hyperv` learns its
# name and IPv4 address from Hyper-V KVP (provision.ps1 sets them), creates its own
# keys on first boot (identity.nix), joins the tailnet as tag:pending with a one-time
# key the owner hands over through KVP (join.nix), and formats its blank data disk
# as btrfs with periodic snapshots (data-disk.nix).
#
# A registered node (nodes/<name>/default.nix) imports this module too and sets
# oriom.node.name and oriom.node.ipv4, so the switch from the image to its own
# configuration keeps the same disks, keys and address.
#
# Management is over the Headscale tailnet only (tag:admin -> :22). There is no
# inbound path from the Windows host: provision.ps1 adds no host -> VM:22 exception.
#
# This file is the node without the disk image; default.nix adds the Hyper-V image
# (VM tests import this one).
{ config, lib, pkgs, ... }:
let
  cfg = config.oriom.node;
in
{
  imports = [
    ../../hosts/common
    ./kvp.nix
    ./identity.nix
    ./join.nix
    ./data-disk.nix
    ./admin-keys.nix
    ./egress.nix
  ];

  options.oriom.node = {
    name = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "[a-z0-9-]{1,63}");
      default = null;
      description = ''
        The node's name. Null on the generic image: the name then comes from the
        KVP item `oriom-node-name` (set by provision.ps1).
      '';
    };

    ipv4 = lib.mkOption {
      type = lib.types.nullOr (lib.types.submodule {
        options = {
          address = lib.mkOption { type = lib.types.str; };
          prefixLength = lib.mkOption { type = lib.types.int; default = 24; };
          gateway = lib.mkOption { type = lib.types.str; };
        };
      });
      default = null;
      description = ''
        Static IPv4 on eth0. Null on the generic image: the address then comes from
        the KVP items `oriom-ipv4` (address/prefix) and `oriom-gateway`.
      '';
    };

    tags = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "tag:[a-z0-9-]+");
      default = [ "tag:worker" ];
      description = ''
        The node's Headscale tags once registered. Declared here, set by the owner
        on the VPS (nodes/README.md, step 6) until the reconciler of the autojoin
        design §2.4 does it. Nothing in the node's system uses it; `nix flake check`
        checks that containers/headscale/acl.hujson owns every tag.
      '';
    };

    interface = lib.mkOption {
      type = lib.types.str;
      default = "eth0";
      description = "The NIC on the Hyper-V switch.";
    };
  };

  config = {
    networking = {
      hostName = if cfg.name != null then cfg.name else "node";
      usePredictableInterfaceNames = false;
      useDHCP = false;
      # The internal switch has no IPv6 uplink; link-local would only reach the host.
      enableIPv6 = false;
      nameservers = [ "1.1.1.1" "9.9.9.9" ];
      interfaces = lib.mkIf (cfg.ipv4 != null) {
        ${cfg.interface}.ipv4.addresses = [{ inherit (cfg.ipv4) address prefixLength; }];
      };
      defaultGateway = lib.mkIf (cfg.ipv4 != null) cfg.ipv4.gateway;
      # SSH only over the tailnet; the Headscale ACL decides who (tag:admin).
      firewall.interfaces.tailscale0.allowedTCPPorts = [ 22 ];
    };
    services.openssh.openFirewall = false;

    # Nothing but public IPv4 out of the uplink, and no ICMP (egress.nix).
    oriom.egressFilter = {
      enable = lib.mkDefault true;
      interface = lib.mkDefault cfg.interface;
    };

    # Generic image: address from KVP. Waits for the item, so a VM started before
    # provision.ps1 has pushed it simply comes up a little later.
    systemd.services.node-kvp-network = lib.mkIf (cfg.ipv4 == null) {
      description = "IPv4 address from Hyper-V KVP";
      wantedBy = [ "network-online.target" ];
      before = [ "network-online.target" ];
      after = [ "hv-kvp.service" "network-pre.target" ];
      wants = [ "hv-kvp.service" ];
      path = [ pkgs.iproute2 config.oriom.node.kvp.package ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = "infinity";
      };
      script = ''
        until addr=$(kvp-get oriom-ipv4) && gw=$(kvp-get oriom-gateway); do
          echo "waiting for the KVP items oriom-ipv4 and oriom-gateway (provision.ps1)"
          sleep 5
        done
        case $addr in */*) ;; *) addr=$addr/24 ;; esac
        ip link set ${cfg.interface} up
        ip -4 addr replace "$addr" dev ${cfg.interface}
        ip -4 route replace default via "$gw" dev ${cfg.interface}
        echo "${cfg.interface}: $addr via $gw"
      '';
    };

    users.users.operator = {
      isNormalUser = true;
      extraGroups = [ "wheel" ];
    };
    # Remote nixos-rebuild runs as operator; there is no password to type.
    security.sudo.wheelNeedsPassword = false;
    services.openssh.settings.PermitRootLogin = lib.mkForce "no";

    # No swap on disk: secrets in memory must not be written out (design §1.1).
    zramSwap.enable = true;

    time.timeZone = "UTC";
    system.stateVersion = "26.05";
  };
}
