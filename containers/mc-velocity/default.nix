# mc-velocity: the Minecraft proxy players connect to (README.md).
#
# - Host network: listens on [::]:<proxy.port>, IPv4 and IPv6, and sees the players'
#   real addresses without an IPv6 Podman network. Reaches the Paper servers on their
#   tailnet addresses (oriom.minecraft.nodeAddresses) and the authorization API of
#   mc-whitelist-auth on 127.0.0.1:<authzHostPort> (loopback only, token required;
#   never behind Caddy).
# - The port is opened to the Internet only by oriom.minecraft.proxy.openFirewall (off;
#   the owner's OK first).
# - Online mode (Mojang checks every player), modern forwarding to the servers with a
#   shared secret; the gate plugin (plugin/) asks mc-whitelist-auth at login, on every
#   server switch and every proxy.recheckSeconds.
#
# Secrets (sops): mc-velocity-forwarding-secret (containers/mc-velocity/secrets.yaml,
# also read by home-desktop) and the authz token, the key mc-auth-authz-token of
# containers/mc-whitelist-auth/secrets.yaml. Listed in `secrets` once the owner has
# added them; without them Velocity does not start.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.mc-velocity;
  mc = config.oriom.minecraft;
  uid = 25565;
  built = pkgs.callPackage ./package.nix { };
  image = "localhost/mc-velocity:${built.image.imageTag}";
  auth = config.services.mc-whitelist-auth;

  memMiB = s:
    let m = builtins.match "([0-9]+)([mg])" s;
    in if m == null then throw "memory must look like 512m or 2g: ${s}"
    else lib.toInt (lib.elemAt m 0) * (if lib.elemAt m 1 == "g" then 1024 else 1);
  heapMiB = let m = memMiB mc.proxy.memory; in m - lib.max 192 (m * 3 / 8);

  toml = pkgs.formats.toml { };
  velocityToml = toml.generate "velocity.toml" {
    config-version = "2.7";
    bind = "[::]:${toString mc.proxy.port}";
    motd = "<gray>Oriom Minecraft";
    show-max-players = 100;
    online-mode = mc.proxy.onlineMode;
    force-key-authentication = mc.proxy.onlineMode;
    # Mojang never learns the player's address from us.
    prevent-client-proxy-connections = false;
    player-info-forwarding-mode = "modern";
    forwarding-secret-file = "/run/secrets/mc-velocity/forwarding-secret";
    announce-forge = false;
    kick-existing-players = false;
    ping-passthrough = "DISABLED";
    enable-player-address-logging = true;
    servers = lib.mapAttrs (_: s: "${mc.nodeAddresses.${s.node}}:${toString s.port}") mc.servers // {
      # No fallback list: a player only ever reaches the servers of their tenant,
      # chosen by the gate plugin.
      try = [ ];
    };
    # The host a player typed picks the tenant's default server (the gate plugin sets
    # the same from the authorization answer). Velocity refuses a forced host without
    # servers, so a tenant without a default server gets none; its players are then
    # refused by the gate plugin.
    forced-hosts = lib.foldl' (acc: t:
      acc // lib.optionalAttrs (t.defaultServer != null) (lib.genAttrs t.hosts (_: [ t.defaultServer ])))
      { } (lib.attrValues mc.tenants);
    advanced = {
      compression-threshold = 256;
      compression-level = -1;
      login-ratelimit = 3000;
      connection-timeout = 5000;
      read-timeout = 30000;
      haproxy-protocol = false;
      tcp-fast-open = false;
      bungee-plugin-message-channel = false;
      show-ping-requests = false;
      failover-on-unexpected-server-disconnect = false;
      announce-proxy-commands = true;
      log-command-executions = true;
      log-player-connections = true;
      accepts-transfers = false;
    };
    query = {
      enabled = false;
      port = mc.proxy.port;
      map = "Velocity";
      show-plugins = false;
    };
  };
