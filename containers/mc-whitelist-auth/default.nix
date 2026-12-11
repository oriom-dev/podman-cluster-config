# mc-whitelist-auth: who may join the Minecraft servers, per tenant (README.md).
#
# Three ports in one container (app/src/main.ts):
# - 3000 public: the sign-in pages of every tenant (Host decides the tenant). Published
#   on 127.0.0.1:`publicHostPort`; Caddy serves each tenant's webHost from it, but only
#   for tenants listed in `publicTenants` (a new public site needs the owner's OK).
# - 3001 internal: POST /v1/authorize for Velocity, with the authz token. Published only
#   on 127.0.0.1:`authzHostPort` when Velocity runs here (containers/mc-velocity, host
#   network); never behind Caddy, never on another address.
# - 3002 admin: published on 127.0.0.1:`adminHostPort` only (SSH tunnel), never behind
#   Caddy; signing in needs the admin token.
#
# Tenants and servers come from oriom.minecraft (modules/minecraft.nix,
# hosts/common/minecraft.nix). Data lives in mc-whitelist-db (PostgreSQL).
#
# Secrets (sops, containers/mc-whitelist-auth/secrets.yaml):
# - mc-whitelist-auth_env (existing envfile): the superuser's DB_URL=postgresql://…; given to
#   the app only while mc-auth-db-password is missing (then it connects as mca_app).
# - opt-in files listed in `secrets` once the owner has added them (sops-nix fails the
#   build on a declared key that is missing): mc-auth-authz-token, mc-auth-admin-token,
#   mc-auth-db-password, mc-auth-google-client-secret-<tenant>. Each is mounted read-only into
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
  knownSecrets = [ "mc-auth-authz-token" "mc-auth-admin-token" "mc-auth-db-password" ]
    ++ map (t: "mc-auth-google-client-secret-${t}") googleTenants;
  secretFile = name: lib.removePrefix "mc-auth-" name;
  podman = "${config.virtualisation.podman.package}/bin/podman";
  dbRole = lib.elem "mc-auth-db-password" cfg.secrets;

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
          then { inherit (t.google) clientId hostedDomain; }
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

    authzHostPort = lib.mkOption {
      type = lib.types.nullOr lib.types.port;
      default = null;
      description = ''
        Loopback port for the authorization API (3001). Set by containers/mc-velocity;
        null keeps it unpublished.
      '';
    };

    adminHostPort = lib.mkOption {
      type = lib.types.port;
      default = 3004;
      description = "Loopback port on the host for the admin pages (ssh -L 3004:127.0.0.1:3004).";
    };

    dbAddress = lib.mkOption {
      type = lib.types.str;
      default = "mc-whitelist-db.ts.home.arpa:5432/defaultdb?sslmode=disable";
      description = ''
        host:port/database?options of mc-whitelist-db, without credentials. With
        mc-auth-db-password the app gets only postgresql://mca_app@<this> and reads the
        password from its secret file; the superuser's DB_URL stays out of the container.
      '';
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

    # Without mc-auth-db-password the app still connects with the superuser's DB_URL.
    warnings = lib.optional (!dbRole)
      "mc-whitelist-auth: no mc-auth-db-password; the app connects to PostgreSQL as its superuser (README: 秘密情報)";

    sops.secrets = lib.optionalAttrs (!dbRole) {
      # The superuser's DB_URL, only for the app's legacy setup (no mc-auth-db-password).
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
      } // lib.optionalAttrs dbRole {
        # With mc-auth-db-password: connect as the non-superuser role below. No
        # credentials here; the password comes from /run/secrets/mc-auth/db-password, and
        # the superuser's DB_URL (mc-whitelist-auth_env) is not given to the container.
        DB_URL = "postgresql://mca_app@${cfg.dbAddress}";
        MCA_DB_USER = "mca_app";
      };
      environmentFiles = lib.optional (!dbRole) config.sops.secrets.mc-whitelist-auth_env.path;
      ports = [
        "127.0.0.1:${toString cfg.publicHostPort}:3000"
        "127.0.0.1:${toString cfg.adminHostPort}:3002"
      ] ++ lib.optional (cfg.authzHostPort != null)
        # For Velocity on the host network only; loopback, token required.
        "127.0.0.1:${toString cfg.authzHostPort}:3001";
      volumes = [ "${tenantsFile}:/etc/mc-auth/tenants.json:ro" ]
        ++ map (s: "${config.sops.secrets.${s}.path}:/run/secrets/mc-auth/${secretFile s}:ro") cfg.secrets;
      extraOptions = [
        "--network=mc-whitelist"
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

    # The app's own database role (review M3, 2026-12-11). DB_URL names the container's
    # superuser (POSTGRES_USER), which could also run COPY ... PROGRAM. Once the owner
    # has added mc-auth-db-password, this creates `mca_app` (no superuser, no CREATEDB or
    # CREATEROLE), sets its password, and hands it the mca_ tables; the app then connects
    # as mca_app (MCA_DB_USER). Idempotent; runs before every start of the app.
    systemd.services.mc-whitelist-auth-db-role = lib.mkIf dbRole {
      description = "Non-superuser database role for mc-whitelist-auth";
      requires = [ "podman-mc-whitelist-db.service" ];
      after = [ "podman-mc-whitelist-db.service" ];
      before = [ "podman-mc-whitelist-auth.service" ];
      requiredBy = [ "podman-mc-whitelist-auth.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        pw=$(cat ${config.sops.secrets.mc-auth-db-password.path})
        # Only letters and digits: it is written into SQL below (openssl rand -hex 32).
        [[ $pw =~ ^[A-Za-z0-9]{32,128}$ ]] || { echo "mc-auth-db-password: use 32-128 letters or digits" >&2; exit 1; }
        # On first start the image runs a temporary server on the socket only, then
        # restarts: wait for TCP (the real server) and retry the idempotent SQL below.
        for _ in $(seq 90); do
          ${podman} exec mc-whitelist-db pg_isready -q -h 127.0.0.1 -U whitelist_auth -d defaultdb && break
          sleep 2
        done
        apply() {
        # Through stdin, so the password is in no command line.
        ${podman} exec -i mc-whitelist-db psql -q -v ON_ERROR_STOP=1 -U whitelist_auth -d defaultdb <<SQL
        DO \$\$ BEGIN
          IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'mca_app') THEN CREATE ROLE mca_app; END IF;
        END \$\$;
        ALTER ROLE mca_app LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS
          CONNECTION LIMIT 10 PASSWORD '$pw';
        REVOKE ALL ON DATABASE defaultdb FROM PUBLIC;
        GRANT CONNECT, TEMPORARY ON DATABASE defaultdb TO mca_app;
        GRANT USAGE, CREATE ON SCHEMA public TO mca_app;
        DO \$\$ DECLARE r record; BEGIN
          FOR r IN SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                   WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p') AND c.relname LIKE 'mca\_%'
                     AND pg_get_userbyid(c.relowner) <> 'mca_app' LOOP
            EXECUTE format('ALTER TABLE public.%I OWNER TO mca_app', r.relname);
          END LOOP;
        END \$\$;
        SQL
        }
        for i in $(seq 15); do
          apply && exit 0
          echo "mc-whitelist-auth-db-role: attempt $i failed, retrying" >&2
          sleep 2
        done
        exit 1
      '';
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
