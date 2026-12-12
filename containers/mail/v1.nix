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
# - first start: Stalwart's defaults would listen on [::]:8080 and 443 (8080 is
#   headscale on kagoya-vps), so the very first start runs Stalwart in recovery mode on
#   127.0.0.1:<httpPort>, applies the plan, stops it, and leaves a marker; only then is
#   it started normally, already with this module's listeners;
# - every later start, and every change of the plan: stalwart-provision.service
#   applies the plan again over 127.0.0.1:<httpPort>.
#
# Secrets stay out of the store and the plan: certificate, key and DKIM keys are File
# secrets that Stalwart reads from its credentials directory; the Gmail copy address is
# put into the Sieve script by the provisioning script, from its own credential.
# Administration: the recovery administrator `admin` (password: mail-recovery-admin, plain text),
# which is also what stalwart-provision signs in with.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.oriom-mail;
  v1 = cfg.v1;
  domain = "oriom.dev";
  hostname = "mail.${domain}";
  has = name: builtins.elem name cfg.secrets;
  ts = cfg.adminTailnet;

  pkg = v1.package;
  cli = v1.cliPackage;
  dataDir = "/var/lib/stalwart-v1";
  credDir = "/run/credentials/stalwart.service";
  marker = "${dataDir}/.provisioned";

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
    privateKey = fileSecret secret;
    headers = dkimHeaders;
    canonicalization = "relaxed/relaxed";
    report = false;
    stage = "active";
  };

  # The global user script; @COPY_TO@ is replaced at provisioning time (mail-copy-to).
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

    # Logs to the journal; failed logins at info (address and login name).
    (reconcile "Tracer" [ "@type" ] {
      journal = { "@type" = "Journal"; enable = true; level = "info"; };
    })
    (upsert "EventTracingLevel" [ "event" ] {
      auth-failed = { event = "auth.failed"; level = "info"; };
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
      lib.optionalAttrs (has "mail-dkim-rsa") {
        dkim-rsa = dkim "Dkim1RsaSha256" "mail-dkim-rsa" cfg.dkimSelectors.rsa;
      } // lib.optionalAttrs (has "mail-dkim-ed25519") {
        dkim-ed25519 = dkim "Dkim1Ed25519Sha256" "mail-dkim-ed25519" cfg.dkimSelectors.ed25519;
      }))

    # The web interface from the package (Stalwart would download the latest one,
    # which needs a newer Stalwart than nixpkgs').
    (upsert "Application" [ "description" ] {
      webui = {
        description = "Stalwart Web Interface";
        enable = true;
        resourceUrl = "file://${pkg.webui}/webui.zip";
        urlPrefix = set [ "/admin" "/account" ];
      };
    })

  ] ++ lib.optionals cfg.webmail.enable [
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

  # Applies the plan to the server on 127.0.0.1:<httpPort>, with the Gmail copy
  # address filled in. Needs the credentials mail-recovery-admin (and mail-copy-to).
  applyPlan = pkgs.writeShellScript "stalwart-apply-plan" ''
    set -eu
    creds=''${CREDENTIALS_DIRECTORY:?}
    plan=$(${pkgs.coreutils}/bin/mktemp)
    trap '${pkgs.coreutils}/bin/rm -f "$plan"' EXIT
    copyto=
    if [ -e "$creds/mail-copy-to" ]; then copyto=$(${pkgs.coreutils}/bin/tr -d '\r\n' < "$creds/mail-copy-to"); fi
    ${pkgs.jq}/bin/jq -c --arg copyto "$copyto" \
      'walk(if type == "string" then gsub("@COPY_TO@"; $copyto) else . end)' \
      ${planFile} > "$plan"
    export STALWART_URL=http://127.0.0.1:${toString cfg.httpPort}
    export STALWART_USER=admin
    STALWART_PASSWORD=$(${pkgs.coreutils}/bin/tr -d '\r\n' < "$creds/mail-recovery-admin")
    export STALWART_PASSWORD
    ${cli}/bin/stalwart-cli --no-color apply --quiet --file "$plan"
    ${cli}/bin/stalwart-cli --no-color create Action/ReloadSettings --json '{}' >/dev/null
  '';

  waitLive = ''
    for _ in $(${pkgs.coreutils}/bin/seq 180); do
      if ${pkgs.curl}/bin/curl -sf -m 2 -o /dev/null http://127.0.0.1:${toString cfg.httpPort}/healthz/live; then
        break
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
  '';

  # The recovery administrator and the public URL, for every start of the binary.
  withEnv = cmd: pkgs.writeShellScript "stalwart-run" ''
    set -eu
    STALWART_RECOVERY_ADMIN="admin:$(${pkgs.coreutils}/bin/tr -d '\r\n' < "$CREDENTIALS_DIRECTORY/mail-recovery-admin")"
    export STALWART_RECOVERY_ADMIN
    ${cmd}
  '';

  # First start only: recovery mode on the loopback HTTP port, the plan, stop.
  bootstrap = withEnv ''
    [ -e ${marker} ] && exit 0
    echo "first start: applying the configuration in recovery mode"
    STALWART_RECOVERY_MODE=true STALWART_RECOVERY_MODE_BIND=127.0.0.1 \
      STALWART_RECOVERY_MODE_PORT=${toString cfg.httpPort} \
      ${pkg}/bin/stalwart --config=${configFile} &
    pid=$!
    ${waitLive}
    status=0
    ${applyPlan} || status=$?
    kill -INT "$pid"
    wait "$pid" || true
    [ "$status" = 0 ] || exit "$status"
    ${pkgs.coreutils}/bin/touch ${marker}
  '';

  credentials = {
    tls-cert = certFiles.cert;
    tls-key = certFiles.key;
  } // lib.genAttrs cfg.secrets (name: config.sops.secrets.${name}.path);
  loadCredential = lib.mapAttrsToList (k: v: "${k}:${v}") credentials;
in
{
  config = lib.mkIf (cfg.enable && cfg.version == "1") {
    assertions = [
      {
        assertion = has "mail-recovery-admin";
        message = "services.oriom-mail.version = \"1\" needs \"mail-recovery-admin\" in services.oriom-mail.secrets (the recovery administrator's password, plain text).";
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
      # Restarted by sops-nix and ACME (credentials are copied at start).
      restartTriggers = [ configFile ];
      environment.STALWART_PUBLIC_URL = "https://${hostname}/";
      serviceConfig = {
        Type = "notify";
        User = "stalwart";
        Group = "stalwart";
        StateDirectory = "stalwart-v1";
        StateDirectoryMode = "0700";
        WorkingDirectory = dataDir;
        LoadCredential = loadCredential;
        ExecStartPre = bootstrap;
        ExecStart = withEnv "exec ${pkg}/bin/stalwart --config=${configFile}";
        TimeoutStartSec = 300;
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

    # Every later start and every change of the plan: apply it again (idempotent).
    systemd.services.stalwart-provision = {
      description = "Stalwart: apply the configuration plan";
      wantedBy = [ "multi-user.target" ];
      after = [ "stalwart.service" ];
      bindsTo = [ "stalwart.service" ];
      partOf = [ "stalwart.service" ];
      restartTriggers = [ planFile ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        LoadCredential = map (n: "${n}:${credentials.${n}}")
          ([ "mail-recovery-admin" ] ++ lib.optional (has "mail-copy-to") "mail-copy-to");
        DynamicUser = true;
        # stalwart-cli keeps the server's schema in its cache directory.
        CacheDirectory = "stalwart-provision";
        Environment = [
          "HOME=/var/cache/stalwart-provision"
          "XDG_CACHE_HOME=/var/cache/stalwart-provision"
          "XDG_CONFIG_HOME=/var/cache/stalwart-provision"
        ];
        ExecStart = pkgs.writeShellScript "stalwart-provision" ''
          set -eu
          ${waitLive}
          exec ${applyPlan}
        '';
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
