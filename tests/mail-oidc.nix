# mail-oidc: Stalwart 1.x (containers/mail, version = "1") with Kanidm
# (containers/kanidm) as its account directory, both behind Caddy on one VM.
#
#   nix build .#vmTests.mail-oidc -L
#
# Checks:
# - Kanidm: an OAuth2 public client for the mail, short usernames; whether a scope
#   with colons (urn:ietf:params:oauth:scope:mail) can be mapped (recorded);
# - a Kanidm access token (authorization code with PKCE) opens JMAP as
#   <name>@oriom.dev, directly and through Caddy; the account is created at the first
#   sign-in;
# - a token for another Kanidm client (another audience) is refused;
# - the Kanidm password does not work for Basic logins (JMAP, IMAP);
# - an app password made with the token works for IMAP and SMTP submission (the way
#   mail clients sign in);
# - the recovery administrator still signs in with Basic, also with the OIDC
#   directory; signing in as an account with the administrator's password
#   (`<account>%admin`) is recorded;
# - renaming a person (Kanidm first, then the Stalwart account, and back) keeps the
#   same Stalwart account (README "Primary address (owner)").
{ pkgs, lib, inputs, ... }:
let
  auth = "auth.oriom.dev";
  issuer = "https://${auth}/oauth2/openid/oriom-mail";

  fixture = pkgs.runCommand "mail-oidc-fixture"
    { nativeBuildInputs = [ pkgs.age pkgs.sops pkgs.openssl pkgs.libargon2 ]; } ''
    mkdir -p $out
    age-keygen -o $out/key.txt 2> /dev/null
    openssl genpkey -algorithm ed25519 -out ed.pem
    {
      echo "admin-password-hash: '$(printf %s test-recovery-password | argon2 "$(head -c 16 /dev/urandom | base64)" -id -t 3 -m 16 -p 1 -e)'"
      echo 'dkim-ed25519: |'; sed 's/^/  /' ed.pem
    } > plain.yaml
    sops --encrypt --age "$(age-keygen -y $out/key.txt)" \
      --input-type yaml --output-type yaml plain.yaml > $out/secrets.yaml
    # A test CA, and certificates signed by it for both names.
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout ca-key.pem -out $out/ca.pem -days 3650 -subj /CN=mail-oidc-test-ca \
      -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign
    for host in ${auth} mail.oriom.dev; do
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout $out/$host-key.pem -out $host.csr -subj /CN=$host
      printf "subjectAltName=DNS:$host\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n" > ext.cnf
      openssl x509 -req -in $host.csr -CA $out/ca.pem -CAkey ca-key.pem -CAcreateserial \
        -days 3650 -extfile ext.cnf -out leaf.pem
      cat leaf.pem $out/ca.pem > $out/$host-cert.pem
    done
  '';

  # JMAP and IMAP/SMTP probes (standard library only).
  helper = pkgs.writeScriptBin "oidctest" ''
    #!${pkgs.python3}/bin/python3
    import base64, imaplib, json, smtplib, ssl, sys, urllib.error, urllib.request

    def http(path, auth, body=None, base="http://127.0.0.1:8180"):
        data = None if body is None else json.dumps(body).encode()
        r = urllib.request.Request(base + path, data=data, method="POST" if data else "GET")
        r.add_header("Authorization", auth)
        if data:
            r.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(r, timeout=30) as resp:
                return resp.status, json.loads(resp.read() or b"null")
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode(errors="replace")[:300]

    def basic(user, password):
        return "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()

    def tls():
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx

    MAIL_PERMISSIONS = """
        authenticate authenticateWithAlias emailSend emailReceive jmapMailboxGet jmapMailboxChanges jmapMailboxQuery
        jmapMailboxQueryChanges jmapMailboxCreate jmapMailboxUpdate
        jmapMailboxDestroy jmapThreadGet jmapThreadChanges jmapEmailGet
        jmapEmailChanges jmapEmailQuery jmapEmailQueryChanges jmapEmailCreate
        jmapEmailUpdate jmapEmailDestroy jmapEmailCopy jmapEmailImport
        jmapEmailParse jmapSearchSnippetGet jmapIdentityGet jmapIdentityChanges
        jmapIdentityCreate jmapIdentityUpdate jmapIdentityDestroy
        jmapEmailSubmissionGet jmapEmailSubmissionChanges jmapEmailSubmissionQuery
        jmapEmailSubmissionQueryChanges jmapEmailSubmissionCreate
        jmapEmailSubmissionUpdate jmapEmailSubmissionDestroy jmapVacationResponseGet
        jmapVacationResponseCreate jmapVacationResponseUpdate
        jmapVacationResponseDestroy jmapSieveScriptGet jmapSieveScriptQuery
        jmapSieveScriptValidate jmapSieveScriptCreate jmapSieveScriptUpdate
        jmapSieveScriptDestroy imapAuthenticate imapAclGet imapAclSet imapMyRights
        imapListRights imapAppend imapCapability imapId imapCopy imapMove imapCreate
        imapDelete imapEnable imapExpunge imapFetch imapIdle imapList imapLsub
        imapNamespace imapRename imapSearch imapSort imapSelect imapExamine
        imapStatus imapStore imapSubscribe imapThread imapMetadataGet
        imapMetadataSet imapMetadataPrivate sieveAuthenticate sieveListScripts
        sieveSetActive sieveGetScript sievePutScript sieveDeleteScript
        sieveRenameScript sieveCheckScript sieveHaveSpace
       
        sysMailRuleGet sysMailRuleCreate
        sysMailRuleUpdate sysMailRuleDestroy sysMailRuleQuery sysBlockedSenderGet
        sysBlockedSenderCreate sysBlockedSenderDestroy sysBlockedSenderQuery
        sysSafeSenderGet sysSafeSenderCreate sysSafeSenderDestroy sysSafeSenderQuery
    """.split()

    cmd = sys.argv[1]
    if cmd == "session":
        # session bearer TOKEN | session basic USER PASSWORD
        auth = "Bearer " + sys.argv[3] if sys.argv[2] == "bearer" else basic(sys.argv[3], sys.argv[4])
        status, body = http("/jmap/session", auth)
        ok = isinstance(body, dict)
        print(json.dumps({"status": status, "username": body.get("username") if ok else None,
                          "account": body.get("primaryAccounts", {}).get("urn:ietf:params:jmap:mail") if ok else None}))
    elif cmd == "app-password":
        # app-password TOKEN: create an app password for the token's account.
        auth = "Bearer " + sys.argv[2]
        status, s = http("/jmap/session", auth)
        assert status == 200, (status, s)
        acc = s["primaryAccounts"].get("urn:stalwart:jmap") or s["primaryAccounts"]["urn:ietf:params:jmap:mail"]
        status, res = http("/jmap/", auth, {
            "using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
            "methodCalls": [["x:AppPassword/set", {"accountId": acc,
                             "create": {"a": {"description": "thunderbird",
                                              # Only the mail scope's permissions
                                              # (Stalwart's list, without POP3): a
                                              # credential cannot get more than the
                                              # token that creates it.
                                              "permissions": {"@type": "Replace", "permissions":
                                                              {p: True for p in MAIL_PERMISSIONS}}}}}, "0"]]})
        print(json.dumps({"status": status, "response": res}))
    elif cmd == "imap":
        # imap USER PASSWORD
        try:
            m = imaplib.IMAP4_SSL("127.0.0.1", 993, ssl_context=tls(), timeout=20)
            m.login(sys.argv[2], sys.argv[3])
            typ, data = m.select("INBOX", readonly=True)
            print(json.dumps({"login": True, "inbox": int(data[0])}))
            m.logout()
        except imaplib.IMAP4.error as e:
            print(json.dumps({"login": False, "error": str(e)[:200]}))
    elif cmd == "smtp":
        # smtp USER PASSWORD FROM: authenticated submission on 465 to the sender itself.
        user, password, sender = sys.argv[2:5]
        try:
            s = smtplib.SMTP_SSL("127.0.0.1", 465, context=tls(), timeout=30)
            s.login(user, password)
            s.sendmail(sender, [sender], (f"From: <{sender}>\r\nTo: <{sender}>\r\nSubject: oidc-submission\r\n"
                                         f"Message-ID: <oidc-submission@oriom.dev>\r\n\r\nHello\r\n").encode())
            s.quit()
            print(json.dumps({"sent": True}))
        except smtplib.SMTPException as e:
            print(json.dumps({"sent": False, "error": str(e)[:200]}))
  '';
