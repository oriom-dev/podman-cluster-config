{ config, lib, ... }:
let
  cfg = config.services.mc-whitelist-auth;
  localImage = import ../../lib/local-image.nix {
    inherit lib;
    podman = config.virtualisation.podman.package;
  } {
    name = "mc-whitelist-auth";
    # Only files the Containerfile copies; edits elsewhere must not rebuild the image.
    context = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [ ./Containerfile ./src-old ];
    };
  };
in
{
  imports = [ ../mc-whitelist-db ];

  options.services.mc-whitelist-auth = {
    enable = lib.mkEnableOption "Minecraft whitelist authentication";
    # Not secret: a plain setting. While null, the value comes from the env secret.
    googleClientId = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "GOOGLE_CLIENT_ID: the Google OAuth client ID (its secret stays in secrets.yaml).";
    };
  };

  config = lib.mkIf cfg.enable {
    services.mc-whitelist-db.enable = true;

    sops.secrets."mc-whitelist-auth/env" = {
      key = lib.mkDefault "env";
      sopsFile = ./secrets.yaml;
      format = "yaml";
      mode = "0400";
      restartUnits = [ "podman-mc-whitelist-auth.service" ];
    };

    virtualisation.oci-containers.containers.mc-whitelist-auth = {
      inherit (localImage) image;
      pull = "never";
      dependsOn = [ "mc-whitelist-db" ];
      environment = {
        PORT = "3000";
        PUBLIC_BASE_URL = "https://mc.oriom.dev";
        BETTER_AUTH_URL = "https://mc.oriom.dev";
      } // lib.optionalAttrs (cfg.googleClientId != null) {
        GOOGLE_CLIENT_ID = cfg.googleClientId;
      };
      # Secret: DB_URL (holds the database password), BETTER_AUTH_SECRET,
      # GOOGLE_CLIENT_SECRET, AUTHZ_API_TOKEN, ADMIN_EMAIL_ALLOWLIST.
      environmentFiles = [ config.sops.secrets."mc-whitelist-auth/env".path ];
      ports = [ "127.0.0.1:3003:3000" ];
      extraOptions = [
        "--init"
        "--network=mc-whitelist"
        "--network-alias=mc-whitelist-auth.ts.home.arpa"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
        "--pids-limit=192"
        "--memory=384m"
        "--cpus=0.75"
        "--log-driver=journald"
      ];
    };

    systemd.services.podman-mc-whitelist-auth.preStart = localImage.preStart;

    services.caddy.virtualHosts."mc.oriom.dev".extraConfig = ''
      @internal_api path /api/v1/*
      respond @internal_api "Forbidden" 403

      reverse_proxy 127.0.0.1:3003
    '';
  };
}
