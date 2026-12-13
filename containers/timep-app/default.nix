# timep-app: the timep web app (passkey login, route search, delay statistics) from
# https://gitlab.com/oriom/timep (crates/timep-app, docs/design-app.md §9).
#
# - Public port: 8080 (plain HTTP) in the container, published on 127.0.0.1 only
#   (host port `hostPort`). Caddy terminates TLS for timep.oriom.dev and proxies to it,
#   but only when `public = true` (off until the owner approves and DNS points here).
# - Internal port: 8081 (`POST /internal/ingest`, HMAC), not published. Only containers
#   on the `timep` Podman network reach it; the collector (containers/timep-ingest)
#   joins that network and sends its statistics there.
# - Data: /var/lib/timep (SQLite in WAL mode, the route index in network/). A daily
#   `timep-app backup` (VACUUM INTO) writes backup/, which the restic `daily` job
#   stores; the live database itself is not backed up.
# - build-network: the same image, run daily at 4:30 JST as a one-off container with no
#   network, writes a new route index into network/ (the app reloads it within a
#   minute). Exit 1 means the new index was not switched in (a sharp drop in trips or
#   stops) and needs a human.
# - Secret: only `internal-key` (HMAC key of the internal port, 32+ chars), the
#   same file for the app and the collector. Opt-in like timep-ingest: without it the
#   app answers 503 on 8081 and the collector keeps statistics in its outbox.
{ config, inputs, lib, pkgs, ... }:
let
  cfg = config.services.timep-app;
  ingestEnabled = config.services.timep-ingest.enable or false;
  uid = 65532; # distroless "nonroot", as in the upstream Dockerfile (same as the collector)
  dataDir = "/var/lib/timep";
  ingestDir = "/var/lib/timep-ingest";
  network = "timep";
  keyPath = "/run/secrets/timep/internal-key";
  podman = "${config.virtualisation.podman.package}/bin/podman";

  built = pkgs.callPackage ./package.nix { src = inputs.timep; };
  appBin = lib.getExe built.app;
  image = "localhost/timep-app:${built.image.imageTag}";

  hasKey = builtins.elem "internal-key" cfg.secrets;
  keyFile = config.sops.secrets."timep-app/internal-key".path;

  # Name resolution stays on the `timep` network: only the aardvark-dns zone is
  # searched, so `timep-app` never becomes `timep-app.<host search domain>` and
  # resolves to an outside address when the app is down. (The collector sends
  # http only to names without a dot.)
  networkOptions = [ "--network=${network}" "--dns-search=dns.podman" ];

  hardening = [
    "--user=${toString uid}:${toString uid}"
    # Writable: the data directory (volume) and /tmp only. Podman would otherwise
    # also mount writable tmpfs on /run and /var/tmp for --read-only containers.
    "--read-only"
    "--read-only-tmpfs=false"
    "--tmpfs=/tmp:rw,nosuid,nodev,noexec,size=64m,mode=1777"
    "--cap-drop=ALL"
    "--security-opt=no-new-privileges"
    "--log-driver=journald"
  ];
