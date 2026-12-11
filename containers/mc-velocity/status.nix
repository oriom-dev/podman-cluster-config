# Status ping of Velocity and of every Paper server (README.md, "監視").
#
# Every 2 minutes from the proxy node: a Minecraft status ping (mc-monitor) to Velocity
# on loopback and to each server on its node's tailnet address. The result goes to
# /run/mc-status/status (key=value, read by lib/vps/remote/status.sh) and changes are
# logged. The unit never fails on a down server: home-desktop may be off or rebooting
# (HOSTING.md), and a failed unit would block deployments.
{ config, lib, pkgs, ... }:
let
  mc = config.oriom.minecraft;
  targets = { velocity = "127.0.0.1:${toString mc.proxy.port}"; }
    // lib.mapAttrs (_: s: "${mc.nodeAddresses.${s.node}}:${toString s.port}") mc.servers;
in
{
  config = lib.mkIf config.services.mc-velocity.enable {
    systemd.services.mc-status = {
      description = "Minecraft status ping (Velocity and servers)";
      path = [ pkgs.mc-monitor pkgs.coreutils pkgs.diffutils pkgs.gnugrep pkgs.gnused ];
      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = "mc-status";
        RuntimeDirectoryPreserve = true;
        DynamicUser = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" ];
      };
      script = ''
        set -u
        out=/run/mc-status/status
        new=$(mktemp)
        echo "at=$(date -u +%FT%TZ)" > "$new"
        ${lib.concatStrings (lib.mapAttrsToList (name: addr: ''
          if mc-monitor status -host ${lib.head (lib.splitString ":" addr)} -port ${lib.last (lib.splitString ":" addr)} -timeout 5s > /dev/null 2>&1; then
            echo "${name}=up" >> "$new"
          else
            echo "${name}=down" >> "$new"
          fi
        '') targets)}
        if [ -f "$out" ]; then
          diff <(grep -v '^at=' "$out") <(grep -v '^at=' "$new") | grep '^>' | sed 's/^> /changed: /' || true
        else
          grep -v '^at=' "$new"
        fi
        mv "$new" "$out"
        chmod 0644 "$out"
      '';
    };

    systemd.timers.mc-status = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2m";
        OnUnitActiveSec = "2m";
      };
    };
  };
}
