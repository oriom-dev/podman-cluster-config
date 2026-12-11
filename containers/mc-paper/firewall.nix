# Game ports of this node's Paper servers, opened on the tailnet interface only
# (oriom.minecraft.backendInterface). Together with the Headscale ACL rule
# tag:ingress -> tag:worker:<ports> (containers/headscale/acl.hujson), only Velocity on
# kagoya-vps reaches them. RCON ports are never opened.
#
# A firewall change on home-desktop: deploy only after the owner's OK.
{ config, lib, ... }:
let
  mc = config.oriom.minecraft;
  servers = lib.filterAttrs (_: s: s.node == config.networking.hostName) mc.servers;
in
{
  config = lib.mkIf config.services.mc-paper.enable {
    networking.firewall.interfaces.${mc.backendInterface}.allowedTCPPorts =
      lib.mapAttrsToList (_: s: s.port) servers;
  };
}
