# Kanidm, the identity provider for oriom.dev (OIDC / OAuth2), at https://auth.oriom.dev.
#
# - Kanidm only accepts TLS, so it listens with TLS on 127.0.0.1:8443 and Caddy
#   proxies auth.oriom.dev to it. Both use one certificate from security.acme (HTTP-01,
#   the challenge served by Caddy from the acme webroot), as in containers/mail.
# - No LDAP listener, no provisioning: idm_admin and admin are recovered by the owner
#   on the host (kanidm-recover-account), and people, groups, service accounts and
#   OAuth2 clients are made with the kanidm CLI (reports/kanidm-setup-2026-12-12.md).
#   services.kanidm.provision would reset idm_admin's password on every restart.
# - Logins are protected by Kanidm itself (per-credential softlock, MFA policy on
#   groups) and by a per-address limit on concurrent HTTPS connections; no address is
#   ever banned.
# - Online backups (kanidmd's own consistent copy) go to /var/lib/kanidm/backups;
#   containers/backup stores them in the daily restic job.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.oriom-kanidm;
  hostname = cfg.hostname;
  kanidmCfg = config.services.kanidm;
  backupDir = "/var/lib/kanidm/backups";

  certFiles =
    if cfg.certificate != null then cfg.certificate
    else {
      cert = "${config.security.acme.certs.${hostname}.directory}/fullchain.pem";
      key = "${config.security.acme.certs.${hostname}.directory}/key.pem";
    };

  # The same file as the module's own server.toml (same settings, same generator), for
  # kanidmd's admin commands run by the owner.
  serverConfigFile = (pkgs.formats.toml { }).generate "server.toml"
    (lib.converge (lib.filterAttrsRecursive (_: v: v != null)) kanidmCfg.server.settings);

  # Prints a new random password for admin or idm_admin on the owner's terminal only.
  recoverAccount = pkgs.writeShellScriptBin "kanidm-recover-account" ''
    set -eu
    case "''${1:-}" in
      admin|idm_admin) ;;
      *) echo "usage: sudo kanidm-recover-account admin|idm_admin" >&2; exit 2 ;;
    esac
    exec ${pkgs.util-linux}/bin/runuser -u kanidm -- \
      ${kanidmCfg.package}/bin/kanidmd recover-account -c ${serverConfigFile} "$1"
  '';

  # API tokens for service accounts always expire, after at most maxTokenDays days
  # (Kanidm itself allows tokens without expiry). Run after `kanidm login`.
  apiToken = pkgs.writeShellScriptBin "kanidm-api-token" ''
    set -eu
    if [ $# -lt 2 ] || [ $# -gt 4 ]; then
      echo "usage: kanidm-api-token <service-account> <label> [days (1-${toString cfg.maxTokenDays}, default ${toString cfg.maxTokenDays})] [--readwrite]" >&2
      exit 2
    fi
    account=$1 label=$2 days=${toString cfg.maxTokenDays} rw=
    shift 2
    for arg in "$@"; do
      case "$arg" in
        --readwrite) rw=--readwrite ;;
        *[!0-9]*|"") echo "days must be a number: $arg" >&2; exit 2 ;;
        *) days=$arg ;;
      esac
    done
    if [ "$days" -lt 1 ] || [ "$days" -gt ${toString cfg.maxTokenDays} ]; then
      echo "days must be between 1 and ${toString cfg.maxTokenDays}" >&2
      exit 2
    fi
    expiry=$(${pkgs.coreutils}/bin/date -u -d "+$days days" +%Y-%m-%dT%H:%M:%S+00:00)
    echo "expires: $expiry" >&2
    exec ${kanidmCfg.package}/bin/kanidm service-account api-token generate \
      "$account" "$label" "$expiry" $rw
  '';

  # Per-address limit on concurrent HTTPS connections (iptables, as the NixOS
  # firewall on kagoya-vps; same pattern as containers/mail). Port 443 is shared by
  # every Caddy site, so the limit is generous; only new connections are counted.
  lim = cfg.connectionLimit;
  limitRules = cmd: mask: ''
    ${cmd} -I nixos-fw 1 ! -i lo -p tcp --dport 443 -m conntrack --ctstate NEW -m connlimit --connlimit-above ${toString lim.perAddress} --connlimit-mask ${toString mask} -j REJECT --reject-with tcp-reset
  '';
