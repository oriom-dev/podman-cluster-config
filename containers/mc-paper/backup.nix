# World backups (README.md, "バックアップ").
#
# - On the node with the servers (home-desktop): every day, for each running server,
#   RCON `save-off` + `save-all flush`, a restic snapshot of all server data, `save-on`.
#   The repository is on this node's append-only restic REST server
#   (containers/backup-receiver, /srv/data/restic/minecraft), as user `minecraft`.
# - Off the node (kagoya-vps): `pull` copies every snapshot into a local repository on
#   the VPS. The VPS pulls because the Headscale ACL lets tag:ingress reach the worker
#   (tag:worker:8000), never the other way (memory/hosting-policy, HOSTING.md).
#   An unreachable desktop is tolerated for 72 hours, then the job fails.
#
# Secrets (sops, containers/mc-paper/secrets.yaml, for both nodes):
#   mc-backup-restic-password  the repository's encryption password
#   mc-backup-rest-password    the REST server password of user `minecraft` (its htpasswd
#                              line goes in containers/backup-receiver's restic_htpasswd)
{ config, lib, pkgs, ... }:
let
  mc = config.oriom.minecraft;
  cfg = config.services.mc-paper.backup;
  servers = lib.filterAttrs (_: s: s.node == config.networking.hostName) mc.servers;
  podman = "${config.virtualisation.podman.package}/bin/podman";
  repoPath = "minecraft/worlds";
  secretOpts = {
    sopsFile = ./secrets.yaml;
    format = "yaml";
    mode = "0400";
  };
  passwords = [ "mc-backup-restic-password" "mc-backup-rest-password" ];
in
{
  options.services.mc-paper.backup = {
    enable = lib.mkEnableOption "daily world snapshots of this node's Paper servers";
    pull = {
      enable = lib.mkEnableOption "copying the world snapshots from the server node to this node";
      from = lib.mkOption {
        type = lib.types.str;
        default = "${mc.nodeAddresses.home-desktop}:8000";
        description = "REST server (host:port) holding the world repository.";
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.enable || cfg.pull.enable) {
      sops.secrets = lib.genAttrs passwords (_: secretOpts);
    })

    (lib.mkIf cfg.enable {
      systemd.services.mc-paper-backup = {
        description = "Snapshot the Minecraft worlds";
        after = [ "restic-rest-server.socket" ];
        unitConfig.RequiresMountsFor = [ "/srv/data" ];
        path = [ pkgs.restic pkgs.mcrcon pkgs.coreutils ];
        environment = {
          RESTIC_REPOSITORY = "rest:http://127.0.0.1:8000/${repoPath}";
          RESTIC_PASSWORD_FILE = config.sops.secrets.mc-backup-restic-password.path;
          RESTIC_REST_USERNAME = "minecraft";
          RESTIC_CACHE_DIR = "/var/cache/mc-paper-backup";
        };
        serviceConfig = {
          Type = "oneshot";
          CacheDirectory = "mc-paper-backup";
          Nice = 19;
          IOSchedulingClass = "best-effort";
          IOSchedulingPriority = 7;
          MemoryHigh = "384M";
        };
        script = ''
          set -euo pipefail
          RESTIC_REST_PASSWORD=$(cat ${config.sops.secrets.mc-backup-rest-password.path})
          export RESTIC_REST_PASSWORD
          restic cat config > /dev/null 2>&1 || restic init

          rcon() { # server port password-file command...
            local port=$2 pw=$3; shift 3
            MCRCON_PASS=$(cat "$pw") timeout 60 mcrcon -H ${mc.nodeAddresses.${config.networking.hostName}} -P "$port" "$@"
          }
          paused=()
          resume() {
            for entry in "''${paused[@]}"; do
              IFS=: read -r name port <<< "$entry"
              rcon "$name" "$port" /run/mc-paper/"$name"/rcon-password save-on || echo "save-on failed for $name" >&2
            done
          }
          trap resume EXIT

          ${lib.concatStrings (lib.mapAttrsToList (name: s: ''
            if ${podman} container exists mc-${name} && [ "$(${podman} inspect -f '{{.State.Running}}' mc-${name})" = true ]; then
              if rcon ${name} ${toString s.rconPort} /run/mc-paper/${name}/rcon-password save-off "save-all flush"; then
                paused+=("${name}:${toString s.rconPort}")
              else
                echo "${name}: RCON failed; its snapshot may be inconsistent" >&2
              fi
            fi
          '') servers)}

          restic backup --host ${config.networking.hostName} --tag minecraft \
            --exclude 'cache' --exclude 'libraries' --exclude 'versions' --exclude 'logs' \
            ${lib.concatStringsSep " " (lib.mapAttrsToList (_: s: s.dataDir) servers)}
        '';
      };

      systemd.timers.mc-paper-backup = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*-*-* 19:00:00"; # 04:00 JST
          RandomizedDelaySec = "10m";
          Persistent = true;
        };
      };
    })

    (lib.mkIf cfg.pull.enable (
      let
        root = "/var/lib/backup";
        stamp = "${root}/mc-worlds-last-pull";
        maxAge = 72 * 3600;
      in
      {
        systemd.services.mc-paper-backup-pull = {
          description = "Copy the Minecraft world snapshots off home-desktop";
          after = [ "tailscaled.service" ];
          path = [ pkgs.restic pkgs.coreutils pkgs.bash ];
          environment = {
            RESTIC_PASSWORD_FILE = config.sops.secrets.mc-backup-restic-password.path;
            RESTIC_FROM_PASSWORD_FILE = config.sops.secrets.mc-backup-restic-password.path;
            RESTIC_REST_USERNAME = "minecraft";
            RESTIC_CACHE_DIR = "/var/cache/mc-paper-backup-pull";
          };
          serviceConfig = {
            Type = "oneshot";
            CacheDirectory = "mc-paper-backup-pull";
            Nice = 19;
            IOSchedulingClass = "best-effort";
            IOSchedulingPriority = 7;
            MemoryHigh = "384M";
          };
          script = ''
            set -euo pipefail
            RESTIC_REST_PASSWORD=$(cat ${config.sops.secrets.mc-backup-rest-password.path})
            export RESTIC_REST_PASSWORD
            install -d -m 0700 ${root}
            src=rest:http://${cfg.pull.from}/${repoPath}
            dst=${root}/restic-minecraft
            age=$(( $(date +%s) - $(cat ${stamp} 2>/dev/null || echo 0) ))
            if ! timeout 10 bash -c 'exec 3<>/dev/tcp/${builtins.replaceStrings [ ":" ] [ "/" ] cfg.pull.from}' 2>/dev/null; then
              if (( age > ${toString maxAge} )); then
                echo "${cfg.pull.from} unreachable; last copy $(( age / 3600 )) h ago (over 72 h)" >&2
                exit 1
              fi
              echo "${cfg.pull.from} unreachable; last copy $(( age / 3600 )) h ago, within 72 h"
              exit 0
            fi
            if ! restic -r "$dst" cat config > /dev/null 2>&1; then
              restic -r "$dst" init --from-repo "$src" --copy-chunker-params
            fi
            restic -r "$dst" copy --from-repo "$src"
            restic -r "$dst" forget --keep-daily 7 --keep-weekly 8 --keep-monthly 12 --prune
            date +%s > ${stamp}
          '';
        };

        systemd.timers.mc-paper-backup-pull = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "*-*-* 21:00:00"; # 06:00 JST, after the 04:00 snapshot
            RandomizedDelaySec = "10m";
            Persistent = true;
          };
        };
      }
    ))
  ];
}
