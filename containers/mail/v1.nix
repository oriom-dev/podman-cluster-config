# Stalwart 1.x for services.oriom-mail (`version = "1"`). See default.nix for the
# options and README.md ("Stalwart 1.x").
#
# 1.x keeps almost all of its settings in its database as objects (the same objects as
# its JMAP management API); the file on disk only names the store. This module:
#
# - runs Stalwart itself (stalwart.service, data in /var/lib/stalwart-v1; the 0.15 data
#   in /var/lib/stalwart is left alone), not nixpkgs' services.stalwart (0.15 here);
# - describes the settings as an NDJSON plan for `stalwart-cli apply` (upsert,
#   reconcile and update operations, so applying it again changes nothing);
# - every start (ExecStartPre): Stalwart runs first in recovery mode on
#   127.0.0.1:<provisionPort> only (no mail ports), with an administrator whose password
#   is made for that run and never stored; the plan is applied, that Stalwart stops, and
#   only then is Stalwart started normally, already with this module's listeners
#   (Stalwart's defaults would listen on [::]:8080, headscale on kagoya-vps, and 443).
#   A change of the plan restarts stalwart.service;
# - maintenance (oriom-mail-migrate): with the credential oriom-mail-maintenance in
#   /run/credstore, the main process also runs in recovery mode on
#   127.0.0.1:<provisionPort>, with that one-time password.
#
# Secrets stay out of the store and the plan: certificate, key and DKIM keys are File
# secrets that Stalwart reads from its credentials directory; the Gmail copy address is
# put into the Sieve script by the provisioning script, from its own credential.
# Administration: the recovery administrator `admin`. admin-password-hash holds only a
# hash of its password (argon2id or sha512-crypt; Stalwart verifies against it), so no
# password of it is on the host; nothing here signs in with it.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.oriom-mail;
  v1 = cfg.v1;
  domain = "oriom.dev";
  hostname = "mail.${domain}";
  has = name: builtins.elem name cfg.secrets;
  ts = cfg.adminTailnet;
  adminHost = "${lib.removePrefix "svc:" ts.service}.${ts.tailnetDomain}";
  # The web interface (/admin, /account) on the tailnet signs in with this registered
  # client. Without it the interface uses a client metadata document URL on its own
  # host as client_id; Stalwart recognizes those only on its trusted hosts (the public
  # URL, mail.oriom.dev), so the tailnet host fell through to metadata documents,
  # which stay disabled ("Client metadata documents are disabled"). Stalwart puts this
  # id into the interface's index.html (Application.oauthClientId).
  webuiClientId = "oriom-mail-webui";
  webuiPrefixes = [ "admin" "account" ];

  pkg = v1.package;
  cli = v1.cliPackage;
  dataDir = "/var/lib/stalwart-v1";
  credDir = "/run/credentials/stalwart.service";
  marker = "${dataDir}/.provisioned";
  # Loopback port of the recovery-mode runs (provisioning, maintenance); not httpPort,
  # so Caddy never reaches them.
  provisionPort = 18181;

  certFiles =
    if cfg.certificate != null then cfg.certificate
    else {
      cert = "${config.security.acme.certs.${hostname}.directory}/fullchain.pem";
      key = "${config.security.acme.certs.${hostname}.directory}/key.pem";
    };

  configFile = pkgs.writeText "stalwart-config.json" (builtins.toJSON {
    "@type" = "RocksDb";
    path = "${dataDir}/db";
  });

  # "30d", "12h", "90s" -> milliseconds.
  ms = s:
    let
      m = builtins.match "([0-9]+)([smhd])" s;
      n = lib.toInt (builtins.elemAt m 0);
      unit = { s = 1000; m = 60000; h = 3600000; d = 86400000; }.${builtins.elemAt m 1};
    in
    if m == null then throw "services.oriom-mail: bad duration ${s}" else n * unit;

  set = xs: lib.genAttrs xs (_: true);
  # Lists are objects keyed by position in the JMAP objects.
  list = xs: lib.listToAttrs (lib.imap0 (i: x: lib.nameValuePair (toString i) x) xs);
  expr = e: { "else" = e; match = { }; };
  # if/then pairs, then the default.
  exprIf = pairs: e: {
    "else" = e;
    match = lib.listToAttrs (lib.imap0
      (i: p: lib.nameValuePair (toString i) { "if" = builtins.elemAt p 0; "then" = builtins.elemAt p 1; })
      pairs);
  };
  fileSecret = name: { "@type" = "File"; filePath = "${credDir}/${name}"; };

  update = object: value: { "@type" = "update"; inherit object value; };
  upsert = object: matchOn: value: { "@type" = "upsert"; inherit object matchOn value; scope = null; };
  reconcile = object: matchOn: value: { "@type" = "reconcile"; inherit object matchOn value; scope = null; };

  srcIPs = lib.optional (cfg.sourceAddresses.ipv4 != null) cfg.sourceAddresses.ipv4
    ++ lib.optional (cfg.outboundIPv6 && cfg.sourceAddresses.ipv6 != null) cfg.sourceAddresses.ipv6;

  dkimHeaders = set [ "From" "To" "Cc" "Date" "Subject" "Message-ID" "Reply-To"
    "In-Reply-To" "References" "MIME-Version" "Content-Type" ];
  dkim = variant: secret: selector: {
    "@type" = variant;
    domainId = "#domain";
    inherit selector;
    # The old credential name (mail-dkim-*), loaded next to the new one below: the
    # path is stored in Stalwart's database, and a generation from before the rename
    # (a rollback) has only the old name. Switch to `secret` once rollbacks to
    # before 2026-12-13 no longer matter, and drop the old names then.
    privateKey = fileSecret "mail-${secret}";
    headers = dkimHeaders;
    canonicalization = "relaxed/relaxed";
    report = false;
    stage = "active";
  };

  # The global user script; @COPY_TO@ is replaced at provisioning time (copy-to).
  categoriesScript =
    builtins.replaceStrings [ "# @gmail-copy@\n" ]
      [ (if cfg.gmailCopy.enable then builtins.readFile ./sieve/gmail-copy.sieve else "") ]
      (builtins.readFile ./sieve/v1/oriom-categories.sieve);

  listener = name: protocol: bind: extra: {
    inherit name protocol;
    bind = set bind;
    implicitTls = false;
  } // extra;

  oidc = v1.oidc;
  directoryOps = [
    (reconcile "Directory" [ "description" ] (lib.optionalAttrs oidc.enable {
      kanidm = {
        "@type" = "Oidc";
        description = "Kanidm (${oidc.issuerUrl})";
        issuerUrl = oidc.issuerUrl;
        claimUsername = oidc.claimUsername;
        usernameDomain = domain;
        acceptedAudiences = set oidc.audiences;
        unscopedTokens = oidc.unscopedTokens;
        opaqueTokenValidation = "none";
        allowInvalidCerts = false;
      };
    }))
  ];
  authOp = update "Authentication" {
    directoryId = if oidc.enable then "#kanidm" else null;
    maxAppPasswords = v1.maxAppPasswords;
  };

  plan = [
    (upsert "Domain" [ "name" ] {
      domain = {
        name = domain;
        certificateManagement."@type" = "Manual";
        dnsManagement."@type" = "Manual";
        dkimManagement."@type" = "Manual";
        subAddressing."@type" = "Enabled";
        catchAllAddress = v1.catchAllAddress;
      };
    })
    (reconcile "Certificate" [ "certificate" ] {
      cert = {
        certificate = fileSecret "tls-cert";
        privateKey = fileSecret "tls-key";
      };
    })
    (update "SystemSettings" {
      defaultHostname = hostname;
      defaultDomainId = "#domain";
      defaultCertificateId = "#cert";
    })
  ]
  # A directory is referenced by Authentication: create it first, or unset it first.
  ++ (if oidc.enable then directoryOps ++ [ authOp ] else [ authOp ] ++ directoryOps)
  ++ [
    (reconcile "NetworkListener" [ "name" ] ({
      # Upper bounds per listener (Stalwart's default is 8192), as with 0.15.
      smtp = listener "smtp" "smtp" [ "[::]:25" ] { maxConnections = 512; };
      submissions = listener "submissions" "smtp" [ "[::]:465" ] {
        implicitTls = true;
        maxConnections = 128;
      };
      http = listener "http" "http" [ "127.0.0.1:${toString cfg.httpPort}" ] { };
    } // lib.optionalAttrs cfg.imap.enable {
      imaps = listener "imaps" "imap" [ "[::]:993" ] {
        implicitTls = true;
        # TLS 1.3 only on 993.
        tlsDisableProtocols = set [ "tls12" ];
        maxConnections = 256;
      };
    } // lib.optionalAttrs ts.enable {
      admin = listener "admin" "http" [ "127.0.0.1:${toString ts.port}" ] { };
    }))

    # Logs to the journal; failed logins at info (address and login name), and each
    # outgoing connection (domain, MX, local and remote address: shows which route
    # and address family a delivery used; a few lines per message sent).
    (reconcile "Tracer" [ "@type" ] {
      journal = { "@type" = "Journal"; enable = true; level = "info"; };
    })
    (upsert "EventTracingLevel" [ "event" ] {
      auth-failed = { event = "auth.failed"; level = "info"; };
      delivery-connect = { event = "delivery.connect"; level = "info"; };
    })
    # No ban for failed logins (owner's decision, 2026-12-11; see default.nix).
    (update "Security" { authBanRate = null; })

    # Behind Caddy (the HTTP listeners are on loopback only).
    (update "Http" { clientIpSource = "xForwardedFor"; forwardedHops = 1; })
    (update "OidcProvider" { refreshTokenExpiry = ms v1.refreshTokenExpiry; })

    # Reports: incoming ones to postmaster@ are parsed; none are sent.
    (update "ReportSettings" {
      inboundReportAddresses = set [ "postmaster@${domain}" ];
      inboundReportForwarding = cfg.reportAnalysis.keepMessages;
      outboundReportDomain = domain;
    })
    (update "DkimReportSettings" { sendFrequency = expr "false"; })
    (update "SpfReportSettings" { sendFrequency = expr "false"; })
    (update "DmarcReportSettings" {
      aggregateSendFrequency = expr "false";
      failureSendFrequency = expr "false";
    })
    (update "TlsReportSettings" { sendFrequency = expr "false"; })

    # SMTP: the ingest script for mail from outside, the From check for submissions,
    # 25 MiB per message.
    (update "MtaStageData" {
      script = exprIf [ [ "is_empty(authenticated_as)" "'oriom-ingest'" ] ] "'oriom-submit'";
      maxMessageSize = expr "26214400";
    })
    (reconcile "SieveSystemScript" [ "name" ] {
      oriom-ingest = {
        name = "oriom-ingest";
        isActive = true;
        contents = builtins.readFile ./sieve/v1/oriom-ingest.sieve;
      };
      oriom-submit = {
        name = "oriom-submit";
        isActive = true;
        contents = builtins.readFile ./sieve/oriom-submit.sieve;
      };
    })
    (reconcile "SieveUserScript" [ "name" ] {
      oriom-categories = {
        name = "oriom-categories";
        isActive = true;
        contents = categoriesScript;
      };
    })

    # Spam filter: tags only; rules from the package (no download at start).
    (update "SpamSettings" {
      spamFilterRulesUrl = "file://${pkg.spam-filter}/spam-filter-rules.json.gz";
      greylistFor = if cfg.greylist == null then null else ms cfg.greylist;
    })
    (update "DataRetention" { expungeTrashAfter = ms cfg.junkRetention; })

    # Outgoing mail: IPv4 (or IPv6 first with outboundIPv6), fixed source addresses,
    # low steady volume.
    (upsert "MtaRoute" [ "name" ] {
      mx = {
        "@type" = "Mx";
        name = "mx";
        description = "MX delivery route";
        ipLookupStrategy = if cfg.outboundIPv6 then "v6ThenV4" else "v4Only";
        maxMxHosts = 5;
        maxMultihomed = 2;
      };
      # Google's MX (Gmail, Google Workspace) over IPv4 only: Gmail judges IPv6
      # senders more strictly, and the IPv6 address had a poor reputation there
      # (owner's decision, 2026-12-13). Defined always; used only by the rule below.
      mx-ipv4 = {
        "@type" = "Mx";
        name = "mx-ipv4";
        description = "MX delivery route, IPv4 only (Google)";
        ipLookupStrategy = "v4Only";
        maxMxHosts = 5;
        maxMultihomed = 2;
      };
    })
    # Which route a recipient takes. Written in full every time (also Stalwart's own
    # default when googleIPv4Only is off), so switching the option back undoes it.
    # The route is chosen per recipient domain, before the MX lookup, so the rule
    # looks the MX up itself (dns_query, through Stalwart's DNS cache). Its result is
    # a list of host names; substring() turns it into one string, one host per line.
    # Any MX under google.com or googlemail.com picks mx-ipv4. If the lookup fails
    # (no MX record), Stalwart uses its built-in MX route (IPv4 first).
    (update "MtaOutboundStrategy" {
      route = exprIf ([
        [ "is_local_domain(rcpt_domain)" "'local'" ]
      ] ++ lib.optionals (cfg.outboundIPv6 && cfg.googleIPv4Only) [
        [ "contains_ignore_case(substring(dns_query(rcpt_domain, 'mx'), 0, 4096), '.google.com')" "'mx-ipv4'" ]
        [ "contains_ignore_case(substring(dns_query(rcpt_domain, 'mx'), 0, 4096), '.googlemail.com')" "'mx-ipv4'" ]
      ]) "'mx'";
    })
    (upsert "MtaConnectionStrategy" [ "name" ] {
      default = {
        name = "default";
        ehloHostname = hostname;
        localIps = list (map (ip: { localIp = ip; ehloHostname = hostname; }) srcIPs);
      };
    })
    (reconcile "MtaOutboundThrottle" [ "description" ] {
      per-rcpt-domain = {
        description = "Outbound per recipient domain";
        enable = true;
        key = set [ "rcptDomain" ];
        match = expr "!is_local_domain(rcpt_domain)";
        rate = { count = 20; period = 3600000; };
      };
      per-sender-domain = {
        description = "Outbound per sender domain";
        enable = true;
        key = set [ "senderDomain" ];
        match = expr "!is_local_domain(rcpt_domain)";
        rate = { count = 200; period = 86400000; };
      };
    })

    # DKIM keys of oriom.dev. Stalwart signs authenticated mail from a local domain
    # with that domain's keys (MtaStageData.dkimSignDomain, its default).
    (reconcile "DkimSignature" [ "selector" ] (
      lib.optionalAttrs (has "dkim-rsa") {
        dkim-rsa = dkim "Dkim1RsaSha256" "dkim-rsa" cfg.dkimSelectors.rsa;
      } // lib.optionalAttrs (has "dkim-ed25519") {
        dkim-ed25519 = dkim "Dkim1Ed25519Sha256" "dkim-ed25519" cfg.dkimSelectors.ed25519;
      }))

  ] ++ lib.optionals ts.enable [
    # The web interface's client on the tailnet host: redirects back to that host
    # only. Stalwart treats it as first-party (the client id is the Application's).
    # Client metadata documents stay disabled: no client_id URL from elsewhere.
    (upsert "OAuthClient" [ "clientId" ] {
      webui-client = {
        clientId = webuiClientId;
        description = "Stalwart Web Interface (tailnet)";
        redirectUris = set (map (p: "https://${adminHost}/${p}/oauth/callback") webuiPrefixes);
        postLogoutRedirectUris = set (map (p: "https://${adminHost}/${p}/login") webuiPrefixes);
        grantTypes = set [ "authorizationCode" "refreshToken" ];
      };
    })
  ] ++ [
    # The web interface from the package (Stalwart would download the latest one,
    # which needs a newer Stalwart than nixpkgs').
    (upsert "Application" [ "description" ] {
      webui = {
        description = "Stalwart Web Interface";
        enable = true;
        resourceUrl = "file://${pkg.webui}/webui.zip";
        urlPrefix = set (map (p: "/${p}") webuiPrefixes);
        oauthClientId = if ts.enable then webuiClientId else null;
      };
    })

  ] ++ lib.optionals (cfg.webmail.enable && !cfg.session.enable) [
    # (Not with session.enable: the webmail then signs in with Kanidm, session.nix.)
    # The webmail signs in with Stalwart's own authorization endpoint (/login, code +
    # PKCE) and comes back to https://mail.oriom.dev/ (the webmail's root page passes
    # ?code= on to the app). Public client: no secret. Mail, contacts and calendars;
    # no management.
    (upsert "OAuthClient" [ "clientId" ] {
      webmail = {
        clientId = cfg.webmail.settings.oauthClientId;
        description = "oriom webmail";
        redirectUris = set [ "https://${hostname}/" ];
        scopes = set [ "mail" "contacts" "calendars" ];
        grantTypes = set [ "authorizationCode" "refreshToken" ];
      };
    })
  ] ++ [
    # Caches sized for a few accounts under the memory limit.
    (update "Cache" {
      messages = 64 * 1048576;
      messagesLarge = 64 * 1048576;
      groupwareLarge = 32 * 1048576;
      events = 16 * 1048576;
      files = 8 * 1048576;
      contacts = 8 * 1048576;
      exchange = 8 * 1048576;
    })
  ];

  planFile = pkgs.writeText "stalwart-plan.ndjson"
    (lib.concatMapStringsSep "\n" builtins.toJSON (plan ++ v1.extraPlan) + "\n");

  # Applies the plan to the recovery-mode Stalwart on 127.0.0.1:<provisionPort>, with
  # the Gmail copy address filled in (credential copy-to). The one-time password of
  # its administrator comes in STALWART_PASSWORD.
  applyPlan = pkgs.writeShellScript "stalwart-apply-plan" ''
    set -eu
    creds=''${CREDENTIALS_DIRECTORY:?}
    : "''${STALWART_PASSWORD:?}"
    plan=$(${pkgs.coreutils}/bin/mktemp)
    trap '${pkgs.coreutils}/bin/rm -f "$plan"' EXIT
    copyto=
    if [ -e "$creds/copy-to" ]; then copyto=$(${pkgs.coreutils}/bin/tr -d '\r\n' < "$creds/copy-to"); fi
    ${pkgs.jq}/bin/jq -c --arg copyto "$copyto" \
      'walk(if type == "string" then gsub("@COPY_TO@"; $copyto) else . end)' \
      ${planFile} > "$plan"
    export STALWART_URL=http://127.0.0.1:${toString provisionPort}
    export STALWART_USER=admin
    export STALWART_PASSWORD
    # stalwart-cli keeps the server's schema in its cache directory.
    export HOME=${dataDir} XDG_CACHE_HOME=${dataDir}/.cache XDG_CONFIG_HOME=${dataDir}/.config
    ${cli}/bin/stalwart-cli --no-color apply --quiet --file "$plan"
    ${cli}/bin/stalwart-cli --no-color create Action/ReloadSettings --json '{}' >/dev/null
  '';

  # Recovery mode: only an HTTP listener on 127.0.0.1:<provisionPort>, no SMTP.
  recoveryMode = ''
    export STALWART_RECOVERY_MODE=true STALWART_RECOVERY_MODE_BIND=127.0.0.1 \
      STALWART_RECOVERY_MODE_PORT=${toString provisionPort}
  '';

  # Every start (ExecStartPre): recovery mode with a one-time administrator, the plan,
  # stop. The password lives only in this script's and that Stalwart's environment.
  provision = pkgs.writeShellScript "stalwart-provision" ''
    set -eu
    PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.curl ]}
    if [ -e ${marker} ]; then
      echo "applying the configuration in recovery mode"
    else
      echo "first start: applying the configuration in recovery mode"
    fi
    STALWART_PASSWORD=$(head -c 32 /dev/urandom | base64 | tr -d '/+=')
    export STALWART_PASSWORD
    STALWART_RECOVERY_ADMIN="admin:$STALWART_PASSWORD"
    export STALWART_RECOVERY_ADMIN
    ${recoveryMode}
    ${pkg}/bin/stalwart --config=${configFile} &
    pid=$!
    # Seconds on the VPS; minutes in a VM on a loaded host.
    live=
    for _ in $(seq 600); do
      if curl -sf -m 2 -o /dev/null http://127.0.0.1:${toString provisionPort}/healthz/live; then live=1; break; fi
      kill -0 "$pid" 2>/dev/null || { echo "stalwart (recovery mode) exited" >&2; exit 1; }
      sleep 1
    done
    status=0
    if [ -n "$live" ]; then
      ${applyPlan} || status=$?
    else
      echo "stalwart (recovery mode) did not answer on 127.0.0.1:${toString provisionPort}" >&2
      status=1
    fi
    kill -INT "$pid"
    wait "$pid" || true
    [ "$status" = 0 ] || exit "$status"
    touch ${marker}
    echo "configuration applied"
  '';

  # The main process. The recovery administrator from admin-password-hash, which must be
  # a hash (Stalwart compares a value that is not one as plain text). In maintenance
  # (credential oriom-mail-maintenance, oriom-mail-migrate): recovery mode with that
  # one-time password instead.
  run = pkgs.writeShellScript "stalwart-run" ''
    set -eu
    PATH=${lib.makeBinPath [ pkgs.coreutils ]}
    maint=$CREDENTIALS_DIRECTORY/oriom-mail-maintenance
    if [ -e "$maint" ]; then
      echo "maintenance: recovery mode on 127.0.0.1:${toString provisionPort} only"
      STALWART_RECOVERY_ADMIN="admin:$(tr -d '\r\n' < "$maint")"
      export STALWART_RECOVERY_ADMIN
      ${recoveryMode}
    else
      hash=$(tr -d '\r\n' < "$CREDENTIALS_DIRECTORY/admin-password-hash")
      case "$hash" in
        '$argon2'*|'$6$'*|'$5$'*|'$2b$'*|'$2y$'*|'$pbkdf2'*|'$scrypt'*) ;;
        *)
          echo "admin-password-hash is not a password hash (argon2id or sha512-crypt; README, Stalwart 1.x)" >&2
          exit 1
          ;;
      esac
      STALWART_RECOVERY_ADMIN="admin:$hash"
      export STALWART_RECOVERY_ADMIN
    fi
    exec ${pkg}/bin/stalwart --config=${configFile}
  '';

  credentials = {
    tls-cert = certFiles.cert;
    tls-key = certFiles.key;
  } // lib.genAttrs cfg.secrets (name: config.sops.secrets."mail/${name}".path)
  # The DKIM keys also under their old credential names (mail-dkim-*): Stalwart's
  # database stores the key file path, and it cannot read its domains (so cannot
  # update them) while that file is missing. The stored path stays on the old name
  # (dkim above), so this generation and one from before the rename (2026-12-13)
  # both start on the same database.
  // lib.mapAttrs' (name: lib.nameValuePair "mail-${name}")
    (lib.genAttrs (builtins.filter has [ "dkim-rsa" "dkim-ed25519" ])
      (name: config.sops.secrets."mail/${name}".path));
  loadCredential = lib.mapAttrsToList (k: v: "${k}:${v}") credentials;