in
{
  options.services.oriom-kanidm = {
    enable = lib.mkEnableOption "Kanidm at https://auth.oriom.dev";

    hostname = lib.mkOption {
      type = lib.types.str;
      default = "auth.oriom.dev";
      description = ''
        Public host name. It is also Kanidm's domain (WebAuthn RP ID, SPN suffix):
        changing it later needs `kanidmd domain rename` and invalidates passkeys.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8443;
      description = "Loopback port of Kanidm's HTTPS listener.";
    };

    memoryMax = lib.mkOption {
      type = lib.types.str;
      default = "384M";
      description = "Hard memory limit of kanidm.service.";
    };

    memoryHigh = lib.mkOption {
      type = lib.types.str;
      default = "256M";
      description = "Memory use above which kanidm.service is throttled and reclaimed.";
    };

    backupVersions = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7;
      description = "Number of daily online backups kept in ${backupDir}.";
    };

    maxTokenDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 90;
      description = "Longest lifetime of service-account API tokens made with kanidm-api-token.";
    };

    connectionLimit = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Limit concurrent TCP connections to port 443 per address (IPv4 /32, IPv6 /64).";
      };
      perAddress = lib.mkOption {
        type = lib.types.ints.positive;
        default = 64;
        description = "Concurrent connections allowed per address; above it new ones are reset.";
      };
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
        the site.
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
      services.kanidm = {
        # Pinned: each Kanidm minor release migrates the database, and only one minor
        # step at a time is supported (1.12 -> 1.13 -> ...). Move on purpose, after the
        # release notes and with a fresh backup. nixpkgs marks a minor insecure once it
        # is end-of-life (1.10 already is), so the evaluation fails until we move.
        package = pkgs.kanidm_1_12;
        server = {
          enable = true;
          settings = {
            domain = hostname;
            origin = "https://${hostname}";
            bindaddress = "127.0.0.1:${toString cfg.port}";
            ldapbindaddress = null;
            tls_chain = certFiles.cert;
            tls_key = certFiles.key;
            # Caddy is the only client; take the client address from its
            # X-Forwarded-For (logs, auth session records).
            http_client_address_info.x-forward-for = [ "127.0.0.1/32" "::1/128" ];
            online_backup = {
              path = backupDir;
              # UTC on kagoya-vps: 03:00, before the daily restic job (03:30).
              schedule = "00 03 * * *";
              versions = cfg.backupVersions;
            };
          };
        };
        # The kanidm CLI for the owner (login, person, group, service-account, oauth2).
        client = {
          enable = true;
          settings.uri = "https://${hostname}";
        };
      };

      environment.systemPackages = [ recoverAccount apiToken ];

      systemd.services.kanidm.serviceConfig = {
        # Read the ACME key (owned by the certificate's group, Caddy's by default).
        SupplementaryGroups = lib.mkIf (cfg.certificate == null)
          [ config.security.acme.certs.${hostname}.group ];
        MemoryHigh = cfg.memoryHigh;
        MemoryMax = cfg.memoryMax;
        Restart = "on-failure";
        RestartSec = "5s";
      };

      networking.firewall.extraCommands = lib.mkIf lim.enable
        (limitRules "iptables" 32 + limitRules "ip6tables" 64);

      services.caddy.virtualHosts.${hostname} = {
        useACMEHost = lib.mkIf (!cfg.caddyLocalCerts) hostname;
        extraConfig = ''
          # Public, but post-quantum only (owner's decision, 2026-12-13): browsers from
          # Chrome 131, Firefox 132 and Safari 26, Stalwart (rustls) and Python's
          # OpenSSL 3.5 offer ML-KEM-768 + X25519; older clients are refused. The
          # certificate comes from security.acme (HTTP-01 on port 80), not from TLS.
          tls {
            curves x25519mlkem768
          }
          reverse_proxy https://127.0.0.1:${toString cfg.port} {
            # Kanidm's certificate is the one for ${hostname}; verify it by name.
            transport http {
              tls_server_name ${hostname}
              # Both ends are ours: ML-KEM-768 + X25519 only, no classical fallback.
              tls_curves x25519mlkem768
            }
          }
        '';
      };
    }

    (lib.mkIf (cfg.certificate == null) {
      security.acme = {
        acceptTerms = true;
        certs.${hostname} = {
          webroot = "/var/lib/acme/acme-challenge";
          email = "postmaster@oriom.dev";
          reloadServices = [ "kanidm.service" ];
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

      systemd.services.kanidm = {
        # The self-signed placeholder exists before the first ACME order completes.
        wants = [ "acme-${hostname}.service" ];
        after = [ "acme-${hostname}.service" ];
      };
    })
  ]);
}
