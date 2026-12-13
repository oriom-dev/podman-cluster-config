# Mail for oriom.dev: Stalwart (nixpkgs `services.stalwart`, 0.15.x, AGPL build
# without the enterprise feature) running natively on the host. See README.md.
#
#   25/tcp   SMTP, public. Stage 2 (`directInbound = true`, MX of oriom.dev here):
#            oriom.dev from anyone, catch-all, delivered locally. Without it,
#            oriom.dev recipients are refused unless the session is authenticated.
#   465/tcp  SMTP submission, implicit TLS, public (authentication required).
#   993/tcp  IMAP, implicit TLS 1.3 only, public (`imap.enable`). No 143, no STARTTLS.
#   127.0.0.1:8180  HTTP (JMAP, management, webadmin). Caddy publishes only the JMAP
#            paths at https://mail.oriom.dev; the rest is reached over SSH
#            (`ssh -L 8180:127.0.0.1:8180`).
#   127.0.0.1:8181  HTTP, the same service for the webadmin on the operator's Tailscale
#            tailnet (`adminTailnet`): a userspace tailscaled container hosts the
#            Tailscale Service svc:mail-admin (https://mail-admin.<tailnet>.ts.net) and
#            proxies to this port only. Not on the Internet.
#
# TLS: one certificate for mail.oriom.dev from security.acme (HTTP-01, the challenge
# served by Caddy from the acme webroot); Caddy and Stalwart both use it. Stalwart
# reads it through systemd credentials and is restarted on renewal.
# Outbound mail goes over IPv4 unless outboundIPv6 is set.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.oriom-mail;
  domain = "oriom.dev";
  hostname = "mail.${domain}";
  credDir = "/run/credentials/stalwart.service";
  cred = name: "%{file:${credDir}/${name}}%";
  has = name: builtins.elem name cfg.secrets;
  v015 = cfg.version == "0.15";
  # nixpkgs' 0.15.5 with upstream's 0.16.0 fix of the HTTP auth cache (patches/).
  stalwart015 = pkgs.stalwart.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [ ./patches/auth-cache-expiry.patch ];
  });

  # oriom-mail-migrate (migrate.sh; README, "Stalwart 1.x").
  migrateTool = pkgs.writeShellApplication {
    name = "oriom-mail-migrate";
    runtimeInputs = [ pkgs.stalwart-vandelay cfg.v1.cliPackage pkgs.jq pkgs.curl pkgs.coreutils pkgs.gnused pkgs.gnugrep config.systemd.package ];
    # Shellcheck: the heredoc's TOML expressions look like shell to it.
    excludeShellChecks = [ "SC2016" ];
    # @V1_PORT@: v1.nix's provisionPort (1.x in maintenance listens there only).
    text = lib.replaceStrings
      [ "@WORK@" "@DUMP@" "@SCRATCH_PORT@" "@V1_PORT@" "@DOMAIN@" "@S015@" ]
      [ "/var/lib/oriom-mail-migrate" "/var/lib/stalwart-export/data" "18180" "18181"
        domain "${stalwart015}/bin/stalwart" ]
      (builtins.readFile ./migrate.sh);
  };
  # sops-nix names secrets per host, so each is "mail/<key>"; the key in
  # containers/mail/secrets.yaml and the systemd credential are the bare name.
  sopsName = name: "mail/${name}";
  sopsPath = name: config.sops.secrets.${sopsName name}.path;

  certFiles =
    if cfg.certificate != null then cfg.certificate
    else {
      cert = "${config.security.acme.certs.${hostname}.directory}/fullchain.pem";
      key = "${config.security.acme.certs.${hostname}.directory}/key.pem";
    };

  # The webmail's files with this host's config.json.
  webmailSite = pkgs.runCommand "oriom-webmail-site" { } ''
    cp -r ${cfg.webmail.package} $out
    chmod -R u+w $out
    cp ${pkgs.writeText "config.json" (builtins.toJSON cfg.webmail.settings)} $out/config.json
  '';
  # Headers on every response of the webmail host (webmail README, "Response headers").
  webmailHeaders = ''
    header {
      Strict-Transport-Security "max-age=31536000; includeSubDomains"
      X-Content-Type-Options "nosniff"
      Referrer-Policy "no-referrer"
      Cross-Origin-Opener-Policy "same-origin"
      Cross-Origin-Resource-Policy "same-origin"
      Permissions-Policy "camera=(), microphone=(), geolocation=(), payment=(), usb=(), interest-cohort=()"
      -Server
    }
  '';

  # For the webmail's pages (see the webmail README). img-src https: is for remote
  # images the user allowed; the mail frame's own CSP blocks them until then.
  webmailCsp = lib.concatStringsSep "; " [
    "default-src 'self'"
    "script-src 'self' 'unsafe-inline'"
    "style-src 'self' 'unsafe-inline'"
    "img-src 'self' data: blob: https:"
    "media-src 'self' blob: https:"
    "font-src 'self' data:"
    "connect-src 'self'"
    "frame-src 'self' blob:"
    "worker-src 'self' blob:"
    "object-src 'none'"
    "base-uri 'none'"
    "form-action 'self'"
    "frame-ancestors 'none'"
  ];

  # Expressions are Stalwart's `if/then/else` blocks (TOML arrays of tables).
  ifElse = cond: yes: no: [ { "if" = cond; "then" = yes; } { "else" = no; } ];

  signatures =
    lib.optional (has "dkim-rsa") "rsa-2026"
    ++ lib.optional (has "dkim-ed25519") "ed25519-2026";
  signList = "[" + lib.concatMapStringsSep ", " (s: "'${s}'") signatures + "]";
  # DSNs and anything else Stalwart signs on its own (its default names these
  # signatures rsa-oriom.dev / ed25519-oriom.dev, which do not exist here).
  ownSign = if signatures == [ ] then "false" else signList;

  srcIPs = lib.optional (cfg.sourceAddresses.ipv4 != null) cfg.sourceAddresses.ipv4
    ++ lib.optional (cfg.outboundIPv6 && cfg.sourceAddresses.ipv6 != null) cfg.sourceAddresses.ipv6;

  # The global user script, with the Gmail copy when it is on. The address comes
  # from the copy-to secret when Stalwart loads its configuration.
  categoriesScript =
    let
      base = builtins.readFile ./sieve/oriom-categories.sieve;
      copy = builtins.replaceStrings [ "@COPY_TO@" ] [ (cred "copy-to") ]
        (builtins.readFile ./sieve/gmail-copy.sieve);
    in
    builtins.replaceStrings [ "# @gmail-copy@\n" ]
      [ (if cfg.gmailCopy.enable then copy else "") ] base;

  ts = cfg.adminTailnet;
  adminHost = "${lib.removePrefix "svc:" ts.service}.${ts.tailnetDomain}";
  # tailscaled terminates TLS with the Service's certificate (issued by Tailscale) and
  # proxies plain HTTP to Stalwart's admin listener.
  adminServe = pkgs.writeTextDir "serve.json" (builtins.toJSON {
    Services.${ts.service} = {
      TCP."443".HTTPS = true;
      Web."${adminHost}:443".Handlers."/".Proxy = "http://127.0.0.1:${toString ts.port}";
    };
  });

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
    "oauth.expiry.refresh-token" "oauth.expiry.refresh-token-renew"
    "session.rcpt.directory" "session.rcpt.directory.*"
    "session.rcpt.catch-all" "session.rcpt.catch-all.*"
    "session.data.script" "session.data.script.*"
    "queue.strategy.route" "queue.strategy.route.*"
    "queue.route.oriom-mx.*" "queue.limiter.outbound.*"
    "queue.connection.oriom.*" "queue.strategy.connection" "queue.strategy.connection.*"
    "sieve.trusted.scripts.*" "sieve.untrusted.scripts.*"
    "sieve.trusted.sign" "sieve.trusted.sign.*"
    "session.data.limits.size" "email.auto-expunge"
    "signature.*" "auth.dkim.sign" "auth.dkim.sign.*"
    "report.domain" "report.dsn.*" "report.dkim.*" "report.spf.*" "report.dmarc.*"
    "report.tls.*" "auth.arc.seal" "auth.arc.seal.*"
    "resolver.public-suffix" "resolver.public-suffix.*"
    "resolver.type" "spam-filter.resource" "webadmin.*"
    "tracing.level.*"
  ];

  # Per-address connection limits for the public mail ports, ahead of the NixOS
  # firewall's accept rules (iptables; the chain is rebuilt on every firewall start).
  # Only new connections are counted; IPv6 per /64.
  lim = cfg.connectionLimits;
  mailPorts = lib.concatMapStringsSep "," toString ([ 25 465 ] ++ lib.optional cfg.imap.enable 993);
  limitRules = cmd: mask: name: ''
    ${cmd} -I nixos-fw 1 ! -i lo -p tcp -m multiport --dports ${mailPorts} -m conntrack --ctstate NEW -m hashlimit --hashlimit-name ${name} --hashlimit-mode srcip --hashlimit-srcmask ${toString mask} --hashlimit-above ${toString lim.newPerMinute}/minute --hashlimit-burst ${toString lim.burst} -j DROP
    ${cmd} -I nixos-fw 1 ! -i lo -p tcp -m multiport --dports ${mailPorts} -m conntrack --ctstate NEW -m connlimit --connlimit-above ${toString lim.perAddress} --connlimit-mask ${toString mask} -j REJECT --reject-with tcp-reset
  '';
