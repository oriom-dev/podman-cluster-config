# The webmail's sign-in gateway (session-gateway.py) at https://mail.oriom.dev/session/*
# (stage 5): people sign in on Kanidm's own pages (auth.oriom.dev); this service is
# the confidential Kanidm client (secret, PKCE S256), keeps the refresh token, and
# gives the page short access tokens, which Stalwart accepts through its OIDC
# directory (v1.oidc, stage 6; required). The webmail's config.json gets
# signIn = "session" and Caddy then publishes /session/* instead of Stalwart's own
# sign-in pages (/login, /api/auth, /auth/token, /auth/revoke). README.md, "Sign-in
# with Kanidm".
{ config, lib, pkgs, ... }:
let
  cfg = config.services.oriom-mail;
  scfg = cfg.session;
  python = pkgs.python3.withPackages (ps: [ ps.cryptography ]);
  gateway = pkgs.writeScript "oriom-mail-session" ''
    #!${python.interpreter}
    ${builtins.readFile ./session-gateway.py}
  '';
in
{
  options.services.oriom-mail.session = {
    enable = lib.mkEnableOption ''
      sign-in to the webmail with Kanidm through the gateway at /session/* (needs
      version = "1", v1.oidc and the secret client-secret)'';
    port = lib.mkOption {
      type = lib.types.port;
      default = 8190;
      description = "Loopback port of the gateway (Caddy's upstream for /session/*).";
    };
    clientId = lib.mkOption {
      type = lib.types.str;
      default = "oriom-mail";
      description = "The Kanidm OAuth2 client (confidential); also Stalwart's audience.";
    };
    scopes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "openid"
        "email"
        "profile"
        "urn:ietf:params:oauth:scope:mail"
        "urn:ietf:params:oauth:scope:contacts"
        "urn:ietf:params:oauth:scope:calendars"
      ];
      description = ''
        Scopes asked of Kanidm (its scope map must grant them). Mail, contacts and
        calendars; not urn:stalwart:oauth:scope:security (app passwords, credentials),
        so a token in the page cannot change how the account signs in.
      '';
    };
    maxAge = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30 * 86400;
      description = "Longest session (seconds; the cookie's Max-Age).";
    };
    idle = lib.mkOption {
      type = lib.types.ints.positive;
      default = 14 * 86400;
      description = "A session not used for this long ends (seconds).";
    };
  };

  config = lib.mkIf (cfg.enable && scfg.enable) {
    assertions = [
      {
        assertion = cfg.version == "1" && cfg.v1.oidc.enable && cfg.webmail.enable;
        message = "services.oriom-mail.session needs version = \"1\", v1.oidc.enable and webmail.enable (Stalwart must accept Kanidm's tokens).";
      }
      {
        assertion = builtins.elem scfg.clientId cfg.v1.oidc.audiences
          && lib.hasSuffix "/oauth2/openid/${scfg.clientId}" cfg.v1.oidc.issuerUrl;
        message = "services.oriom-mail.session.clientId must be the client of v1.oidc (issuer and audience).";
      }
      {
        assertion = builtins.elem "client-secret" cfg.secrets;
        message = "services.oriom-mail.session needs \"client-secret\" in services.oriom-mail.secrets.";
      }
    ];

    # The gateway reads its credential only at start: a rotated secret must restart it
    # (on 2026-12-13 it kept the old secret after the rotation until a manual restart).
    sops.secrets."mail/client-secret".restartUnits = [ "oriom-mail-session.service" ];

    systemd.services.oriom-mail-session = {
      description = "oriom mail: webmail sign-in gateway (Kanidm)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment = {
        OIDC_ISSUER = cfg.v1.oidc.issuerUrl;
        OIDC_CLIENT_ID = scfg.clientId;
        OIDC_SCOPES = lib.concatStringsSep " " scfg.scopes;
        PUBLIC_ORIGIN = "https://mail.oriom.dev";
        LISTEN_PORT = toString scfg.port;
        SESSION_DB = "/var/lib/oriom-mail-session/sessions.sqlite";
        SESSION_MAX_AGE = toString scfg.maxAge;
        SESSION_IDLE = toString scfg.idle;
        SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
        PYTHONDONTWRITEBYTECODE = "1";
      };
      serviceConfig = {
        ExecStart = gateway;
        DynamicUser = true;
        StateDirectory = "oriom-mail-session";
        StateDirectoryMode = "0700";
        LoadCredential = [ "client-secret:${config.sops.secrets."mail/client-secret".path}" ];
        Restart = "on-failure";
        RestartSec = 5;
        MemoryHigh = "64M";
        MemoryMax = "128M";
        UMask = "0077";
        CapabilityBoundingSet = [ "" ];
        NoNewPrivileges = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectClock = true;
        ProtectHostname = true;
        ProtectKernelLogs = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        ProtectProc = "invisible";
        ProcSubset = "pid";
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" "~@privileged" ];
      };
    };
  };
}
