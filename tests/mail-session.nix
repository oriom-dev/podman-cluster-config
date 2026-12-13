# mail-session: stages 5 and 6 end to end on one VM. Kanidm (containers/kanidm),
# Stalwart 1.x (containers/mail, version = "1") and the webmail behind Caddy; first as
# after stage 4 (Stalwart's own directory and sign-in), then switched (specialisation
# kanidm) to Kanidm as Stalwart's directory and the sign-in gateway at /session/*.
#
#   nix build .#vmTests.mail-session -L
#
# Checks:
# - before: an account with a password, an app password and one message;
# - after the switch: the webmail's config.json says "session"; Caddy no longer
#   publishes Stalwart's sign-in (/login, /api/auth, /auth/token, /auth/revoke);
# - sign-in through /session/login on Kanidm's pages (confidential client, PKCE
#   S256, nonce), back through /session/callback; the cookies (__Host-, HttpOnly,
#   Secure, SameSite=Lax, Path=/, 10 minutes and 30 days);
# - /session/token gives an access token that opens JMAP through Caddy as the same
#   account (no second account, the message is there); refreshes rotate it;
# - POSTs without the page's Origin or the marker header are refused; a callback
#   from another browser, or used twice, fails;
# - the gateway keeps no token in clear in its database or its log;
# - a session unused for 14 days ends; logout revokes and ends it;
# - Basic with the account password fails (JMAP, IMAP); the app password made before
#   the switch works for IMAP and SMTP, also with Kanidm stopped; the recovery
#   administrator still signs in.
{ pkgs, lib, inputs, ... }:
let
  auth = "auth.oriom.dev";
  issuer = "https://${auth}/oauth2/openid/oriom-mail";

  fixture = pkgs.runCommand "mail-session-fixture"
    { nativeBuildInputs = [ pkgs.age pkgs.sops pkgs.openssl pkgs.libargon2 ]; } ''
    mkdir -p $out
    age-keygen -o $out/key.txt 2> /dev/null
    openssl genpkey -algorithm ed25519 -out ed.pem
    {
      echo "admin-password-hash: '$(printf %s test-recovery-password | argon2 "$(head -c 16 /dev/urandom | base64)" -id -t 3 -m 16 -p 1 -e)'"
      echo 'dkim-ed25519: |'; sed 's/^/  /' ed.pem
      # The real secret comes from Kanidm during the test (see LoadCredential below).
      echo 'client-secret: placeholder'
    } > plain.yaml
    sops --encrypt --age "$(age-keygen -y $out/key.txt)" \
      --input-type yaml --output-type yaml plain.yaml > $out/secrets.yaml
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout ca-key.pem -out $out/ca.pem -days 3650 -subj /CN=mail-session-test-ca \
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

  flow = pkgs.writeScriptBin "flow" ''
    #!${pkgs.python3}/bin/python3
    ${builtins.readFile ./mail-session-flow.py}
  '';

  # Basic logins and app passwords (standard library only).
  probe = pkgs.writeScriptBin "probe" ''
    #!${pkgs.python3}/bin/python3
    import base64, imaplib, json, smtplib, ssl, sys, urllib.error, urllib.request

    def basic(user, password):
        return "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()

    def http(path, auth, body=None):
        data = None if body is None else json.dumps(body).encode()
        r = urllib.request.Request("http://127.0.0.1:8180" + path, data=data, method="POST" if data else "GET")
        r.add_header("Authorization", auth)
        if data:
            r.add_header("Content-Type", "application/json")
        try:
            with urllib.request.urlopen(r, timeout=30) as resp:
                return resp.status, json.loads(resp.read() or b"null")
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode(errors="replace")[:300]

    def tls():
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        return ctx

    cmd = sys.argv[1]
    if cmd == "session":
        status, body = http("/jmap/session", basic(sys.argv[2], sys.argv[3]))
        print(json.dumps({"status": status, "username": body.get("username") if isinstance(body, dict) else None}))
    elif cmd == "app-password":
        # app-password USER PASSWORD: create an app password for USER's account.
        auth = basic(sys.argv[2], sys.argv[3])
        status, s = http("/jmap/session", auth)
        if status != 200:
            print(json.dumps({"status": status, "error": s}))
            sys.exit(0)
        acc = s["primaryAccounts"].get("urn:stalwart:jmap") or s["primaryAccounts"]["urn:ietf:params:jmap:mail"]
        status, res = http("/jmap/", auth, {
            "using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
            "methodCalls": [["x:AppPassword/set", {"accountId": acc,
                             "create": {"a": {"description": "mail client"}}}, "0"]]})
        out = {"status": status, "response": res}
        try:
            created = res["methodResponses"][0][1]["created"]["a"]
            out["secret"] = created.get("secret") or created.get("password")
        except (KeyError, TypeError, IndexError):
            pass
        print(json.dumps(out))
    elif cmd == "count":
        # count USER PASSWORD: messages in the account (JMAP, Basic).
        auth = basic(sys.argv[2], sys.argv[3])
        status, s = http("/jmap/session", auth)
        if status != 200:
            print(json.dumps({"status": status}))
            sys.exit(0)
        acc = s["primaryAccounts"]["urn:ietf:params:jmap:mail"]
        status, res = http("/jmap/", auth, {
            "using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"],
            "methodCalls": [["Email/query", {"accountId": acc, "calculateTotal": True}, "0"]]})
        print(json.dumps({"status": status, "total": res["methodResponses"][0][1].get("total")}))
    elif cmd == "imap":
        try:
            m = imaplib.IMAP4_SSL("127.0.0.1", 993, ssl_context=tls(), timeout=20)
            m.login(sys.argv[2], sys.argv[3])
            typ, data = m.select("INBOX", readonly=True)
            print(json.dumps({"login": True, "inbox": int(data[0])}))
            m.logout()
        except imaplib.IMAP4.error as e:
            print(json.dumps({"login": False, "error": str(e)[:200]}))
    elif cmd == "smtp":
        user, password, sender = sys.argv[2:5]
        try:
            s = smtplib.SMTP_SSL("127.0.0.1", 465, context=tls(), timeout=30)
            s.login(user, password)
            s.sendmail(sender, [sender], (f"From: <{sender}>\r\nTo: <{sender}>\r\nSubject: session-test\r\n"
                                         f"Message-ID: <session-test@oriom.dev>\r\n\r\nHello\r\n").encode())
            s.quit()
            print(json.dumps({"sent": True}))
        except smtplib.SMTPException as e:
            print(json.dumps({"sent": False, "error": str(e)[:200]}))
    elif cmd == "deliver":
        # deliver RCPT: one message from outside on 25.
        s = smtplib.SMTP("127.0.0.1", 25, timeout=30)
        s.sendmail("someone@example.net", [sys.argv[2]],
                   b"From: <someone@example.net>\r\nTo: <" + sys.argv[2].encode() + b">\r\nSubject: before\r\n"
                   b"Message-ID: <before@example.net>\r\n\r\nHello\r\n")
        s.quit()
        print(json.dumps({"sent": True}))
  '';
