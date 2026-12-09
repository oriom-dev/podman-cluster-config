# WIP (abandoned 2026-12-09): "service address" network isolation for Podman.
#
# Superseded by the owner's decision to move to k3s step by step; kept as a
# reference for the declaration shape and for the Headscale findings in
# README.md. Not imported by any host or test, and not evaluated by
# `nix flake check`.
#
# Declaration: every service gets a cluster-wide /28 (10.90.<id>.0/28, the
# container is .2), a placement (one node), named listen ports, edges
# (`talksTo = [ "svc:port" ]`), Caddy exposure and an egress class. From that
# the module was meant to generate the Podman network and run flags, the
# per-node `table inet cluster`, the Headscale policy, the routes each
# tailscaled advertises and the Caddy virtual hosts. Only the options and the
# Headscale policy generator are written.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  cfg = config.cluster.net;

  listenType = types.coercedTo types.port (port: { inherit port; }) (types.submodule {
    options = {
      port = mkOption { type = types.port; };
      proto = mkOption { type = types.enum [ "tcp" "udp" ]; default = "tcp"; };
    };
  });

  serviceType = types.submodule ({ name, config, ... }: {
    options = {
      id = mkOption {
        type = types.ints.between 1 254;
        description = "Fixed forever; the service owns 10.90.<id>.0/28.";
      };
      placement = mkOption {
        type = types.str;
        description = "Node the service runs on. The only field a move changes.";
      };
      listen = mkOption { type = types.attrsOf listenType; default = { }; };
      talksTo = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Edges as \"<service or native>:<listen name>\". Nothing else is reachable.";
      };
      expose = mkOption {
        type = types.attrsOf (types.submodule {
          options.to = mkOption { type = types.str; description = "Listen name."; };
          options.extraConfig = mkOption { type = types.lines; default = ""; };
        });
        default = { };
        description = "Caddy site address -> listen name. Generates the edge caddy -> service and the virtual host.";
      };
      egress = mkOption { type = types.enum [ "none" "web" "any" ]; default = "none"; };
      container = mkOption {
        type = types.nullOr types.deferredModule;
        default = null;
        description = "virtualisation.oci-containers.containers.<name> body, created only on the placement node.";
      };
      prefix = mkOption { type = types.str; readOnly = true; default = "10.90.${toString config.id}.0/28"; };
      address = mkOption { type = types.str; readOnly = true; default = "10.90.${toString config.id}.2"; };
    };
  });

  nodeType = types.submodule {
    options = {
      tailnetIP = mkOption { type = types.str; };
      routeTag = mkOption {
        type = types.str;
        description = "Tag unique to this node; the only approver of the /28s placed on it.";
      };
    };
  };

  # Headscale policy. Placement only changes autoApprovers.
  #
  # Headscale 0.28 shows a peer's subnet route to a node only if an ACL rule has
  # that node's own tailnet IP as source (or destination) and overlaps the route
  # (hscontrol/types/node.go CanAccessRoute). Rules between service /28s alone
  # never match it, so the routes would not reach the peers. The helper rule
  # below lets every cluster node send ICMP to 10.90.0.0/16, which is enough to
  # make the routes visible; TCP/UDP still needs a declared edge, and the
  # per-node nft forward chain drops node-sourced traffic to services anyway.
  parseEdge = s:
    let parts = lib.splitString ":" s;
    in { target = builtins.head parts; port = lib.last parts; };

  edgeRules = lib.concatLists (lib.mapAttrsToList (name: svc:
    map (e:
      let
        p = parseEdge e;
        dst = cfg.services.${p.target} or null;
        nat = cfg.natives.${p.target} or null;
        dstAddr = if dst != null then dst.prefix else "${cfg.nodes.${nat.node}.tailnetIP}/32";
        port = (if dst != null then dst.listen else nat.listen).${p.port}.port;
      in {
        action = "accept";
        src = [ svc.prefix ];
        dst = [ "${dstAddr}:${toString port}" ];
      }) svc.talksTo) cfg.services);

  exposeRules = lib.concatLists (lib.mapAttrsToList (name: svc:
    lib.mapAttrsToList (_: e: {
      action = "accept";
      src = [ "${cfg.nodes.${cfg.caddyNode}.tailnetIP}/32" ];
      dst = [ "${svc.prefix}:${toString svc.listen.${e.to}.port}" ];
    }) svc.expose) cfg.services);

  policy = {
    tagOwners = lib.listToAttrs (lib.mapAttrsToList (_: n: lib.nameValuePair n.routeTag [ ]) cfg.nodes);
    acls = cfg.extraAcls ++ [{
      action = "accept";
      proto = "icmp";
      src = lib.mapAttrsToList (_: n: "${n.tailnetIP}/32") cfg.nodes;
      dst = [ "10.90.0.0/16:*" ];
    }] ++ edgeRules ++ exposeRules;
    autoApprovers.routes = lib.mapAttrs' (_: svc:
      lib.nameValuePair svc.prefix [ cfg.nodes.${svc.placement}.routeTag ]) cfg.services;
  };
in
{
  options.cluster.net = {
    nodes = mkOption { type = types.attrsOf nodeType; default = { }; };
    services = mkOption { type = types.attrsOf serviceType; default = { }; };
    natives = mkOption {
      type = types.attrsOf (types.submodule {
        options.node = mkOption { type = types.str; };
        options.listen = mkOption { type = types.attrsOf listenType; default = { }; };
      });
      default = { };
      description = "Host-namespace services (headscale, restic, ...). Reachable from services only through talksTo.";
    };
    caddyNode = mkOption { type = types.str; default = "kagoya-vps"; };
    extraAcls = mkOption { type = types.listOf types.attrs; default = [ ]; };
    generated.headscalePolicy = mkOption { type = types.attrs; readOnly = true; default = policy; };
  };

  # TODO (not written): podman networks (svc-<name>, --disable-dns, bridge
  # cnet<id>), --ip/--add-host/--dns, table inet cluster (forward/input/output,
  # nat postrouting, MSS clamp on tailscale0), cluster-net-routes unit
  # (`tailscale set --advertise-routes ... --accept-routes --snat-subnet-routes=false`),
  # Headscale policy reload by SIGHUP, the stale-approval reconcile job, Caddy
  # virtual hosts, assertions.
  config.assertions =
    let ids = lib.mapAttrsToList (_: s: s.id) cfg.services;
    in [
      {
        assertion = lib.length ids == lib.length (lib.unique ids);
        message = "cluster.net: service ids must be unique";
      }
      {
        assertion = lib.all (s: cfg.nodes ? ${s.placement}) (lib.attrValues cfg.services);
        message = "cluster.net: every placement must name a node in cluster.net.nodes";
      }
    ];
}