in
{
  config = lib.mkIf (cfg.enable && cfg.version == "1") {
    assertions = [
      {
        assertion = has "admin-password-hash";
        message = "services.oriom-mail.version = \"1\" needs \"admin-password-hash\" in services.oriom-mail.secrets (a hash of the recovery administrator's password: argon2id or sha512-crypt).";
      }
      {
        assertion = cfg.directInbound;
        message = "services.oriom-mail.version = \"1\" supports directInbound = true only.";
      }
    ];

    users.users.stalwart = {
      isSystemUser = true;
      group = "stalwart";
      home = dataDir;
    };
    users.groups.stalwart = { };

    environment.systemPackages = [ cli ];

    systemd.services.stalwart = {
      description = "Stalwart mail server (1.x)";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      # Restarted by sops-nix and ACME (credentials are copied at start), and by a
      # change of the plan (applied by ExecStartPre).
      restartTriggers = [ configFile planFile ];
      environment.STALWART_PUBLIC_URL = "https://${hostname}/";
      serviceConfig = {
        Type = "notify";
        User = "stalwart";
        Group = "stalwart";
        StateDirectory = "stalwart-v1";
        StateDirectoryMode = "0700";
        WorkingDirectory = dataDir;
        LoadCredential = loadCredential;
        # Only while oriom-mail-migrate has put it in /run/credstore (root only).
        ImportCredential = [ "oriom-mail-maintenance" ];
        ExecStartPre = provision;
        ExecStart = run;
        # Two starts (provisioning, then the server); generous for slow VMs.
        TimeoutStartSec = 1200;
        KillSignal = "SIGINT";
        Restart = "on-failure";
        RestartSec = 5;
        LimitNOFILE = 65536;
        MemoryHigh = "384M";
        MemoryMax = "512M";

        AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
        CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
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
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
        SystemCallFilter = [ "@system-service" "~@privileged" ];
        UMask = "0077";
      };
    };

    # Consistent dump for restic (containers/backup): `stalwart --export` with the
    # server stopped, as with 0.15.
    systemd.services.stalwart-export = {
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
        install -d -m 0750 -g stalwart "$dir"
        rm -rf "$dir/new"
        install -d -o stalwart -g stalwart -m 0700 "$dir/new"
        runuser -u stalwart -- ${pkg}/bin/stalwart --config=${configFile} --export "$dir/new"
        [ -n "$(ls -A "$dir/new")" ] || { echo "stalwart export is empty" >&2; exit 1; }
        rm -rf "$dir/data"
        mv "$dir/new" "$dir/data"
      '';
    };

    # The plan as built, for review: nix build .#nixosConfigurations.<host>.config.services.oriom-mail.v1.plan
    services.oriom-mail.v1.plan = planFile;
  };
}