in
{
  options.services.timep-app = {
    enable = lib.mkEnableOption "the timep web app (timep-app) and its daily build-network";

    public = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Serve https://timep.oriom.dev through Caddy. Off until the owner approves the
        publication and the DNS record points at this host; the app runs either way.
      '';
    };

    hostPort = lib.mkOption {
      type = lib.types.port;
      default = 3030;
      description = "Loopback port on the host for the app's public port 8080 (Caddy proxies here).";
    };

    subnet = lib.mkOption {
      type = lib.types.str;
      default = "10.89.200.0/24";
      description = ''
        Subnet of the `timep` Podman network. Fixed so that the gateway, which is the
        address Caddy's connections appear from inside the container (rootful
        netavark masquerades loopback port forwards to it), is known in advance.
      '';
    };

    trustedProxies = lib.mkOption {
      type = lib.types.str;
      default = lib.concatStringsSep "." (lib.take 3 (lib.splitString "." (lib.head (lib.splitString "/" cfg.subnet)))) + ".1";
      defaultText = lib.literalExpression "gateway of `subnet` (10.89.200.1)";
      description = ''
        TIMEP_TRUSTED_PROXIES: the single address (/32) Caddy's connections come from,
        as seen by the app. X-Forwarded-For is honoured only from it; a whole subnet
        would let the collector forge it. Verified by tests/timep-app.nix.
      '';
    };

    secrets = lib.mkOption {
      type = lib.types.listOf (lib.types.enum [ "internal-key" ]);
      default = [ ];
      example = [ "internal-key" ];
      description = ''
        Secrets present in containers/timep-app/secrets.yaml (same key names). List a
        name only after the owner has added its value (sops-nix fails the host build
        on a declared key that is missing). The key goes to the app and to the
        collector.
      '';
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      systemd.tmpfiles.rules = [
        "d ${dataDir} 0750 ${toString uid} ${toString uid} -"
        "d ${dataDir}/backup 0750 ${toString uid} ${toString uid} -"
        "d ${dataDir}/network 0750 ${toString uid} ${toString uid} -"
        # GTFS made from the timetable site (design §9.7). Put there by a person after
        # the owner decides; the app and build-network only read it.
        "d ${dataDir}/timetable 0755 root root -"
      ];

      sops.secrets."timep-app/internal-key" = lib.mkIf hasKey {
        key = lib.mkDefault "internal-key";
        sopsFile = ./secrets.yaml;
        format = "yaml";
        # Readable by uid 65532 only (the app and the collector); mounted read-only.
        uid = uid;
        gid = uid;
        mode = "0400";
        restartUnits = [ "podman-timep-app.service" ]
          ++ lib.optional ingestEnabled "podman-timep-ingest.service";
      };

      systemd.services.podman-timep-network = {
        description = "Podman network shared by timep-app and timep-collector";
        before = [ "podman-timep-app.service" ] ++ lib.optional ingestEnabled "podman-timep-ingest.service";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          ${podman} network exists ${network} ||
            ${podman} network create --subnet=${cfg.subnet} ${network}
          actual=$(${podman} network inspect ${network} --format '{{(index .Subnets 0).Subnet}}')
          if [ "$actual" != "${cfg.subnet}" ]; then
            echo "network ${network} has subnet $actual, expected ${cfg.subnet}; TIMEP_TRUSTED_PROXIES would be wrong" >&2
            echo "remove it (podman network rm ${network}, with both containers stopped) and restart" >&2
            exit 1
          fi
        '';
      };

      systemd.services.podman-timep-app = {
        requires = [ "podman-timep-network.service" ];
        after = [ "podman-timep-network.service" ];
      };

      virtualisation.oci-containers.containers.timep-app = {
        inherit image;
        imageFile = built.image;
        cmd = [ "serve" ];
        ports = [ "127.0.0.1:${toString cfg.hostPort}:8080" ]; # 8081 is not published
        volumes = [ "${dataDir}:${dataDir}" ]
          ++ lib.optional hasKey "${keyFile}:${keyPath}:ro";
        environment = {
          TIMEP_DATA_DIR = dataDir;
          TIMEP_PUBLIC_ORIGIN = "https://timep.oriom.dev";
          TIMEP_TRUSTED_PROXIES = cfg.trustedProxies;
          # Contact shown on the sources page (ODPT terms: the operator, not the
          # transit companies). Required since timep 8827413 (https origin).
          TIMEP_CONTACT = "timep@oriom.dev";
        } // lib.optionalAttrs hasKey {
          TIMEP_INTERNAL_KEY_FILE = keyPath;
        };
        extraOptions = networkOptions ++ hardening ++ [
          "--memory=512m"
          "--cpus=1"
          "--pids-limit=256"
          # Exec form: the image has no shell. `health` asks 127.0.0.1:8080/health,
          # which touches the database (healthy before the route index exists).
          "--health-cmd=[\"${appBin}\",\"health\"]"
          "--health-start-period=60s"
          "--health-interval=30s"
          "--health-timeout=10s"
          "--health-retries=3"
        ];
      };

      # Route index, daily at 4:30 JST (after the collector's static-GTFS check at
      # 4:00). A one-off container from the same image with no network; it reads the
      # collector's data and the timetable directory read-only.
      # Like modules/nix-generation-gc.nix, a failed run never leaves the unit
      # failed (that would stop the next deployment's `systemctl --failed` check):
      # the app keeps the previous index, and the problem goes to the journal at
      # warning (exit 1: not switched) or error (anything else) priority.
      systemd.services.timep-build-network = {
        description = "timep: build the route index (timep-app build-network)";
        after = [ "podman-timep-app.service" ];
        serviceConfig = {
          Type = "oneshot";
          TimeoutStartSec = "30min";
        };
        script = ''
          rc=0
          { ${podman} image exists ${image} || ${podman} load -i ${built.image}; } || rc=$?
          ${podman} rm -f --ignore timep-build-network || true
          if [ "$rc" -eq 0 ]; then
            ${podman} run --rm --name timep-build-network --network=none \
              ${lib.escapeShellArgs hardening} \
              --memory=256m --cpus=1 --pids-limit=64 \
              -v ${dataDir}:${dataDir} \
              ${lib.optionalString ingestEnabled "-v ${ingestDir}:${ingestDir}:ro"} \
              -v ${dataDir}/timetable:${dataDir}/timetable:ro \
              ${image} build-network || rc=$?
          fi
          case "$rc" in
            0) ;;
            1) printf '<4>warning: build-network did not switch the route index (exit 1); the app keeps the previous one\n' ;;
            *) printf '<3>error: build-network failed (exit %s); the app keeps the previous index\n' "$rc" ;;
          esac
          exit 0
        '';
      };
      systemd.timers.timep-build-network = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*-*-* 04:30:00 Asia/Tokyo";
          Persistent = true;
        };
      };

      # Consistent snapshot for restic (VACUUM INTO), daily at 2:30 JST, before the
      # restic `daily` job (03:30 UTC). Keeps the two newest snapshots. A failure
      # (e.g. the app is down) is logged at error priority and keeps the older
      # snapshots, without leaving the unit failed (see timep-build-network).
      systemd.services.timep-backup = {
        description = "timep: snapshot the database into /var/lib/timep/backup";
        after = [ "podman-timep-app.service" ];
        serviceConfig.Type = "oneshot";
        path = [ pkgs.coreutils pkgs.findutils ];
        script = ''
          if ${podman} exec timep-app ${appBin} backup; then
            ls -1t ${dataDir}/backup/timep-*.db | tail -n +3 | xargs -r rm -f --
          else
            printf '<3>error: timep-app backup failed (exit %s); older snapshots are kept\n' "$?"
          fi
        '';
      };
      systemd.timers.timep-backup = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = "*-*-* 02:30:00 Asia/Tokyo";
          Persistent = true;
        };
      };

      services.caddy.virtualHosts."timep.oriom.dev" = lib.mkIf cfg.public {
        # Only the public port is proxied; 8081 is never published, and /internal/
        # is not on 8080 either (404 there too). Security headers, including HSTS,
        # come from the app, so Caddy adds none (no duplicates). Caddy replaces any
        # client X-Forwarded-For with the real client address and passes Host as is.
        extraConfig = ''
          respond /internal/* 404
          request_body {
            max_size 16KB
          }
          reverse_proxy 127.0.0.1:${toString cfg.hostPort}
        '';
      };
    }

    # The collector joins the app's network and, once the key exists, sends its
    # statistics to the internal port instead of keeping them in its outbox.
    (lib.mkIf ingestEnabled {
      systemd.services.podman-timep-ingest = {
        requires = [ "podman-timep-network.service" ];
        after = [ "podman-timep-network.service" ];
      };
      virtualisation.oci-containers.containers.timep-ingest = {
        extraOptions = networkOptions;
        volumes = lib.optional hasKey "${keyFile}:${keyPath}:ro";
        environment = lib.optionalAttrs hasKey {
          TIMEP_INGEST_URL = "http://timep-app:8081/internal/ingest";
          TIMEP_INTERNAL_KEY_FILE = keyPath;
        };
      };
    })
  ]);
}
