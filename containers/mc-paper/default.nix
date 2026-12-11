# mc-paper: the Paper servers of oriom.minecraft.servers that run on this node (README.md).
#
# - One container per server (`mc-<name>`), host network, game port on all addresses
#   but opened in the firewall only on oriom.minecraft.backendInterface (tailscale0),
#   where the Headscale ACL lets only tag:ingress (Velocity) in. firewall.nix holds that
#   rule; it is a separate change that needs the owner's OK.
# - Offline mode (Velocity checked the player) with modern forwarding: Paper accepts
#   only connections that carry the shared secret, so a direct connection is refused
#   even if it reaches the port.
# - RCON on rconPort for the backup job (backup.nix); the firewall never opens it, and
#   its password is random per start (/run/mc-paper/<name>/rcon-password).
# - World and server data in the server's dataDir (/srv/data/minecraft/<name>).
#
# Secret (sops): mc-velocity-forwarding-secret (containers/mc-velocity/secrets.yaml,
# shared with Velocity). Until it is listed in `secrets`, and until the owner accepts
# the EULA (oriom.minecraft.acceptEula), no server starts.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.mc-paper;
  mc = config.oriom.minecraft;
  uid = 25565;
  built = pkgs.callPackage ./package.nix { };
  image = "localhost/mc-paper:${built.image.imageTag}";
  podman = "${config.virtualisation.podman.package}/bin/podman";

  servers = lib.filterAttrs (_: s: s.node == config.networking.hostName) mc.servers;
  ready = lib.elem "mc-velocity-forwarding-secret" cfg.secrets;

  memMiB = s:
    let m = builtins.match "([0-9]+)([mg])" s;
    in if m == null then throw "memory must look like 768m or 2g: ${s}"
    else lib.toInt (lib.elemAt m 0) * (if lib.elemAt m 1 == "g" then 1024 else 1);
  # Heap well below the container limit: Paper 26 needs about 300-400 MiB outside the
  # heap (metaspace, code cache, threads, Netty's direct buffers). With 256 MiB the
  # 768m lobby hit its cgroup limit in the VM test.
  heapMiB = s: let m = memMiB s.memory; in m - lib.max 384 (m * 3 / 10);

  propertyValue = v: if lib.isBool v then lib.boolToString v else toString v;
  serverProperties = name: s: pkgs.writeText "server.properties-${name}" (lib.concatStrings (lib.mapAttrsToList
    (k: v: "${k}=${propertyValue v}\n")
    ({
      server-port = s.port;
      # Game port and RCON only on the node's tailnet address (never 0.0.0.0): RCON is
      # then reachable from the node itself and, through the tailnet, only if both the
      # firewall (game ports only) and the ACL let it through, which they do not.
      server-ip = mc.nodeAddresses.${s.node};
      online-mode = false;
      enforce-secure-profile = true;
      prevent-proxy-connections = false;
      enable-rcon = true;
      "rcon.port" = s.rconPort;
      broadcast-rcon-to-ops = false;
      enable-query = false;
      enable-status = true;
      enable-command-block = false;
      white-list = false;
      motd = s.motd;
      max-players = 20;
      view-distance = 8;
      simulation-distance = 6;
      network-compression-threshold = -1; # Velocity compresses for the players
      sync-chunk-writes = false;
      level-name = "world";
      level-type = "minecraft:normal";
      difficulty = "normal";
      gamemode = "survival";
      spawn-protection = 0;
    } // s.properties)));

  # Merged by Paper into its defaults. Velocity's modern forwarding is the only way in.
  paperGlobal = pkgs.writeText "paper-global.yml" ''
    proxies:
      velocity:
        enabled: true
        online-mode: true
        secret: '@FORWARDING_SECRET@'
    misc:
      use-alternative-luck-formula: false
  '';

  runDir = name: "/run/mc-paper/${name}";
in
{
  imports = [ ./backup.nix ./firewall.nix ];

  options.services.mc-paper = {
    enable = lib.mkEnableOption "the Paper servers of oriom.minecraft.servers on this node";

    secrets = lib.mkOption {
      type = lib.types.listOf (lib.types.enum [ "mc-velocity-forwarding-secret" ]);
      default = [ ];
      description = "Secrets the owner has added (README). The servers start only with the forwarding secret.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = config.virtualisation.podman.enable;
      message = "services.mc-paper needs Podman";
    }];

    sops.secrets = lib.mkIf ready {
      mc-velocity-forwarding-secret = {
        sopsFile = ../mc-velocity/secrets.yaml;
        format = "yaml";
        uid = uid;
        mode = "0400";
        restartUnits = map (n: "podman-mc-${n}.service") (lib.attrNames servers);
      };
    };

    users.users.mc-paper = {
      inherit uid;
      group = "mc-paper";
      isSystemUser = true;
      description = "Paper servers (containers/mc-paper)";
    };
    users.groups.mc-paper.gid = uid;

    systemd.tmpfiles.rules = lib.concatLists (lib.mapAttrsToList (name: s: [
      "d ${s.dataDir} 0750 ${toString uid} ${toString uid} -"
      "d ${runDir name} 0700 ${toString uid} ${toString uid} -"
    ]) servers);

    virtualisation.oci-containers.containers = lib.mkIf (ready && mc.acceptEula) (lib.mapAttrs'
      (name: s: lib.nameValuePair "mc-${name}" {
        inherit image;
        imageFile = built.image;
        environment = {
          PAPER_ACCEPT_EULA = lib.boolToString mc.acceptEula;
          JAVA_OPTS = lib.concatStringsSep " " [
            "-Xms${toString (heapMiB s)}m"
            "-Xmx${toString (heapMiB s)}m"
            # Aikar's G1 flags (the usual Paper recommendation), sized for small heaps.
            "-Dstdout.encoding=UTF-8"
            "-Dstderr.encoding=UTF-8"
            "-XX:ReservedCodeCacheSize=96m"
            "-XX:+UseG1GC"
            "-XX:+ParallelRefProcEnabled"
            "-XX:MaxGCPauseMillis=200"
            "-XX:+UnlockExperimentalVMOptions"
            "-XX:+DisableExplicitGC"
            "-XX:+AlwaysPreTouch"
            "-XX:G1NewSizePercent=30"
            "-XX:G1MaxNewSizePercent=40"
            "-XX:G1HeapRegionSize=8M"
            "-XX:G1ReservePercent=20"
            "-XX:G1HeapWastePercent=5"
            "-XX:G1MixedGCCountTarget=4"
            "-XX:InitiatingHeapOccupancyPercent=15"
            "-XX:G1MixedGCLiveThresholdPercent=90"
            "-XX:G1RSetUpdatingPauseTimePercent=5"
            "-XX:SurvivorRatio=32"
            "-XX:+PerfDisableSharedMem"
            "-XX:MaxTenuringThreshold=1"
            "-Dfile.encoding=UTF-8"
          ];
        };
        volumes = [
          "${s.dataDir}:/data"
          "${serverProperties name s}:/etc/paper/server.properties:ro"
          "${paperGlobal}:/etc/paper/paper-global.yml:ro"
          "${config.sops.secrets.mc-velocity-forwarding-secret.path}:/run/secrets/mc-paper/forwarding-secret:ro"
          "${runDir name}/rcon-password:/run/secrets/mc-paper/rcon-password:ro"
        ];
        extraOptions = [
          # Game port on the host (firewall.nix opens it on the tailnet only); RCON
          # likewise, never opened.
          "--network=host"
          "--user=${toString uid}:${toString uid}"
          "--read-only"
          "--mount=type=tmpfs,destination=/run/paper,tmpfs-size=16m,tmpfs-mode=0700,U=true"
          "--tmpfs=/tmp:rw,nosuid,nodev,size=64m,mode=1777"
          "--cap-drop=ALL"
          "--security-opt=no-new-privileges"
          "--pids-limit=512"
          "--memory=${s.memory}"
          "--cpus=2.0"
          "--log-driver=journald"
          # Paper saves the worlds on SIGTERM.
          "--stop-timeout=90"
        ];
      })
      servers);

    systemd.services = lib.mapAttrs'
      (name: s: lib.nameValuePair "podman-mc-${name}" (lib.mkIf (ready && mc.acceptEula) {
        unitConfig.RequiresMountsFor = [ s.dataDir ];
        serviceConfig.TimeoutStopSec = lib.mkForce 120;
        # A fresh RCON password for every start; only root and the server read it.
        preStart = lib.mkBefore ''
          umask 077
          ${pkgs.coreutils}/bin/head -c 24 /dev/urandom | ${pkgs.coreutils}/bin/base64 | ${pkgs.coreutils}/bin/tr -d '/+=\n' \
            > ${runDir name}/rcon-password
          chown ${toString uid}:${toString uid} ${runDir name}/rcon-password
          # server-ip is the tailnet address: wait until the interface has it.
          for _ in $(${pkgs.coreutils}/bin/seq 90); do
            ${pkgs.iproute2}/bin/ip -o addr show | ${pkgs.gnugrep}/bin/grep -qF " ${mc.nodeAddresses.${s.node}}/" && break
            sleep 2
          done
        '';
      }))
      servers
    // {
      mc-paper-not-ready = lib.mkIf (!(ready && mc.acceptEula)) {
        description = "Paper servers are not started (secret or EULA missing)";
        wantedBy = [ "multi-user.target" ];
        serviceConfig.Type = "oneshot";
        script = ''
          echo "mc-paper: ${lib.optionalString (!ready) "services.mc-paper.secrets lacks mc-velocity-forwarding-secret; "}${
            lib.optionalString (!mc.acceptEula) "oriom.minecraft.acceptEula is false; "}servers not started (containers/mc-paper/README.md)"
        '';
      };
    };
  };
}