in
{
  imports = [ ./status.nix ];

  options.services.mc-velocity = {
    enable = lib.mkEnableOption "the Minecraft proxy (Velocity)";

    secrets = lib.mkOption {
      type = lib.types.listOf (lib.types.enum [ "mc-velocity-forwarding-secret" "mc-auth-authz-token" ]);
      default = [ ];
      description = ''
        Secrets the owner has added (README). Velocity needs both; until then it is not
        started (the unit stays inactive and says why).
      '';
    };

    authzHostPort = lib.mkOption {
      type = lib.types.port;
      default = 3005;
      description = "Loopback port on which mc-whitelist-auth publishes its authorization API for Velocity.";
    };
  };

  config = lib.mkIf cfg.enable (
    let ready = lib.all (s: lib.elem s cfg.secrets) [ "mc-velocity-forwarding-secret" "mc-auth-authz-token" ];
    in {
      assertions = [
        {
          assertion = auth.enable;
          message = "services.mc-velocity needs services.mc-whitelist-auth on the same node";
        }
        {
          assertion = config.networking.hostName == mc.proxy.node;
          message = "services.mc-velocity runs on oriom.minecraft.proxy.node (${mc.proxy.node})";
        }
      ];

      # mc-whitelist-auth publishes its authorization API on loopback for us.
      services.mc-whitelist-auth.authzHostPort = cfg.authzHostPort;

      sops.secrets = lib.mkIf ready {
        mc-velocity-forwarding-secret = {
          sopsFile = ./secrets.yaml;
          format = "yaml";
          uid = uid;
          mode = "0400";
          restartUnits = [ "podman-mc-velocity.service" ];
        };
        # Same value as mc-whitelist-auth's mc-auth-authz-token, readable by Velocity's uid.
        mc-velocity-authz-token = {
          sopsFile = ../mc-whitelist-auth/secrets.yaml;
          key = "mc-auth-authz-token";
          format = "yaml";
          uid = uid;
          mode = "0400";
          restartUnits = [ "podman-mc-velocity.service" ];
        };
      };

      virtualisation.oci-containers.containers.mc-velocity = lib.mkIf ready {
        inherit image;
        imageFile = built.image;
        environment = {
          JAVA_OPTS = lib.concatStringsSep " " [
            "-Xms${toString heapMiB}m"
            "-Xmx${toString heapMiB}m"
            "-Dstdout.encoding=UTF-8"
            "-Dstderr.encoding=UTF-8"
            "-XX:+UseG1GC"
            "-XX:G1HeapRegionSize=4M"
            "-XX:+UnlockExperimentalVMOptions"
            "-XX:+ParallelRefProcEnabled"
            "-XX:+AlwaysPreTouch"
            "-XX:MaxInlineLevel=15"
            "-Dfile.encoding=UTF-8"
          ];
          GATE_AUTHORIZE_URL = "http://127.0.0.1:${toString cfg.authzHostPort}/v1/authorize";
          GATE_TOKEN_FILE = "/run/secrets/mc-velocity/authz-token";
          GATE_RECHECK_SECONDS = toString mc.proxy.recheckSeconds;
        };
        volumes = [
          "${velocityToml}:/etc/velocity/velocity.toml:ro"
          "${config.sops.secrets.mc-velocity-forwarding-secret.path}:/run/secrets/mc-velocity/forwarding-secret:ro"
          "${config.sops.secrets.mc-velocity-authz-token.path}:/run/secrets/mc-velocity/authz-token:ro"
        ];
        extraOptions = [
          # Dual stack with the players' real addresses; see the top of this file.
          "--network=host"
          "--user=${toString uid}:${toString uid}"
          "--read-only"
          "--mount=type=tmpfs,destination=/srv/velocity,tmpfs-size=64m,tmpfs-mode=0700,U=true"
          "--tmpfs=/tmp:rw,nosuid,nodev,noexec,size=16m,mode=1777"
          "--cap-drop=ALL"
          "--security-opt=no-new-privileges"
          "--pids-limit=256"
          "--memory=${mc.proxy.memory}"
          "--cpus=1.0"
          "--log-driver=journald"
          "--stop-timeout=20"
        ];
      };

      # Start after mc-whitelist-auth but do not stop with it: while it restarts, the gate
      # plugin refuses new logins (fail-closed) and keeps players who are already in.
      systemd.services.podman-mc-velocity = lib.mkIf ready {
        wants = [ "podman-mc-whitelist-auth.service" ];
        after = [ "podman-mc-whitelist-auth.service" ];
      };

      systemd.services.mc-velocity-not-ready = lib.mkIf (!ready) {
        description = "Velocity is not started: secrets missing";
        wantedBy = [ "multi-user.target" ];
        serviceConfig.Type = "oneshot";
        script = ''
          echo "mc-velocity is enabled but services.mc-velocity.secrets lacks: ${
            lib.concatStringsSep ", " (lib.subtractLists cfg.secrets [ "mc-velocity-forwarding-secret" "mc-auth-authz-token" ])
          } (containers/mc-velocity/README.md)"
        '';
      };
    }
  );
}
