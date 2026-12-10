# Mail for oriom.dev: Stalwart (nixpkgs `services.stalwart`, 0.15.x, AGPL build
# without the enterprise feature) running natively on the host. See README.md.
#
#   25/tcp   SMTP, public. Stage 1.5 (MX still at Cloudflare): only the Email
#            Worker's secret address at in.oriom.dev is accepted; oriom.dev
#            recipients are refused without authentication. Stage 2
#            (`directInbound = true`, MX here): oriom.dev with catch-all.
#   465/tcp  SMTP submission, implicit TLS, public (authentication required).
#   127.0.0.1:8180  HTTP (JMAP, management, webadmin). Caddy publishes only the JMAP
#            paths at https://mail.oriom.dev; the rest is reached over SSH or the
#            tailnet (`ssh -L 8180:127.0.0.1:8180`).
#
# TLS: one certificate for mail.oriom.dev from security.acme (HTTP-01, the challenge
# served by Caddy from the acme webroot); Caddy and Stalwart both use it. Stalwart
# reads it through systemd credentials and is restarted on renewal.
# Outbound mail goes over IPv4 only (the VPS has no working IPv6 egress, and
# mail.oriom.dev has no AAAA record).
{ config, lib, pkgs, ... }:
let
  cfg = config.services.oriom-mail;
  domain = "oriom.dev";
  hostname = "mail.${domain}";
  ingestDomain = "in.${domain}";
  credDir = "/run/credentials/stalwart.service";
  cred = name: "%{file:${credDir}/${name}}%";
  has = name: builtins.elem name cfg.secrets;
  sopsPath = name: config.sops.secrets.${name}.path;

  certFiles =
    if cfg.certificate != null then cfg.certificate
    else {
      cert = "${config.security.acme.certs.${hostname}.directory}/fullchain.pem";
      key = "${config.security.acme.certs.${hostname}.directory}/key.pem";
    };

  # Expressions are Stalwart's `if/then/else` blocks (TOML arrays of tables).
  ifElse = cond: yes: no: [ { "if" = cond; "then" = yes; } { "else" = no; } ];

  signatures =
    lib.optional (has "mail-dkim-rsa") "rsa-2026"
    ++ lib.optional (has "mail-dkim-ed25519") "ed25519-2026";
  signList = "[" + lib.concatMapStringsSep ", " (s: "'${s}'") signatures + "]";

  dkimHeaders = [ "From" "To" "Cc" "Date" "Subject" "Message-ID" "Reply-To"
    "In-Reply-To" "References" "MIME-Version" "Content-Type" ];

  # Keys this module owns. Listed in config.local-keys so they are read only from
  # this file (Stalwart otherwise expects them in its database and warns), next to
  # Stalwart's own defaults for local keys.
  localKeys = [
    # Stalwart's defaults (crates/common/src/manager/config.rs, 0.15.5)
    "store.*" "directory.*" "tracer.*" "!server.blocked-ip.*" "!server.allowed-ip.*"
    "server.*" "certificate.*" "config.local-keys.*" "authentication.fallback-admin.*"
    "cluster.*" "storage.data" "storage.blob" "storage.lookup" "storage.fts"
    "storage.directory" "enterprise.license-key"
    # This module
    "http.url" "http.url.*" "http.use-x-forwarded"
    "session.rcpt.directory" "session.rcpt.directory.*"
    "session.rcpt.catch-all" "session.rcpt.catch-all.*"
    "session.data.script" "session.data.script.*"
    "queue.strategy.route" "queue.strategy.route.*"
    "queue.route.oriom-mx.*" "queue.limiter.outbound.*"
    "sieve.trusted.scripts.*" "sieve.untrusted.scripts.*"
    "signature.*" "auth.dkim.sign" "auth.dkim.sign.*"
    "report.domain" "resolver.public-suffix" "resolver.public-suffix.*"
    "resolver.type" "spam-filter.resource" "webadmin.*"
  ];