in
pkgs.testers.runNixOSTest {
  name = "mail-session";

  nodes.machine = { lib, ... }: {
    imports = [
      ../hosts/common
      inputs.sops-nix.nixosModules.sops
      ../containers/mail
      ../containers/kanidm
    ];
    virtualisation.memorySize = 3072;
    virtualisation.diskSize = 4096;
    environment.systemPackages = [ flow probe pkgs.curl pkgs.jq pkgs.sqlite ];
    networking.hosts."127.0.0.1" = [ auth "mail.oriom.dev" ];
    security.pki.certificateFiles = [ "${fixture}/ca.pem" ];

    services.oriom-kanidm = {
      enable = true;
      certificate = { cert = "${fixture}/${auth}-cert.pem"; key = "${fixture}/${auth}-key.pem"; };
      caddyLocalCerts = true;
    };

    # As after stage 4.
    services.oriom-mail = {
      enable = true;
      version = "1";
      secrets = [ "admin-password-hash" "dkim-ed25519" ];
      directInbound = true;
      imap.enable = true;
      certificate = { cert = "${fixture}/mail.oriom.dev-cert.pem"; key = "${fixture}/mail.oriom.dev-key.pem"; };
      caddyLocalCerts = true;
      webmail.enable = true;
      webmail.package = inputs.webmail.packages.${pkgs.stdenv.hostPlatform.system}.webmail;
      v1.oidc = {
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

    # Stages 5 and 6 (the switch in the test).
    specialisation.kanidm.configuration = {
      services.oriom-mail = {
        secrets = lib.mkForce [ "admin-password-hash" "dkim-ed25519" "client-secret" ];
        v1.oidc.enable = true;
        session.enable = true;
      };
      # The client secret is made by Kanidm during the test; on the host it comes from
      # sops (client-secret).
      systemd.services.oriom-mail-session.serviceConfig.LoadCredential =
        lib.mkForce [ "client-secret:/var/lib/session-test/secret" ];
      # Refresh at every /session/token (Kanidm's access tokens last 15 minutes).
      systemd.services.oriom-mail-session.environment.TOKEN_MIN_LEFT = "100000";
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
    # client-secret is declared here for the specialisation too, so name its key.
    sops.secrets = lib.listToAttrs (map (n: lib.nameValuePair "mail/${n}" {
      sopsFile = lib.mkForce "${fixture}/secrets.yaml";
      key = n;
    }) [ "admin-password-hash" "dkim-ed25519" "client-secret" ]);
  };

  testScript = ''
    import json, re

    USER = "idm_admin@oriom.dev"
    OLD_PASSWORD = "stage4-password-1234"

    start_all()
    machine.wait_for_unit("kanidm.service")
    machine.wait_for_unit("caddy.service")
    machine.wait_for_unit("stalwart.service", timeout=600)
    machine.wait_until_succeeds("curl -sf https://${auth}/status | grep -q true")
    eth1 = machine.succeed("ip -4 -o addr show dev eth1 | tr -s ' ' | cut -d' ' -f4 | cut -d/ -f1").strip()

    out = machine.succeed("kanidm-recover-account idm_admin 2>&1")
    password = re.findall(r"[A-Za-z0-9]{48}", out)[-1]

    def kanidm(args):
        return machine.succeed(f"KANIDM_PASSWORD={password} kanidm {args} 2>&1")

    def cli(args):
        return machine.succeed(
            "STALWART_URL=http://127.0.0.1:8180 STALWART_USER=admin STALWART_PASSWORD=test-recovery-password "
            f"stalwart-cli --no-color {args}")

    def run(cmd):
        out = machine.succeed(cmd)
        print(out.strip())
        return json.loads(out.strip().splitlines()[-1])

    def flow(args):
        return run(f"CONNECT_TO={eth1} KANIDM_PASSWORD={password} flow {args}")

    def probe(args):
        return run(f"probe {args}")

    with subtest("before (stage 4): an account with a password, an app password, one message"):
        dom = json.loads(cli("query Domain --json").splitlines()[0])
        cli("create Account/User --json '" + json.dumps({
            "name": "idm_admin", "domainId": dom["id"],
            "credentials": {"0": {"@type": "Password", "secret": OLD_PASSWORD}}}) + "'")
        assert probe(f"session {USER} {OLD_PASSWORD}")["status"] == 200
        r = probe(f"app-password {USER} {OLD_PASSWORD}")
        app_password = r.get("secret")
        assert app_password, r
        assert probe(f"imap {USER} {app_password}")["login"]
        probe(f"deliver {USER}")
        machine.wait_until_succeeds(f"probe count {USER} {app_password} | grep -q '\"total\": 1'", timeout=120)
        accounts_before = cli("query Account --json")

    with subtest("Kanidm: the confidential client oriom-mail (owner's commands)"):
        kanidm("login -D idm_admin")
        kanidm("group create mail_users")
        kanidm("group add-members mail_users idm_admin")
        kanidm("system oauth2 create oriom-mail 'oriom mail' https://mail.oriom.dev")
        kanidm("system oauth2 add-redirect-url oriom-mail https://mail.oriom.dev/session/callback")
        kanidm("system oauth2 update-scope-map oriom-mail mail_users openid email profile "
               "urn:ietf:params:oauth:scope:mail urn:ietf:params:oauth:scope:contacts "
               "urn:ietf:params:oauth:scope:calendars")
        kanidm("system oauth2 prefer-short-username oriom-mail")
        # Only the test reads the secret; on the host the owner puts it into sops.
        machine.succeed("install -d -m 0700 /var/lib/session-test")
        machine.succeed(f"KANIDM_PASSWORD={password} kanidm system oauth2 show-basic-secret oriom-mail 2>/dev/null "
                        "| tail -n1 | tr -d '\\n' > /var/lib/session-test/secret")
        machine.succeed("test -s /var/lib/session-test/secret")
        machine.succeed("curl -sf ${issuer}/.well-known/openid-configuration | jq -e '.issuer == \"${issuer}\"'")

    with subtest("switch to stages 5 and 6"):
        machine.succeed("/run/current-system/specialisation/kanidm/bin/switch-to-configuration test")
        machine.wait_for_unit("stalwart.service", timeout=600)
        machine.wait_for_unit("oriom-mail-session.service")
        machine.wait_for_open_port(8180)
        machine.wait_for_open_port(8190)
        ss = machine.succeed("ss -ltnH")
        assert "127.0.0.1:8190" in ss and "0.0.0.0:8190" not in ss and "*:8190" not in ss, ss

    with subtest("the webmail in session mode; Stalwart's sign-in is no longer published"):
        conf = json.loads(machine.succeed(f"curl -sf --resolve mail.oriom.dev:443:{eth1} https://mail.oriom.dev/config.json"))
        assert conf["signIn"] == "session", conf
        # The served build has the third mode.
        machine.succeed("grep -rlq /session/login ${inputs.webmail.packages.${pkgs.stdenv.hostPlatform.system}.webmail}/_next")
        for path, method in [("/login", "GET"), ("/api/auth/client", "GET"), ("/api/auth", "POST"),
                             ("/auth/token", "POST"), ("/auth/revoke", "POST"), ("/session/other", "GET")]:
            r = flow(f"get {path} {method}")
            assert r["status"] == 404, (path, r)

    with subtest("sign-in on Kanidm's pages through /session/login"):
        r = flow("login /tmp/jar1 idm_admin")
        loc = r["login_location"]
        assert loc.startswith("https://${auth}/"), loc
        q = dict(x.split("=", 1) for x in loc.split("?", 1)[1].split("&"))
        assert q["client_id"] == "oriom-mail" and q["code_challenge_method"] == "S256", q
        assert q["redirect_uri"] == "https%3A%2F%2Fmail.oriom.dev%2Fsession%2Fcallback", q
        assert q.get("nonce") and q.get("state"), q
        assert "urn%3Astalwart%3Aoauth%3Ascope%3Asecurity" not in q["scope"], q
        lc = r["login_set_cookie"][0]
        assert lc.startswith("__Host-oriom-mail-login=") and "Max-Age=600" in lc, lc
        for attr in ("Path=/", "Secure", "HttpOnly", "SameSite=Lax"):
            assert attr in lc, (attr, lc)
        assert r["callback"] == "https://mail.oriom.dev/session/callback", r
        assert r["status"] == 303 and r["location"] == "/", r
        sc = [c for c in r["set_cookie"] if c.startswith("__Host-oriom-mail-session=")]
        assert len(sc) == 1 and "Max-Age=2592000" in sc[0], r
        for attr in ("Path=/", "Secure", "HttpOnly", "SameSite=Lax"):
            assert attr in sc[0], (attr, sc)
        assert any(c.startswith("__Host-oriom-mail-login=;") and "Max-Age=0" in c for c in r["set_cookie"]), r

    with subtest("an access token opens JMAP as the same account"):
        t1 = flow("token /tmp/jar1")
        assert t1["status"] == 200 and t1["cache_control"] == "no-store", t1
        tok = t1["body"]["access_token"]
        r = flow(f"jmap {tok}")
        assert r["status"] == 200 and r["username"] == USER, r
        assert probe(f"count {USER} {app_password}")["total"] == 1
        # No second account was made at the first sign-in.
        assert cli("query Account --json") == accounts_before
        # A refresh (rotated refresh token) gives a new token that works too.
        t2 = flow("token /tmp/jar1")
        assert t2["status"] == 200 and t2["body"]["access_token"] != tok, t2
        assert flow(f"jmap {t2['body']['access_token']}")["status"] == 200
        t3 = flow("token /tmp/jar1")
        assert t3["status"] == 200, t3

    with subtest("POSTs need the page's Origin and the marker header"):
        for mode in ("no-origin", "other-origin", "no-header"):
            r = flow(f"token /tmp/jar1 {mode}")
            assert r["status"] == 403, (mode, r)
            r = flow(f"logout /tmp/jar1 {mode}")
            assert r["status"] == 403, (mode, r)
        assert flow("token /tmp/jar1")["status"] == 200

    with subtest("a callback from another browser, or used twice, fails"):
        callback = machine.succeed(f"CONNECT_TO={eth1} KANIDM_PASSWORD={password} flow login-stop /tmp/jar2 idm_admin").strip()
        machine.succeed("cp /tmp/jar2 /tmp/jar2-copy")
        # Another browser with a sign-in of its own.
        flow("visit /tmp/jar3 https://mail.oriom.dev/session/login")
        r = flow(f"visit /tmp/jar3 '{callback}'")
        assert r["status"] == 303 and r["location"] == "/?signin=failed", r
        assert flow("token /tmp/jar3")["status"] == 401
        # Without any cookie.
        r = flow(f"visit /tmp/jar5 '{callback}'")
        assert r["status"] == 303 and r["location"] == "/?signin=failed", r
        # The browser that started it.
        r = flow(f"visit /tmp/jar2 '{callback}'")
        assert r["status"] == 303 and r["location"] == "/", r
        assert flow("token /tmp/jar2")["status"] == 200
        # Used twice (the same browser's cookies as before the first use).
        r = flow(f"visit /tmp/jar2-copy '{callback}'")
        assert r["status"] == 303 and r["location"] == "/?signin=failed", r

    with subtest("no token in clear in the gateway's database or log"):
        tok = flow("token /tmp/jar1")["body"]["access_token"]
        db = "/var/lib/private/oriom-mail-session/sessions.sqlite"
        machine.succeed(f"test -s {db}")
        mode = machine.succeed("stat -c %a /var/lib/private/oriom-mail-session").strip()
        assert mode == "700", mode
        sig = tok.split(".")[-1][:24]
        machine.fail(f"grep -rqa -- '{sig}' /var/lib/private/oriom-mail-session")
        machine.fail(f"journalctl -u oriom-mail-session -o cat | grep -q -- '{sig}'")
        jar = json.loads(machine.succeed("cat /tmp/jar1"))
        cookie = jar["__Host-oriom-mail-session"]["value"]
        machine.fail(f"grep -rqa -- '{cookie}' /var/lib/private/oriom-mail-session")
        machine.fail(f"journalctl -u oriom-mail-session -o cat | grep -q -- '{cookie}'")
        print(machine.succeed("journalctl -u oriom-mail-session -o cat | tail -20"))

    with subtest("passwords no longer work for Basic; the app password and the recovery administrator do"):
        assert probe(f"session {USER} {OLD_PASSWORD}")["status"] == 401
        assert not probe(f"imap {USER} {OLD_PASSWORD}")["login"]
        assert probe(f"imap {USER} {app_password}")["login"]
        assert probe(f"smtp {USER} {app_password} {USER}")["sent"]
        assert probe("session admin test-recovery-password")["status"] == 200
        # Stalwart's own sign-in for the account now points to Kanidm (the tailnet
        # /account would send it there with the web interface's client).
        d = json.loads(machine.succeed(f"curl -s http://127.0.0.1:8180/api/discover/{USER}"))
        print(f"DISCOVER: issuer={d.get('issuer')} authorize={d.get('authorization_endpoint')}")
        assert d.get("issuer") == "${issuer}", d
        d = json.loads(machine.succeed("curl -s http://127.0.0.1:8180/api/discover/admin"))
        assert d.get("issuer") != "${issuer}", d
        # Record: whether the recovery administrator can make an app password for the
        # account (as <account>%admin), the way left once /account signs in with Kanidm.
        r = probe(f"app-password '{USER}%admin' test-recovery-password")
        print(f"APP-PASSWORD-AS-ADMIN: {json.dumps(r)[:400]}")
        if r.get("secret"):
            assert probe(f"imap {USER} {r['secret']}")["login"]

    with subtest("with Kanidm stopped: app password and recovery administrator; the session waits"):
        machine.succeed("systemctl stop kanidm.service")
        assert probe(f"imap {USER} {app_password}")["login"]
        assert probe(f"smtp {USER} {app_password} {USER}")["sent"]
        assert probe("session admin test-recovery-password")["status"] == 200
        r = flow("token /tmp/jar1")
        assert r["status"] == 502, r
        machine.succeed("systemctl start kanidm.service")
        machine.wait_until_succeeds("curl -sf https://${auth}/status | grep -q true")
        machine.wait_until_succeeds(f"CONNECT_TO={eth1} flow token /tmp/jar1 | grep -q '\"status\": 200'", timeout=60)

    with subtest("a session unused for 14 days ends"):
        flow("login /tmp/jar4 idm_admin")
        assert flow("token /tmp/jar4")["status"] == 200
        jar = json.loads(machine.succeed("cat /tmp/jar4"))
        digest = machine.succeed(f"printf %s '{jar['__Host-oriom-mail-session']['value']}' | sha256sum | cut -d' ' -f1").strip()
        machine.succeed(f"sqlite3 {db} \"UPDATE sessions SET last_used = last_used - 15*86400 WHERE id = '{digest}'\"")
        r = flow("token /tmp/jar4")
        assert r["status"] == 401 and any("Max-Age=0" in c for c in r["set_cookie"]), r
        assert flow("token /tmp/jar1")["status"] == 200

    with subtest("logout revokes and ends the session"):
        machine.succeed("cp /tmp/jar1 /tmp/jar1-copy")
        r = flow("logout /tmp/jar1")
        assert r["status"] == 204 and any(c.startswith("__Host-oriom-mail-session=;") and "Max-Age=0" in c
                                          for c in r["set_cookie"]), r
        machine.succeed("journalctl -u oriom-mail-session -o cat | grep -q 'session ended (logout)'")
        machine.fail("journalctl -u oriom-mail-session -o cat | grep -q 'revocation failed'")
        machine.succeed("journalctl -u oriom-mail-session -o cat | grep -q 'refresh token revoked'")
        # The cookie the browser had: the session is gone on the server.
        assert flow("token /tmp/jar1-copy")["status"] == 401

    with subtest("roll back to the generation before (Stalwart's own directory)"):
        assert flow("token /tmp/jar2")["status"] == 200
        machine.succeed("/run/booted-system/bin/switch-to-configuration test")
        machine.wait_for_unit("stalwart.service", timeout=600)
        machine.wait_for_open_port(8180)
        machine.fail("systemctl is-active oriom-mail-session.service")
        # The same account, its mail (the one from before and the two sent since) and
        # its app passwords stay; the password works again; no second account.
        assert cli("query Account --json") == accounts_before
        assert probe(f"session {USER} {OLD_PASSWORD}")["status"] == 200
        assert probe(f"imap {USER} {app_password}")["login"]
        r = probe(f"count {USER} {OLD_PASSWORD}")
        print(f"ROLLBACK-COUNT: {r}")
        assert r["total"] >= 1, r
        conf = json.loads(machine.succeed(f"curl -sf --resolve mail.oriom.dev:443:{eth1} https://mail.oriom.dev/config.json"))
        assert conf["signIn"] == "authorize", conf
        assert flow("get /session/login")["status"] == 404
        # Kanidm tokens are no longer accepted.
        assert flow(f"jmap {tok}")["status"] == 401
  '';
}
