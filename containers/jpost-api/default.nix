{ config, lib, ... }:
let
  cfg = config.services.jpost-api;
  localImage = import ../../lib/local-image.nix {
    inherit lib;
    podman = config.virtualisation.podman.package;
  } {
    name = "jpost-api";
    # Only files the Containerfile copies; edits elsewhere must not rebuild the image.
    context = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [ ./Containerfile ./src ];
    };
  };
in
{
  options.services.jpost-api = {
    enable = lib.mkEnableOption "JPost API proxy";
    # Not secret: plain settings. While null, the value comes from the env secret.
    apiHost = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "JPOST_API_HOST: host name of the Japan Post API.";
    };
    clientId = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "JPOST_CLIENT_ID: the API client ID (its secret stays in secrets.yaml).";
    };
  };

  config = lib.mkIf cfg.enable {
    sops.secrets."jpost-api/env" = {
      key = lib.mkDefault "env";
      sopsFile = ./secrets.yaml;
      format = "yaml";
      mode = "0400";
      restartUnits = [ "podman-jpost-api.service" ];
    };

    virtualisation.oci-containers.containers.jpost-api = {
      inherit (localImage) image;
      pull = "never";
      # Secret: PROXY_AUTH_TOKEN, JPOST_CLIENT_SECRET (and, until the options above are
      # set, JPOST_API_HOST and JPOST_CLIENT_ID).
      environment = lib.optionalAttrs (cfg.apiHost != null) { JPOST_API_HOST = cfg.apiHost; }
        // lib.optionalAttrs (cfg.clientId != null) { JPOST_CLIENT_ID = cfg.clientId; };
      environmentFiles = [ config.sops.secrets."jpost-api/env".path ];
      ports = [ "127.0.0.1:3002:8080" ];
      extraOptions = [
        "--init"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
        "--pids-limit=128"
        "--memory=192m"
        "--cpus=0.5"
        "--log-driver=journald"
      ];
    };

    systemd.services.podman-jpost-api.preStart = localImage.preStart;

    services.caddy.virtualHosts."jpost.oriom.dev".extraConfig = ''
      reverse_proxy 127.0.0.1:3002
    '';
  };
}