in
{
  options.services.oriom-mail = {
    enable = lib.mkEnableOption "the oriom.dev mail server (Stalwart)";

    directInbound = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Stage 2: the MX of oriom.dev points here. Accept oriom.dev recipients from
        anyone (catch-all through an `@oriom.dev` alias) and deliver them locally.
        While false (stage 1.5) oriom.dev recipients are refused unless the session is
        authenticated, and mail to oriom.dev is sent to its MX (Cloudflare -> Gmail
        and the Worker) instead of being delivered locally.
      '';
    };

    secrets = lib.mkOption {
      type = lib.types.listOf (lib.types.enum [
        "mail-admin-secret"
        "mail-dkim-rsa"
        "mail-dkim-ed25519"
      ]);
      default = [ ];
      example = [ "mail-admin-secret" "mail-dkim-rsa" "mail-dkim-ed25519" ];
      description = ''
        Secrets present in containers/mail/secrets.yaml (same key names). List a name
        only after the owner has added its value: sops-nix fails the host build on a
        declared key that is missing. A DKIM signature is used only when its key is
        listed here.
      '';
    };

    dkimSelectors = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { rsa = "s2026r"; ed25519 = "s2026e"; };
      description = "DKIM selectors; the DNS records are <selector>._domainkey.oriom.dev.";
    };

    httpPort = lib.mkOption {
      type = lib.types.port;
      default = 8180; # 8080 is headscale
      description = "Loopback port of Stalwart's HTTP listener (JMAP, management).";
    };

    certificate = lib.mkOption {
      type = lib.types.nullOr (lib.types.submodule {
        options.cert = lib.mkOption { type = lib.types.str; };
        options.key = lib.mkOption { type = lib.types.str; };
      });
      default = null;
      description = ''
        Certificate and key files to use instead of security.acme (tests only). With
        it set, no ACME certificate is ordered and Caddy uses its own certificate for
        mail.oriom.dev.
      '';
    };

    caddyLocalCerts = lib.mkOption {
      type = lib.types.bool;
      default = false;
      internal = true;
      description = "Tests: no `useACMEHost` on the Caddy site.";
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      services.stalwart = {
        enable = true;
        # The same as system.stateVersion on kagoya-vps: data in /var/lib/stalwart,
        # everything in RocksDB, logs to the journal.
        stateVersion = "26.05";
        credentials = {
          tls-cert = certFiles.cert;
          tls-key = certFiles.key;
        } // lib.genAttrs cfg.secrets sopsPath;

        settings = {
          config.local-keys = localKeys;

          server = {
            hostname = hostname;
            listener = {
              smtp = {
                bind = [ "[::]:25" ];
                protocol = "smtp";
              };
              submissions = {
                bind = [ "[::]:465" ];
                protocol = "smtp";
                tls.implicit = true;
              };
              http = {
                bind = [ "127.0.0.1:${toString cfg.httpPort}" ];
                protocol = "http";
              };
            };
          };

          certificate.default = {
            cert = cred "tls-cert";
            private-key = cred "tls-key";
            default = true;
          };

          # Behind Caddy: client addresses from X-Forwarded-For (the HTTP listener is
          # loopback only), and public URLs in the JMAP session object.
          http.use-x-forwarded = true;
          http.url = "'https://${hostname}'";

          report.domain = domain;

          authentication.fallback-admin = lib.mkIf (has "mail-admin-secret") {
            user = "admin";
            secret = cred "mail-admin-secret";
          };

          session.rcpt = {
            directory =
              if cfg.directInbound then "'*'"
              else ifElse "rcpt_domain == '${domain}'" "false" "'*'";
            catch-all = cfg.directInbound;
          };

          # The ingest script runs for mail from outside only (not submissions).
          session.data.script = ifElse "is_empty(authenticated_as)" "'oriom-ingest'" "false";

          sieve.trusted.scripts.oriom-ingest.contents =
            builtins.readFile ./sieve/oriom-ingest.sieve;
          sieve.untrusted.scripts.oriom-categories.contents =
            builtins.readFile ./sieve/oriom-categories.sieve;

          queue = {
            strategy.route =
              if cfg.directInbound then
                ifElse "is_local_domain('*', rcpt_domain)" "'local'" "'oriom-mx'"
              else [
                # Stage 1.5: oriom.dev still lives at Cloudflare (-> Gmail and back
                # here through the Worker); never deliver it locally.
                { "if" = "rcpt_domain == '${domain}'"; "then" = "'oriom-mx'"; }
                { "if" = "is_local_domain('*', rcpt_domain)"; "then" = "'local'"; }
                { "else" = "'oriom-mx'"; }
              ];
            # Not "mx": Stalwart writes its own defaults for queue.route.mx.* at first
            # start, which would clash with a local (file-only) key there.
            route.oriom-mx = {
              type = "mx";
              description = "MX delivery route (IPv4 only)";
              limits.mx = 5;
              limits.multihomed = 2;
              ip-lookup = "ipv4_only";
            };
            # A new sending IP: keep volume low and steady. Excess is postponed, not
            # rejected.
            limiter.outbound = {
              per-rcpt-domain = {
                key = [ "rcpt_domain" ];
                rate = "20/1h";
                enable = true;
              };
              per-sender-domain = {
                key = [ "sender_domain" ];
                rate = "200/1d";
                enable = true;
              };
            };
          };

          signature = lib.mkMerge [
            (lib.mkIf (has "mail-dkim-rsa") {
              "rsa-2026" = {
                algorithm = "rsa-sha256";
                domain = domain;
                selector = cfg.dkimSelectors.rsa;
                private-key = cred "mail-dkim-rsa";
                headers = dkimHeaders;
                canonicalization = "relaxed/relaxed";
                report = false;
              };
            })
            (lib.mkIf (has "mail-dkim-ed25519") {
              "ed25519-2026" = {
                algorithm = "ed25519-sha256";
                domain = domain;
                selector = cfg.dkimSelectors.ed25519;
                private-key = cred "mail-dkim-ed25519";
                headers = dkimHeaders;
                canonicalization = "relaxed/relaxed";
                report = false;
              };
            })
          ];
          auth.dkim.sign =
            if signatures == [ ] then "false"
            else ifElse "sender_domain == '${domain}'" signList "false";
        };
      };

      sops.secrets = lib.genAttrs cfg.secrets (_: {
        sopsFile = ./secrets.yaml;
        format = "yaml";
        mode = "0400"; # read by systemd (LoadCredential) as root
        restartUnits = [ "stalwart.service" ];
      });

      systemd.services.stalwart = {
        # Measured on 2026-12-11: about 1.9 GiB available on the VPS. A single
        # account needs far less; raise after a week of measurements if needed.
        serviceConfig = {
          MemoryHigh = "384M";
          MemoryMax = "512M";
        };
      };

      # Consistent dump for restic (containers/backup runs it in the `daily` job).
      # RocksDB cannot be copied while open, so Stalwart stops for the export
      # (about a minute; senders retry, queued mail stays in the database).
      systemd.services.stalwart-export = {
        description = "Stalwart: export all data to /var/lib/stalwart-export";
        path = [ pkgs.coreutils pkgs.util-linux config.systemd.package ];
        serviceConfig.Type = "oneshot";
        script = ''
          set -eu
          out=/var/lib/stalwart-export/data
          systemctl stop stalwart.service
          trap 'systemctl start stalwart.service' EXIT
          install -d -m 0755 /var/lib/stalwart-export
          rm -rf "$out"
          install -d -o ${config.services.stalwart.user} -g ${config.services.stalwart.group} -m 0700 "$out"
          runuser -u ${config.services.stalwart.user} -- \
            ${lib.last config.systemd.services.stalwart.serviceConfig.ExecStart} --export "$out"
          [ -n "$(ls -A "$out")" ] || { echo "stalwart export is empty" >&2; exit 1; }
        '';
      };

      # Only the two SMTP ports are public (owner's OK, 2026-12-11).
      networking.firewall.allowedTCPPorts = [ 25 465 ];

      # https://mail.oriom.dev: only JMAP. Management, webadmin and everything else
      # stays on 127.0.0.1:8180.
      services.caddy.virtualHosts.${hostname} = {
        useACMEHost = lib.mkIf (!cfg.caddyLocalCerts) hostname;
        extraConfig = ''
          @jmap path /.well-known/jmap /jmap /jmap/*
          handle @jmap {
            reverse_proxy 127.0.0.1:${toString cfg.httpPort}
          }
          handle /.well-known/acme-challenge/* {
            root * /var/lib/acme/acme-challenge
            file_server
          }
          handle {
            respond 404
          }
        '';
      };
    }

    (lib.mkIf (cfg.certificate == null) {
      security.acme = {
        acceptTerms = true;
        certs.${hostname} = {
          webroot = "/var/lib/acme/acme-challenge";
          email = "postmaster@${domain}";
          reloadServices = [ "stalwart.service" ];
        };
      };

      # The HTTP-01 challenge on port 80, without Caddy's redirect to HTTPS.
      services.caddy.virtualHosts."http://${hostname}".extraConfig = ''
        handle /.well-known/acme-challenge/* {
          root * /var/lib/acme/acme-challenge
          file_server
        }
        handle {
          redir https://{host}{uri} permanent
        }
      '';

      systemd.services.stalwart = {
        # The self-signed placeholder exists before the first ACME order completes.
        wants = [ "acme-${hostname}.service" ];
        after = [ "acme-${hostname}.service" ];
      };
    })
  ]);
}