in
pkgs.testers.runNixOSTest {
  name = "mail-oidc";

  nodes.machine = { lib, ... }: {
    imports = [
      ../hosts/common
      inputs.sops-nix.nixosModules.sops
      ../containers/mail
      ../containers/kanidm
    ];
    virtualisation.memorySize = 3072;
    virtualisation.diskSize = 4096;
    environment.systemPackages = [ helper pkgs.curl pkgs.jq pkgs.python3 ];
    networking.hosts."127.0.0.1" = [ auth "mail.oriom.dev" ];
    security.pki.certificateFiles = [ "${fixture}/ca.pem" ];

    services.oriom-kanidm = {
      enable = true;
      certificate = { cert = "${fixture}/${auth}-cert.pem"; key = "${fixture}/${auth}-key.pem"; };
      caddyLocalCerts = true;
    };

    services.oriom-mail = {
      enable = true;
      version = "1";
      secrets = [ "admin-password-hash" "dkim-ed25519" ];
      directInbound = true;
      imap.enable = true;
      certificate = { cert = "${fixture}/mail.oriom.dev-cert.pem"; key = "${fixture}/mail.oriom.dev-key.pem"; };
      caddyLocalCerts = true;
      v1.oidc = {
        enable = true;
        issuerUrl = issuer;
        audiences = [ "oriom-mail" ];
      };
      v1.extraPlan = [
        {
          "@type" = "update";
          object = "SenderAuth";
          value = lib.genAttrs [ "arcVerify" "dkimVerify" "dmarcVerify" "reverseIpVerify" "spfEhloVerify" "spfFromVerify" ]
            (_: { "else" = "disable"; match = { }; });
        }
        {
          "@type" = "update";
          object = "DnsResolver";
          value = {
            "@type" = "Custom";
            servers = { "0" = { address = "127.0.0.1"; port = 53; protocol = "udp"; }; };
            timeout = 1000;
            attempts = 1;
          };
        }
      ];
    };

    services.caddy.enable = true;
    services.caddy.virtualHosts.${auth}.extraConfig = lib.mkBefore ''
      tls ${fixture}/${auth}-cert.pem ${fixture}/${auth}-key.pem
    '';
    services.caddy.virtualHosts."mail.oriom.dev".extraConfig = lib.mkBefore ''
      tls ${fixture}/mail.oriom.dev-cert.pem ${fixture}/mail.oriom.dev-key.pem
    '';

    system.activationScripts.mailTestAgeKey.text =
      "install -D -m 0400 ${fixture}/key.txt /var/lib/sops-test/key.txt";
    system.activationScripts.setupSecrets.deps = [ "mailTestAgeKey" ];
    sops.age.keyFile = "/var/lib/sops-test/key.txt";
    sops.age.sshKeyPaths = [ ];
    sops.gnupg.sshKeyPaths = [ ];
    sops.secrets = lib.listToAttrs (map (n: lib.nameValuePair "mail/${n}"
        { sopsFile = lib.mkForce "${fixture}/secrets.yaml"; key = n; }) [ "admin-password-hash" "dkim-ed25519" ]);
  };

  testScript = ''
    import json, re

    start_all()
    machine.wait_for_unit("kanidm.service")
    machine.wait_for_unit("caddy.service")
    machine.wait_for_unit("stalwart.service", timeout=600)
    machine.wait_until_succeeds("curl -sf https://${auth}/status | grep -q true")

    out = machine.succeed("kanidm-recover-account idm_admin 2>&1")
    password = re.findall(r"[A-Za-z0-9]{48}", out)[-1]

    def kanidm(args, ok=True):
        cmd = f"KANIDM_PASSWORD={password} kanidm {args} 2>&1"
        return machine.succeed(cmd) if ok else machine.execute(cmd)

    def token(client):
        return machine.succeed(
            f"KANIDM_PASSWORD={password} python3 ${./kanidm-token.py} https://${auth} {client} "
            f"https://mail.oriom.dev/callback idm_admin").strip()

    def oidc(args):
        return json.loads(machine.succeed(f"oidctest {args}"))

    with subtest("Kanidm client for the mail"):
        kanidm("login -D idm_admin")
        kanidm("group create mail_users")
        kanidm("group add-members mail_users idm_admin")
        for client in ("oriom-mail", "other-app"):
            kanidm(f"system oauth2 create-public {client} '{client}' https://mail.oriom.dev")
            kanidm(f"system oauth2 add-redirect-url {client} https://mail.oriom.dev/callback")
            kanidm(f"system oauth2 update-scope-map {client} mail_users openid email profile")
            kanidm(f"system oauth2 prefer-short-username {client}")
        # Stalwart reads the provider's metadata only when it builds the directory (start
        # or reload; 30 s of retries). The client did not exist at start (404), so the
        # directory is unavailable until Stalwart starts again.
        machine.succeed("systemctl restart stalwart.service")
        machine.wait_for_open_port(8180)

    with subtest("record: a scope with colons in a Kanidm scope map"):
        status, out = kanidm("system oauth2 update-scope-map oriom-mail mail_users openid email profile urn:ietf:params:oauth:scope:mail", ok=False)
        print(f"URN-SCOPE status={status}: {out.strip()[:300]}")
        if status == 0:
            machine.execute(f"KANIDM_PASSWORD={password} python3 ${./kanidm-token.py} https://${auth} oriom-mail "
                            "https://mail.oriom.dev/callback idm_admin openid urn:ietf:params:oauth:scope:mail >/dev/null")
            kanidm("system oauth2 update-scope-map oriom-mail mail_users openid email profile")

    tok = token("oriom-mail")

    with subtest("a Kanidm token opens JMAP as idm_admin@oriom.dev"):
        machine.wait_until_succeeds(f"oidctest session bearer {tok} | grep -q '\"status\": 200'", timeout=60)
        r = oidc(f"session bearer {tok}")
        print(r)
        assert r["status"] == 200 and r["username"] == "idm_admin@oriom.dev", r
        # From eth1, not 127.0.0.1: Stalwart refuses a loopback X-Forwarded-For (400).
        code = machine.succeed("curl -s --resolve mail.oriom.dev:443:$(ip -4 -o addr show dev eth1 | tr -s ' ' | cut -d' ' -f4 | cut -d/ -f1) "
                               f"-o /dev/null -w '%{{http_code}}' -H 'Authorization: Bearer {tok}' https://mail.oriom.dev/.well-known/jmap").strip()
        assert code in ("200", "307"), code

    with subtest("a token for another client is refused"):
        other = token("other-app")
        r = oidc(f"session bearer {other}")
        print(r)
        assert r["status"] == 401, r

    with subtest("the Kanidm password does not work for Basic logins"):
        r = oidc(f"session basic idm_admin@oriom.dev {password}")
        assert r["status"] == 401, r
        r = oidc(f"imap idm_admin@oriom.dev {password}")
        assert not r["login"], r

    with subtest("an app password works for IMAP and SMTP"):
        # An unscoped token (unscopedTokens = "interoperable") has mail access only:
        # app passwords need urn:stalwart:oauth:scope:security in the token.
        r = oidc(f"app-password {tok}")
        assert r["response"]["methodResponses"][0][0] == "error", r
        kanidm("system oauth2 update-scope-map oriom-mail mail_users openid email profile "
               "urn:ietf:params:oauth:scope:mail urn:stalwart:oauth:scope:security")
        sec = machine.succeed(
            f"KANIDM_PASSWORD={password} python3 ${./kanidm-token.py} https://${auth} oriom-mail "
            "https://mail.oriom.dev/callback idm_admin openid urn:ietf:params:oauth:scope:mail "
            "urn:stalwart:oauth:scope:security").strip()
        r = oidc(f"app-password {sec}")
        print(json.dumps(r, indent=1))
        created = r["response"]["methodResponses"][0][1]["created"]["a"]
        secret = created.get("secret") or created.get("password")
        assert secret, created
        r = oidc(f"imap idm_admin@oriom.dev {secret}")
        assert r["login"], r
        r = oidc(f"smtp idm_admin@oriom.dev {secret} idm_admin@oriom.dev")
        assert r["sent"], r

    with subtest("recovery administrator with the OIDC directory"):
        r = oidc("session basic admin test-recovery-password")
        assert r["status"] == 200, r
        for user in ("idm_admin@oriom.dev%admin", "admin%idm_admin@oriom.dev"):
            r = oidc(f"imap '{user}' test-recovery-password")
            print(f"IMPERSONATE {user}: {r}")

    # README "Primary address (owner)": the owner oriom becomes me in Kanidm and in
    # Stalwart. Stalwart finds the account by <preferred_username>@oriom.dev (its name
    # or an alias), not by the token's sub.
    with subtest("renaming the owner: Kanidm person first, then the Stalwart account"):
        cli = ("STALWART_URL=http://127.0.0.1:8180 STALWART_USER=admin STALWART_PASSWORD=test-recovery-password "
               "stalwart-cli --no-color")

        def accounts():
            out = machine.succeed(f"{cli} query Account --json")
            return [json.loads(machine.succeed(f"{cli} get Account {json.loads(line)['id']} --json"))
                    for line in out.splitlines() if line.strip()]

        def update(account_id, patch):
            machine.succeed(f"{cli} update Account {account_id} --json '" + json.dumps(patch) + "'")

        # Kanidm refuses weak passwords (names, years).
        pw = "vX7q-Tz9m-Kp4w-Rb2n-Hd6c"

        def person_token(name):
            return machine.succeed(
                f"KANIDM_PASSWORD='{pw}' python3 ${./kanidm-token.py} https://${auth} oriom-mail "
                f"https://mail.oriom.dev/callback {name}").strip()

        def session(tok):
            return oidc(f"session bearer {tok}")

        # Test only: a password alone (Kanidm asks for MFA by default; the VPS has it).
        kanidm("group account-policy credential-type-minimum idm_all_persons any")
        kanidm("person create oriom Oriom")
        kanidm("person update oriom --mail oriom@oriom.dev")
        kanidm("group add-members mail_users oriom")
        out = kanidm("person credential create-reset-token oriom --ttl 600")
        m = re.search(r"token=([A-Za-z0-9_-]+)", out)
        assert m, out
        reset = m.group(1)
        machine.succeed(f"KANIDM_PERSON_PASSWORD='{pw}' python3 ${./kanidm-set-password.py} https://${auth} '{reset}'")

        # The first sign-in makes the account oriom; give it the alias me (the VPS's state).
        r = session(person_token("oriom"))
        assert r["status"] == 200 and r["username"] == "oriom@oriom.dev", r
        acc = r["account"]
        owner = next(a for a in accounts() if a["name"] == "oriom")
        dom = owner["domainId"]
        update(owner["id"], {"aliases": {"0": {"name": "me", "domainId": dom, "enable": True}}})
        n = len(accounts())
        early = person_token("oriom")  # issued before the rename, used at the end

        # 1. Kanidm: oriom -> me. The login me@oriom.dev is the alias: the same account.
        kanidm("person update oriom --newname me --mail me@oriom.dev")
        r = session(person_token("me"))
        print("after Kanidm rename:", r)
        assert r["status"] == 200 and r["account"] == acc, r
        # 2. Stalwart: oriom -> me, no alias left.
        update(owner["id"], {"name": "me", "aliases": {}})
        r = session(person_token("me"))
        print("after Stalwart rename:", r)
        assert r["status"] == 200 and r["username"] == "me@oriom.dev" and r["account"] == acc, r
        assert len(accounts()) == n, accounts()

        # Rollback, in reverse order: Stalwart first (oriom with the alias me), then Kanidm.
        update(owner["id"], {"name": "oriom", "aliases": {"0": {"name": "me", "domainId": dom, "enable": True}}})
        r = session(person_token("me"))
        assert r["status"] == 200 and r["account"] == acc, r
        kanidm("person update me --newname oriom --mail oriom@oriom.dev")
        r = session(person_token("oriom"))
        assert r["status"] == 200 and r["username"] == "oriom@oriom.dev" and r["account"] == acc, r
        assert len(accounts()) == n, accounts()

        # Forward again, then a token issued before the Kanidm rename (preferred_username
        # oriom, valid 15 minutes) once oriom is gone from Stalwart: recorded.
        kanidm("person update oriom --newname me --mail me@oriom.dev")
        update(owner["id"], {"name": "me", "aliases": {}})
        r = session(early)
        names = sorted(a["name"] for a in accounts())
        print(f"EARLY-TOKEN after both renames: {r}, accounts {names}")
  '';
}