in
{
  imports = [ ./v1.nix ./session.nix ];

  options.services.oriom-mail = {
    enable = lib.mkEnableOption "the oriom.dev mail server (Stalwart)";

    version = lib.mkOption {
      type = lib.types.enum [ "0.15" "1" ];
      default = "0.15";
      description = ''
        Stalwart release line. "0.15": nixpkgs' services.stalwart, data in
        /var/lib/stalwart. "1": Stalwart 1.x run by ./v1.nix, data in
        /var/lib/stalwart-v1 (the 0.15 data is kept). Moving between them copies the
        mail with vandelay (README, "Stalwart 1.x"); switching this alone starts
        with an empty server.
      '';
    };

    v1 = {
      package = lib.mkPackageOption pkgs "stalwart_1" { };
      cliPackage = lib.mkPackageOption pkgs "stalwart-cli" { };

      catchAllAddress = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "owner@oriom.dev";
        description = ''
          Account address that receives mail for unknown oriom.dev addresses (the
          catch-all of directInbound). 1.x keeps it on the domain, not as an alias.
        '';
      };

      maxAppPasswords = lib.mkOption {
        type = lib.types.ints.positive;
        default = 10;
        description = "App passwords per account (IMAP, SMTP and other Basic logins).";
      };

      refreshTokenExpiry = lib.mkOption {
        type = lib.types.str;
        default = "1d";
        description = ''
          Lifetime of Stalwart's own OAuth refresh tokens without use (web interface,
          stalwart-cli). Kept at 1d as with 0.15 (owner's decision).
        '';
      };

      oidc = {
        enable = lib.mkEnableOption ''
          Kanidm as the account directory: sign-in with Kanidm (OIDC bearer tokens).
          Passwords are then not accepted for Basic logins (IMAP, SMTP); app passwords
          and the recovery administrator still are'';
        issuerUrl = lib.mkOption {
          type = lib.types.str;
          example = "https://auth.oriom.dev/oauth2/openid/oriom-mail";
          description = ''
            Issuer of the Kanidm OAuth2 client. Kanidm has one issuer per client and
            Stalwart takes one issuer, so every app that gets tokens for Stalwart (the
            webmail too) uses this one client.
          '';
        };
        audiences = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          example = [ "oriom-mail" ];
          description = "Accepted `aud` values: the Kanidm client ids whose tokens Stalwart takes.";
        };
        claimUsername = lib.mkOption {
          type = lib.types.str;
          default = "preferred_username";
          description = ''
            Claim with the login name; without an `@` the domain oriom.dev is added.
            Kanidm puts the SPN (name@auth.oriom.dev) there unless the client has
            prefer-short-username set.
          '';
        };
        unscopedTokens = lib.mkOption {
          type = lib.types.enum [ "reject" "interoperable" "full" ];
          default = "interoperable";
          description = ''
            Tokens without the urn:ietf:params:oauth:scope:* and urn:stalwart:oauth:scope:*
            scopes: "interoperable" gives mail, contacts, calendars and files, never
            management. A token with scopes gets only those (app passwords need
            urn:stalwart:oauth:scope:security; Kanidm can put URN scopes in a scope map).
          '';
        };
      };

      extraPlan = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        default = [ ];
        internal = true;
        description = "Operations appended to the plan (tests: offline DNS, sender checks off).";
      };

      plan = lib.mkOption {
        type = lib.types.package;
        readOnly = true;
        description = "The NDJSON plan given to `stalwart-cli apply` (secrets are file references).";
      };
    };

    directInbound = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Stage 2: the MX of oriom.dev points here. Accept oriom.dev recipients from
        anyone (catch-all through an `@oriom.dev` alias) and deliver them locally.
        While false, oriom.dev recipients are refused unless the session is
        authenticated, and mail to oriom.dev is sent to its MX instead of being
        delivered locally.
      '';
    };

    secrets = lib.mkOption {
      type = lib.types.listOf (lib.types.enum [
        "fallback-admin-hash"
        "dkim-rsa"
        "dkim-ed25519"
        "copy-to"
        # version = "1": a hash of the recovery administrator's password (argon2id or
        # sha512-crypt); Stalwart verifies against it. Provisioning and
        # oriom-mail-migrate use one-time administrators of their own (v1.nix).
        "admin-password-hash"
        # session.enable: the client secret of the Kanidm client oriom-mail (the
        # gateway's; `kanidm system oauth2 show-basic-secret oriom-mail`).
        "client-secret"
      ]);
      default = [ ];
      example = [ "fallback-admin-hash" "dkim-rsa" "dkim-ed25519" ];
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

    imap.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        IMAP on 993/tcp for mail clients (Thunderbird), public over IPv4 and IPv6:
        implicit TLS with TLS 1.3 only. No 143 and no STARTTLS. Accounts should have
        TOTP set, so that only app passwords work here (README).
      '';
    };

    migration.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Install `oriom-mail-migrate` (migrate.sh), vandelay and stalwart-cli: copies
        the accounts of 0.15 into 1.x through archives in /var/lib/oriom-mail-migrate
        (README, "Stalwart 1.x"). Run by hand; nothing runs by itself, and 0.15 is only
        read (from stalwart-export's dump).
      '';
    };

    gmailImport.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Install `oriom-gmail-import` (lib/mail/gmail-import.py): copies the oriom.dev
        mail Cloudflare forwarded to Gmail into a Stalwart account, filed like received
        mail. Run by hand, once (README, "Import from Gmail"); nothing runs by itself.
      '';
    };

    connectionLimits = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Firewall limits per client address (IPv4, IPv6 /64) on the public mail ports
          (25, 465, 993): concurrent connections and new connections per minute. Over
          the limit, new connections are reset (concurrent) or dropped (rate).
        '';
      };
      perAddress = lib.mkOption {
        type = lib.types.ints.positive;
        default = 20;
        description = "Concurrent connections per address.";
      };
      newPerMinute = lib.mkOption {
        type = lib.types.ints.positive;
        default = 60;
        description = "New connections per address and minute (after the burst).";
      };
      burst = lib.mkOption {
        type = lib.types.ints.positive;
        default = 120;
        description = "New connections an address may open at once before the rate applies.";
      };
    };

    gmailCopy.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Redirect a copy of every received message that is not spam to the address in
        the copy-to secret (the owner's Gmail, as insurance while moving).
        Requires "copy-to" in `secrets`. Stalwart has no SRS: the copy's
        envelope sender is the account's own address (README).
      '';
    };

    junkRetention = lib.mkOption {
      type = lib.types.str;
      default = "30d";
      description = ''
        How long messages stay in Junk (and Trash) before Stalwart deletes them
        (`email.auto-expunge`).
      '';
    };

    reportAnalysis = {
      keepMessages = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          DMARC aggregate, TLS-RPT and ARF reports sent to postmaster@oriom.dev are
          parsed and stored for the webadmin. True: the report mail is also delivered
          to the mailbox as usual. False: it is only parsed and stored.
        '';
      };
      retention = lib.mkOption {
        type = lib.types.str;
        default = "30d";
        description = "How long parsed reports are kept.";
      };
    };

    greylist = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "30d";
      description = ''
        Greylisting: refuse the first message of each sender/recipient pair with a
        4xx and accept it when the sender retries; the pair is remembered for this
        long. Off (null) by default: it delays one-time codes and first mails by the
        sender's retry interval.
      '';
    };

    sourceAddresses = {
      ipv4 = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Source address of outgoing SMTP over IPv4 (must have its PTR).";
      };
      ipv6 = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Source address of outgoing SMTP over IPv6. On kagoya-vps only the assigned
          static address is routed (SLAAC and temporary addresses are dropped by the
          provider), so it is pinned here.
        '';
      };
    };

    outboundIPv6 = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Deliver over IPv6 when the receiving MX has it (IPv6 first, then IPv4).
        Leave off until mail.oriom.dev has an AAAA record and the IPv6 address has a
        PTR to mail.oriom.dev: large providers reject IPv6 mail without one.
      '';
    };

    googleIPv4Only = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Stalwart 1.x with outboundIPv6: deliver to domains whose MX is Google's
        (google.com, googlemail.com: Gmail and Google Workspace) over IPv4 only; other
        domains keep IPv6 first. Off: every domain IPv6 first. Either way the plan
        writes the whole route rule, so turning it off and deploying undoes it.
      '';
    };

    fallbackAdmin = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        The `admin` fallback account from the fallback-admin-hash secret. Turn off once
        a regular administrator account exists in Stalwart's directory (README).
      '';
    };

    adminTailnet = {
      enable = lib.mkEnableOption ''
        the webadmin and management API on the operator's Tailscale tailnet, through a
        Tailscale Service hosted by a userspace tailscaled sidecar (as for
        cluster-dashboard). Needs the tailscale-authkey secret (TS_AUTHKEY=...)'';
      service = lib.mkOption {
        type = lib.types.strMatching "svc:[a-z0-9-]+";
        default = "svc:mail-admin";
        description = "Tailscale Service the sidecar hosts (HTTPS on TCP 443).";
      };
      tailnetDomain = lib.mkOption {
        type = lib.types.strMatching "[a-z0-9-]+\\.ts\\.net";
        default = "tailc8f497.ts.net";
        description = "MagicDNS suffix of the tailnet; the URL is https://<service>.<tailnetDomain>/.";
      };
      hostname = lib.mkOption {
        type = lib.types.str;
        default = "kytos-mail-admin";
        description = ''
          Device name of the sidecar in the tailnet. Not the Service name: the tailnet
          would rename a device that takes it (mail-admin-1). Changing it needs no new
          login: containerboot applies it with `tailscale set --hostname`.
        '';
      };
      tags = lib.mkOption {
        type = lib.types.listOf (lib.types.strMatching "tag:[a-z0-9-]+");
        default = [ "tag:svc" ];
        description = "Tags requested at login; Services can only be hosted by tagged devices.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 8181;
        description = "Loopback port of Stalwart's admin HTTP listener (the sidecar's only upstream).";
      };
      authKey = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Load the auth key from the tailscale-authkey secret. Only the first login
          uses it (TS_AUTH_ONCE; the node state stays in /var/lib/mail-admin-ts). Set
          false once the sidecar is registered and the key is removed from
          secrets.yaml; set true again with a new key to register it anew.
        '';
      };
    };

    webmail = {
      enable = lib.mkEnableOption ''
        the static webmail (gitlab.com/oriom/webmail) at https://mail.oriom.dev/.
        Besides the files, Caddy then passes POST /api/oauth and POST /auth/token to
        Stalwart (sign-in: password and TOTP for a one-time code, code for a token).
        Publishing it needs the owner's OK'';
      package = lib.mkOption {
        type = lib.types.package;
        description = "The built site: the webmail flake's packages.<system>.webmail.";
      };
      settings = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = {
          appName = "oriom mail";
          # Empty: JMAP on the same origin.
          jmapServerUrl = "";
          oauthClientId = "oriom-webmail";
          # Only the Authentication-Results header Stalwart writes (server.hostname)
          # is shown, never one the sender added.
          authServId = hostname;
        } // lib.optionalAttrs (!v015) {
          # 1.x has no /api/oauth: Stalwart's own sign-in page (/login, authorization
          # code with PKCE). Without it the webmail uses its password form (0.15).
          # With session.enable: Kanidm through the gateway at /session/*.
          signIn = if cfg.session.enable then "session" else "authorize";
        };
        description = "Served as /config.json (read by the webmail at start).";
      };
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
      services.stalwart = lib.mkIf v015 {
        enable = true;
        # nixpkgs' 0.15.5 with upstream's 0.16.0 fix of the HTTP auth cache: an
        # expired OAuth token was accepted from the cache (patches/, README). Built
        # from source.
        package = stalwart015;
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
              # Upper bounds per listener (Stalwart's default is 8192), so a flood
              # cannot hold every task and the memory limit below.
              smtp = {
                bind = [ "[::]:25" ];
                protocol = "smtp";
                max-connections = 512;
              };
              submissions = {
                bind = [ "[::]:465" ];
                protocol = "smtp";
                tls.implicit = true;
                max-connections = 128;
              };
              imaps = lib.mkIf cfg.imap.enable {
                bind = [ "[::]:993" ];
                protocol = "imap";
                tls.implicit = true;
                # rustls: TLS 1.2 and 1.3 with AEAD ciphers only; 993 takes 1.3 only.
                tls.disable-protocols = [ "TLSv1.2" ];
                max-connections = 256;
              };
              http = {
                bind = [ "127.0.0.1:${toString cfg.httpPort}" ];
                protocol = "http";
              };
              admin = lib.mkIf ts.enable {
                bind = [ "127.0.0.1:${toString ts.port}" ];
                protocol = "http";
              };
            };
          };

          # No ban for failed logins (owner's decision, 2026-12-11): it counts per IP
          # and per login name, so an attacker who changes IP is not stopped, while the
          # owner can be locked out. Logins are protected by TOTP (the main password
          # alone does not work for IMAP/SMTP) and long app passwords; floods by the
          # firewall limits (connectionLimits) and max-connections. The other bans
          # (scan: HTTP scanner paths, abuse: failed RCPT, loiter: idle SMTP sessions)
          # stay at Stalwart's defaults: normal mail clients do not trigger them.
          server.auto-ban.auth.rate = "false";
          # Failed logins are logged (Stalwart logs them at debug level otherwise):
          # "Authentication failed" with the client address and the login name.
          tracing.level."auth.failed" = "info";

          certificate.default = {
            cert = cred "tls-cert";
            private-key = cred "tls-key";
            default = true;
          };

          # Behind Caddy: client addresses from X-Forwarded-For (the HTTP listener is
          # loopback only), and public URLs in the JMAP session object.
          http.use-x-forwarded = true;
          # URLs Stalwart puts in responses (JMAP session, OAuth for the webadmin
          # login) follow the listener the request came in on.
          http.url =
            if ts.enable then ifElse "listener == 'admin'" "'https://${adminHost}'" "'https://${hostname}'"
            else "'https://${hostname}'";

          # OAuth refresh tokens (webmail, webadmin). Stalwart 0.15.5 cannot revoke
          # one token, and logging out only forgets it in the browser, so a stolen
          # refresh token works until it expires (default 30d). 1d: the webmail keeps
          # it per tab (sessionStorage) and renews it while the tab is open, so a
          # day is never in the way. A token renews once it has less than 12h left;
          # one unused for a day is dead. Tokens over 1h are bound to the password
          # hash: changing the password kills every refresh token (README).
          oauth.expiry = {
            refresh-token = "1d";
            refresh-token-renew = "12h";
          };

          # Outgoing reports stay off: no DMARC/TLS aggregate reports and no
          # DKIM/SPF/DMARC failure reports to other domains from a new IP (failure
          # reports would mostly go to forged senders). Revisit once sending is
          # established.
          report = {
            domain = domain;
            dsn.sign = ownSign;
            dkim.send = "false";
            spf.send = "false";
            dmarc.send = "false";
            dmarc.aggregate.send = "never";
            tls.aggregate.send = "never";
            # Incoming reports (DMARC aggregate, TLS-RPT, ARF) to postmaster@ are
            # parsed and kept for the webadmin. One string, not a list: Stalwart
            # writes the default "postmaster@*" under this same key at first start,
            # and this file's value wins over it.
            analysis = {
              addresses = "postmaster@${domain}";
              forward = cfg.reportAnalysis.keepMessages;
              store = cfg.reportAnalysis.retention;
            };
          };
          # Received mail is not ARC-sealed (Gmail is unlikely to trust a new sealer
          # for the gmailCopy redirects; revisit if copies land in spam).
          auth.arc.seal = "false";

          # Redirects made by Sieve (gmailCopy) are signed with this module's keys,
          # not Stalwart's default names (rsa-oriom.dev, which do not exist here).
          sieve.trusted.sign = ownSign;

          authentication.fallback-admin = lib.mkIf (has "fallback-admin-hash" && cfg.fallbackAdmin) {
            user = "admin";
            secret = cred "fallback-admin-hash";
          };

          # A domain or address not found is remembered for a minute only (Stalwart's
          # default is an hour), so a domain or alias added in the webadmin takes
          # effect at once even if mail for it was refused just before.
          directory.internal.cache.ttl.negative = "1m";

          session.rcpt = {
            # false = not a local recipient: only an authenticated session may use it.
            directory =
              if cfg.directInbound then "'*'"
              else ifElse "rcpt_domain == '${domain}'" "false" "'*'";
            catch-all = cfg.directInbound;
          };
          # Larger messages are refused at MAIL FROM (SIZE) or DATA with a 5xx, so the
          # sender gets the bounce from its own server. Gmail's limit is about the same.
          session.data.limits.size = 26214400; # 25 MiB

          # Spam filter (on by default; its rules, DNSBLs included, are downloaded at
          # start). It only tags: from score 5 the category script files the message
          # in Junk, where the owner can read it (owner's decision, 2026-12-11).
          # spam-filter.score.reject and .discard stay unset, and SPF/DKIM/DMARC/
          # iprev keep Stalwart's "relaxed" checks (results recorded, nothing
          # refused). Refused at SMTP: relay, unknown domains, protocol errors, the
          # size limit and rate limits, each logged with its reason.
          email.auto-expunge = cfg.junkRetention;
          spam-filter.grey-list.duration = lib.mkIf (cfg.greylist != null) cfg.greylist;

          # The ingest script runs for mail from outside; submissions get a check that
          # the From header is the (account-checked) envelope sender.
          session.data.script = ifElse "is_empty(authenticated_as)" "'oriom-ingest'" "'oriom-submit'";

          sieve.trusted.scripts.oriom-ingest.contents =
            builtins.readFile ./sieve/oriom-ingest.sieve;
          sieve.trusted.scripts.oriom-submit.contents =
            builtins.readFile ./sieve/oriom-submit.sieve;
          sieve.untrusted.scripts.oriom-categories.contents = categoriesScript;

          queue = {
            strategy.route =
              if cfg.directInbound then
                ifElse "is_local_domain('*', rcpt_domain)" "'local'" "'oriom-mx'"
              else [
                # The MX of oriom.dev is elsewhere: never deliver it locally.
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
              ip-lookup = if cfg.outboundIPv6 then "ipv6_then_ipv4" else "ipv4_only";
            };
            # Fixed source addresses (and the HELO name) for outgoing connections.
            connection.oriom = lib.mkIf (srcIPs != [ ]) {
              source-ips = srcIPs;
              ehlo-hostname = hostname;
            };
            strategy.connection = lib.mkIf (srcIPs != [ ]) "'oriom'";
            # A new sending IP: keep volume low and steady. Excess is postponed, not
            # rejected.
            limiter.outbound = {
              # Only mail leaving the server; local delivery is not limited.
              per-rcpt-domain = {
                key = [ "rcpt_domain" ];
                rate = "20/1h";
                match = "!is_local_domain('*', rcpt_domain)";
                enable = true;
              };
              per-sender-domain = {
                key = [ "sender_domain" ];
                rate = "200/1d";
                match = "!is_local_domain('*', rcpt_domain)";
                enable = true;
              };
            };
            # Inbound limits are Stalwart's defaults, written to the database at
            # first start: "ip" = 5 connections/s per client, "sender" = 25/h per
            # sender domain and recipient. Excess is refused with a 4xx (the sender
            # retries), never dropped.
          };

          signature = lib.mkMerge [
            (lib.mkIf (has "dkim-rsa") {
              "rsa-2026" = {
                algorithm = "rsa-sha256";
                domain = domain;
                selector = cfg.dkimSelectors.rsa;
                private-key = cred "dkim-rsa";
                headers = dkimHeaders;
                canonicalization = "relaxed/relaxed";
                report = false;
              };
            })
            (lib.mkIf (has "dkim-ed25519") {
              "ed25519-2026" = {
                algorithm = "ed25519-sha256";
                domain = domain;
                selector = cfg.dkimSelectors.ed25519;
                private-key = cred "dkim-ed25519";
                headers = dkimHeaders;
                canonicalization = "relaxed/relaxed";
                report = false;
              };
            })
          ];
          auth.dkim.sign =
            if signatures == [ ] then "false"
            else ifElse "!is_empty(authenticated_as) && sender_domain == '${domain}'" signList "false";
        };
      };

      environment.systemPackages = lib.optional cfg.gmailImport.enable
        (pkgs.writeShellScriptBin "oriom-gmail-import" ''
          exec ${pkgs.python3}/bin/python3 ${../../lib/mail/gmail-import.py} "$@"
        '')
      ++ lib.optionals cfg.migration.enable [ migrateTool pkgs.stalwart-vandelay cfg.v1.cliPackage ];

      assertions = [ {
        assertion = cfg.gmailCopy.enable -> has "copy-to";
        message = "services.oriom-mail.gmailCopy needs \"copy-to\" in services.oriom-mail.secrets.";
      } ];

      sops.secrets = lib.listToAttrs (map (name: lib.nameValuePair (sopsName name) {
        sopsFile = ./secrets.yaml;
        key = lib.mkDefault name;
        format = "yaml";
        mode = "0400"; # read by systemd (LoadCredential) as root
        restartUnits = [ "stalwart.service" ];
      }) cfg.secrets) // lib.optionalAttrs (ts.enable && ts.authKey) {
        # Tailnet webadmin sidecar (see adminTailnet): TS_AUTHKEY=... for podman.
        ${sopsName "tailscale-authkey"} = {
          sopsFile = ./secrets.yaml;
          key = lib.mkDefault "tailscale-authkey";
          format = "yaml";
          mode = "0400";
          restartUnits = [ "podman-mail-admin-ts.service" ];
        };
      };

      systemd.services.stalwart = lib.mkIf v015 {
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
      systemd.services.stalwart-export = lib.mkIf v015 {
        description = "Stalwart: export all data to /var/lib/stalwart-export";
        path = [ pkgs.coreutils pkgs.util-linux config.systemd.package ];
        serviceConfig = {
          Type = "oneshot";
          MemoryMax = "512M";
        };
        script = ''
          set -eu
          dir=/var/lib/stalwart-export
          trap 'systemctl start stalwart.service' EXIT
          systemctl stop stalwart.service
          install -d -m 0750 -g ${config.services.stalwart.group} "$dir"
          rm -rf "$dir/new"
          install -d -o ${config.services.stalwart.user} -g ${config.services.stalwart.group} -m 0700 "$dir/new"
          runuser -u ${config.services.stalwart.user} -- \
            ${lib.last config.systemd.services.stalwart.serviceConfig.ExecStart} --export "$dir/new"
          [ -n "$(ls -A "$dir/new")" ] || { echo "stalwart export is empty" >&2; exit 1; }
          # Replace the previous dump only with a complete one.
          rm -rf "$dir/data"
          mv "$dir/new" "$dir/data"
        '';
      };

      # Tailnet webadmin sidecar (see adminTailnet).
      virtualisation.oci-containers.containers.mail-admin-ts = lib.mkIf ts.enable {
        image = "docker.io/tailscale/tailscale:v1.106.4@sha256:f35eb2bb8142b452a8f3bd04b163406200c3a28cb11437b539efdec9bad23a9c";
        environment = {
          TS_HOSTNAME = ts.hostname;
          TS_USERSPACE = "true";
          TS_STATE_DIR = "/var/lib/tailscale";
          TS_AUTH_ONCE = "true";
          TS_ACCEPT_DNS = "false";
          TS_SERVE_CONFIG = "/config/serve.json";
          TS_EXTRA_ARGS = "--advertise-tags=${lib.concatStringsSep "," ts.tags}";
          # Host network: a random WireGuard port (the host's own tailscaled has
          # 41641) and containerboot's local endpoint, if ever enabled, on loopback.
          TS_TAILSCALED_EXTRA_ARGS = "--port=0";
          TS_LOCAL_ADDR_PORT = "127.0.0.1:9002";
        };
        # Written by preStart below from the tailscale-authkey secret.
        environmentFiles = lib.optional ts.authKey "/run/mail-admin-ts/env";
        volumes = [
          "/var/lib/mail-admin-ts:/var/lib/tailscale"
          "${adminServe}:/config:ro"
        ];
        extraOptions = [
          # Stalwart runs natively, so the upstream is the host's loopback. Userspace
          # tailscaled adds no interface, route or firewall rule, and serve.json
          # proxies to the admin port only. (pasta, which could forward that one
          # port into a separate namespace, is refused by rootful podman.)
          "--network=host"
          "--read-only"
          "--tmpfs=/tmp:size=16m"
          "--cap-drop=ALL"
          "--security-opt=no-new-privileges"
          "--pids-limit=128"
          "--memory=192m"
          "--cpus=0.5"
          "--log-driver=journald"
        ];
      };

      systemd.services.podman-mail-admin-ts = lib.mkIf ts.enable {
        after = [ "stalwart.service" ];
        # The secret may hold `TS_AUTHKEY=tskey-auth-...` or the bare key; podman's
        # env file needs the first form (a bare key would be read as a variable name
        # and tailscaled would fall back to an interactive login).
        preStart = lib.mkIf ts.authKey (lib.mkBefore ''
          install -d -m 0700 /run/mail-admin-ts
          umask 077
          secret=${sopsPath "tailscale-authkey"}
          if grep -q '^TS_AUTHKEY=' "$secret"; then
            cp "$secret" /run/mail-admin-ts/env
          else
            printf 'TS_AUTHKEY=%s\n' "$(tr -d '\r\n' < "$secret")" > /run/mail-admin-ts/env
          fi
        '');
      };

      systemd.tmpfiles.rules = lib.mkIf ts.enable [
        "d /var/lib/mail-admin-ts 0700 root root -"
      ];

      # Public: the two SMTP ports, and IMAP with imap.enable (owner's OK, 2026-12-11).
      networking.firewall.allowedTCPPorts = [ 25 465 ] ++ lib.optional cfg.imap.enable 993;
      networking.firewall.extraCommands = lib.mkIf lim.enable
        (limitRules "iptables" 32 "mail4" + limitRules "ip6tables" 64 "mail6");

      # https://mail.oriom.dev: JMAP, and with webmail.enable the webmail's files and
      # the two sign-in endpoints. Management, webadmin and everything else stays on
      # 127.0.0.1:8180.
      services.caddy.virtualHosts.${hostname} = {
        useACMEHost = lib.mkIf (!cfg.caddyLocalCerts) hostname;
        extraConfig = ''
          @jmap path /.well-known/jmap /jmap /jmap/*
        '' + lib.optionalString cfg.webmail.enable ''
          ${webmailHeaders}
          # An attachment opened in a tab must not run script on this origin.
          @download path /jmap/download/*
          handle @download {
            header Content-Security-Policy "sandbox; default-src 'none'"
            reverse_proxy 127.0.0.1:${toString cfg.httpPort}
          }
        '' + lib.optionalString (cfg.webmail.enable && cfg.session.enable) ''
          # Sign-in with Kanidm: the gateway (session.nix). Stalwart's own sign-in
          # pages and token endpoints are not published.
          handle /session/* {
            reverse_proxy 127.0.0.1:${toString cfg.session.port}
          }
        '' + lib.optionalString (cfg.webmail.enable && !cfg.session.enable) ''
          # Sign-in (lib/auth/stalwart-oauth.ts in the webmail). POST only; the rest
          # of /api (management) and /auth stays closed.
          @signin {
            method POST
            path ${if v015 then "/api/oauth /auth/token" else "/api/auth /auth/token /auth/revoke"}
          }
          handle @signin {
            reverse_proxy 127.0.0.1:${toString cfg.httpPort}
          }
        '' + lib.optionalString (cfg.webmail.enable && !v015 && !cfg.session.enable) ''
          # 1.x: Stalwart's sign-in page (password, TOTP, passkey, consent), its two
          # assets, and the client description it shows. GET only.
          @signinPage {
            method GET
            path /login /api/auth/client
          }
          @signinAssets {
            method GET
            path_regexp ^/ui-[0-9a-f]{12}\.(css|js)$
          }
          handle @signinPage {
            reverse_proxy 127.0.0.1:${toString cfg.httpPort}
          }
          handle @signinAssets {
            reverse_proxy 127.0.0.1:${toString cfg.httpPort}
          }
        '' + ''
          handle @jmap {
            reverse_proxy 127.0.0.1:${toString cfg.httpPort}
          }
        '' + (if cfg.webmail.enable then ''
          # A named matcher, so that it keeps its place after @signin (Caddy sorts
          # bare path matchers before named ones).
          @closed path /api /api/* /auth /auth/*
          handle @closed {
            respond 404
          }
          handle {
            root * ${webmailSite}
            # Every page also carries a meta CSP that allows only its own inline
            # scripts by hash; both apply, so 'unsafe-inline' here does not let other
            # inline scripts run (webmail README, "Response headers").
            header Content-Security-Policy "${webmailCsp}"
            @immutable path /_next/static/*
            header @immutable Cache-Control "public, max-age=31536000, immutable"
            @mutable not path /_next/static/*
            header @mutable Cache-Control "no-cache"
            file_server
          }
          # Error responses do not get the site's header directives; repeat them.
          handle_errors 404 {
            root * ${webmailSite}
            ${webmailHeaders}
            header Content-Security-Policy "${webmailCsp}"
            header Cache-Control "no-cache"
            rewrite * /404.html
            file_server
          }
        '' else ''
          handle {
            respond 404
          }
        '');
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
