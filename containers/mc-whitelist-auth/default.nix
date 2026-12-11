# mc-whitelist-auth: who may join the Minecraft servers, per tenant (README.md).
#
# Three ports in one container (app/src/main.ts):
# - 3000 public: the sign-in pages of every tenant (Host decides the tenant). Published
#   on 127.0.0.1:`publicHostPort`; Caddy serves each tenant's webHost from it, but only
#   for tenants listed in `publicTenants` (a new public site needs the owner's OK).
# - 3001 internal: POST /v1/authorize for Velocity. Not published; only containers on
#   the `mc-whitelist` Podman network reach it, with the authz token.
# - 3002 admin: published on 127.0.0.1:`adminHostPort` only (SSH tunnel), never behind
#   Caddy; signing in needs the admin token.
#
# Tenants and servers come from oriom.minecraft (modules/minecraft.nix,
# hosts/common/minecraft.nix). Data lives in mc-whitelist-db (PostgreSQL).
#
# Secrets (sops, containers/mc-whitelist-auth/secrets.yaml):
# - mc-whitelist-auth_env (existing envfile): DB_URL=postgresql://…
# - opt-in files listed in `secrets` once the owner has added them (sops-nix fails the
#   build on a declared key that is missing): mc-auth-authz-token, mc-auth-admin-token,
#   mc-auth-google-client-secret-<tenant>. Each is mounted read-only into
#   /run/secrets/mc-auth/ without the `mc-auth-` prefix. Without one, its feature is
#   off (503 / sign-in disabled / "準備中") and everything else works.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.mc-whitelist-auth;
  mc = config.oriom.minecraft;
  uid = 65532;

  built = pkgs.callPackage ./package.nix { };
  image = "localhost/mc-whitelist-auth:${built.image.imageTag}";

  googleTenants = lib.attrNames (lib.filterAttrs (_: t: lib.elem "google-workspace" t.methods) mc.tenants);
  knownSecrets = [ "mc-auth-authz-token" "mc-auth-admin-token" ]
    ++ map (t: "mc-auth-google-client-secret-${t}") googleTenants;
  secretFile = name: lib.removePrefix "mc-auth-" name;

  tenantsFile = pkgs.writeText "mc-auth-tenants.json" (builtins.toJSON {
    tenants = lib.mapAttrsToList
      (id: t: {
        inherit id;
        inherit (t) name hosts webHost methods maxAccountsPerUser defaultServer renewal;
        passkey = {
          rpId = if t.passkeyRpId != null then t.passkeyRpId else t.webHost;
          rpName = "${t.name} Minecraft";
        };
        google =
          if lib.elem "google-workspace" t.methods
          then { inherit (t.google) clientId hostedDomain denyEmails; }
          else null;
        servers = mc.serversOf id;
      })
      mc.tenants;
  });
in
{
  imports = [ ../mc-whitelist-db ];

  options.services.mc-whitelist-auth = {
    enable = lib.mkEnableOption "Minecraft sign-in and authorization (mc-whitelist-auth)";

    publicTenants = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "oriom" ];
      description = ''
        Tenants whose sign-in site (webHost) Caddy serves on the Internet. Adding one is
        a new publication: only after the owner's OK and with its DNS pointing here.
      '';
    };

    secrets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "mc-auth-authz-token" "mc-auth-admin-token" "mc-auth-google-client-secret-tompedia" ];
      description = ''
        Keys present in containers/mc-whitelist-auth/secrets.yaml. List one only after
        the owner has added its value. Known: ${lib.concatStringsSep ", " knownSecrets}.
      '';
    };

    publicHostPort = lib.mkOption {
      type = lib.types.port;
      default = 3003;
      description = "Loopback port on the host for the public port (Caddy proxies here).";
    };

    adminHostPort = lib.mkOption {
      type = lib.types.port;
      default = 3004;
      description = "Loopback port on the host for the admin pages (ssh -L 3004:127.0.0.1:3004).";
    };
  };

  config = lib.mkIf cfg.enable {
    services.mc-whitelist-db.enable = true;

    assertions = [
      {
        assertion = lib.all (s: lib.elem s knownSecrets) cfg.secrets;
        message = "services.mc-whitelist-auth.secrets: unknown key (known: ${lib.concatStringsSep ", " knownSecrets})";
      }
      {
        assertion = lib.all (t: mc.tenants ? ${t}) cfg.publicTenants;
        message = "services.mc-whitelist-auth.publicTenants: unknown tenant";
      }
    ];

    sops.secrets = {
      mc-whitelist-auth_env = {
        sopsFile = ./secrets.yaml;
        format = "yaml";
        mode = "0400";
        restartUnits = [ "podman-mc-whitelist-auth.service" ];
      };
    } // lib.genAttrs cfg.secrets (_: {
      sopsFile = ./secrets.yaml;
      format = "yaml";
      # Readable by the app's uid only; mounted read-only.
      uid = uid;
      gid = uid;
      mode = "0400";
      restartUnits = [ "podman-mc-whitelist-auth.service" ];
    });

    virtualisation.oci-containers.containers.mc-whitelist-auth = {
      inherit image;
      imageFile = built.image;
      dependsOn = [ "mc-whitelist-db" ];
      environment = {
        MCA_TENANTS_FILE = "/etc/mc-auth/tenants.json";
        MCA_SECRETS_DIR = "/run/secrets/mc-auth";
        NODE_OPTIONS = "--max-old-space-size=96";
      };
      environmentFiles = [ config.sops.secrets.mc-whitelist-auth_env.path ];
      ports = [
        "127.0.0.1:${toString cfg.publicHostPort}:3000"
        "127.0.0.1:${toString cfg.adminHostPort}:3002"
        # 3001 (authorization API) is not published.
      ];
      volumes = [ "${tenantsFile}:/etc/mc-auth/tenants.json:ro" ]
        ++ map (s: "${config.sops.secrets.${s}.path}:/run/secrets/mc-auth/${secretFile s}:ro") cfg.secrets;
      extraOptions = [
        "--network=mc-whitelist"
        # Velocity (stage C) joins this network and calls http://mc-whitelist-auth:3001.
        "--network-alias=mc-whitelist-auth"
        "--user=${toString uid}:${toString uid}"
        "--read-only"
        "--read-only-tmpfs=false"
        "--tmpfs=/tmp:rw,nosuid,nodev,noexec,size=16m,mode=1777"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
        "--pids-limit=64"
        "--memory=192m"
        "--cpus=0.5"
        "--log-driver=journald"
        # Exec form: the image has no shell.
        "--health-cmd=[\"${built.node}\",\"${built.health}\"]"
        "--health-start-period=30s"
        "--health-interval=30s"
        "--health-timeout=10s"
        "--health-retries=3"
      ];
    };

    services.caddy.virtualHosts = lib.genAttrs
      (map (t: mc.tenants.${t}.webHost) cfg.publicTenants)
      (_: {
        # Only the public port is proxied; the admin and authorization ports are not
        # reachable through Caddy at all. Security headers come from the app.
        extraConfig = ''
          request_body {
            max_size 64KB
          }
          reverse_proxy 127.0.0.1:${toString cfg.publicHostPort}
        '';
      });
  };
}
