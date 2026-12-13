# timep-collector: collects delay, train-position and weather data for timep
# (https://gitlab.com/oriom/timep, docs/deploy-cluster.md) and pushes statistics to
# the timep Worker on Cloudflare.
#
# - No listening port and nothing published. Outbound HTTPS only (17 hosts, docs §3).
# - Data: /var/lib/timep-ingest -> /data, kept forever, backed up by the restic
#   `daily` job (containers/backup).
# - Health: `timep-collector health` (exit 0 = healthy). Podman ignores the
#   Dockerfile HEALTHCHECK for OCI images, and this image is built by Nix, so the
#   check is set here. It also depends on the external sources being up, so an
#   unhealthy state does not restart the container (no --health-on-failure).
# - Secrets are opt-in per name (`secrets`), so the service runs before the owner
#   has added them: sops-nix rejects a declared secret whose key is missing from
#   secrets.yaml at build time, which would block every deploy of the host.
{ config, inputs, lib, pkgs, ... }:
let
  cfg = config.services.timep-ingest;
  uid = 65532; # distroless "nonroot", as in the upstream Dockerfile
  dataDir = "/var/lib/timep-ingest";
  certPath = "/run/secrets/timep/client.pem";
  keyPath = "/run/secrets/timep/client.key";

  built = pkgs.callPackage ./package.nix { src = inputs.timep; };
  collectorBin = lib.getExe built.collector;

  has = name: builtins.elem name cfg.secrets;
  # Key in secrets.yaml -> environment variable of the collector.
  envVars = { odpt-consumer-key = "ODPT_CONSUMER_KEY"; stats-token = "CF_STATS_TOKEN"; };
  envSecrets = builtins.filter has (builtins.attrNames envVars);
  hasCert = has "client-key";
  sopsName = name: "timep-ingest/${name}";

  secretFile = name: restartUnits: {
    sopsFile = ./secrets.yaml;
    key = lib.mkDefault name;
    format = "yaml";
    inherit restartUnits;
  };
in
{
  options.services.timep-ingest = {
    enable = lib.mkEnableOption "the timep data collector (timep-collector)";

    secrets = lib.mkOption {
      type = lib.types.listOf (lib.types.enum [
        "odpt-consumer-key" # ODPT_CONSUMER_KEY
        "stats-token" # CF_STATS_TOKEN
        "client-key" # private key of clientCertificate
      ]);
      default = [ ];
      example = [ "odpt-consumer-key" "stats-token" "client-key" ];
      description = ''
        Secrets present in containers/timep-ingest/secrets.yaml (same key names).
        List a name only after the owner has added its value; the collector runs
        without any of them (no ODPT feeds without the key, and statistics wait in
        outbox/ until the client certificate and stats-token are present).
      '';
    };

    clientCertificate = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        The client certificate (PEM) for sending statistics. Public, so a file in this
        repository; its private key is the secret client-key. Set both together.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = (cfg.clientCertificate != null) == has "client-key";
      message = "services.timep-ingest: set clientCertificate and list client-key in secrets together";
    }];

    # Owns the data directory and the client key file on the host.
    users.users.timep-ingest = {
      inherit uid;
      isSystemUser = true;
      group = "timep-ingest";
    };
    users.groups.timep-ingest.gid = uid;

    systemd.tmpfiles.rules = [ "d ${dataDir} 0750 timep-ingest timep-ingest -" ];

    sops.secrets = lib.mkMerge [
      (lib.listToAttrs (map (name: lib.nameValuePair (sopsName name) (secretFile name [ ])) envSecrets))
      (lib.mkIf hasCert {
        # Readable by the collector's uid only; mounted read-only into the container.
        ${sopsName "client-key"} = secretFile "client-key" [ "podman-timep-ingest.service" ] // {
          owner = "timep-ingest";
          mode = "0400";
        };
      })
    ];

    sops.templates."timep-ingest.env" = lib.mkIf (envSecrets != [ ]) {
      content = lib.concatMapStrings
        (name: "${envVars.${name}}=${config.sops.placeholder.${sopsName name}}\n")
        envSecrets;
      restartUnits = [ "podman-timep-ingest.service" ];
    };

    virtualisation.oci-containers.containers.timep-ingest = {
      image = "localhost/timep-collector:${built.image.imageTag}";
      imageFile = built.image;
      volumes = [ "${dataDir}:/data" ]
        ++ lib.optionals hasCert [
          "${cfg.clientCertificate}:${certPath}:ro"
          "${config.sops.secrets.${sopsName "client-key"}.path}:${keyPath}:ro"
        ];
      environment = {
        TIMEP_DATA_DIR = "/data";
      } // lib.optionalAttrs (!(config.services.timep-app.enable or false)) {
        # Without the certificate the collector keeps statistics in outbox/ and
        # sends them once it is configured and restarted. With timep-app on this
        # host, timep.oriom.dev is the app (no Worker): the collector sends to the
        # app's internal port instead (containers/timep-app).
        TIMEP_WORKER_URL = "https://timep.oriom.dev";
      } // lib.optionalAttrs hasCert {
        TIMEP_CLIENT_CERT_FILE = certPath;
        TIMEP_CLIENT_KEY_FILE = keyPath;
      };
      environmentFiles = lib.optional (envSecrets != [ ])
        config.sops.templates."timep-ingest.env".path;
      extraOptions = [
        "--user=${toString uid}:${toString uid}"
        # Writable: /data (the volume) and /tmp only. Podman would otherwise also
        # mount writable tmpfs on /run and /var/tmp for --read-only containers.
        "--read-only"
        "--read-only-tmpfs=false"
        "--tmpfs=/tmp:rw,nosuid,nodev,noexec,size=16m,mode=1777"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
        "--pids-limit=64"
        "--memory=640m"
        "--cpus=1"
        "--log-driver=journald"
        # The collector writes its state on SIGTERM, but only between requests;
        # give a slow request time to finish instead of SIGKILL after 10 s.
        "--stop-timeout=30"
        # Exec form: the image has no shell.
        "--health-cmd=[\"${collectorBin}\",\"health\"]"
        "--health-start-period=3m"
        "--health-interval=60s"
        "--health-timeout=10s"
        "--health-retries=3"
      ];
    };
  };
}
