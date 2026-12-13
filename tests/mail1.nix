# mail1: containers/mail with Stalwart 1.x (`services.oriom-mail.version = "1"`),
# behind Caddy, with the Gmail copy on.
#
#   nix build .#vmTests.mail1 -L
#
# One VM without Internet; throwaway secrets in a sops file (as tests/mail.nix). Checks:
# - first start: recovery mode on 127.0.0.1:8180 applies the plan, then the normal
#   start has only this module's listeners (no 8080, 443, 4190 or POP3);
# - every start applies the plan first in recovery mode (127.0.0.1:18181, one-time
#   administrator) and changes nothing;
# - the recovery administrator manages Stalwart with stalwart-cli, signing in with
#   the password whose argon2id hash is admin-password-hash (no plain password on the
#   host); the old fallback-admin-hash is not used;
# - an account, then jmap-setup.py: the account's script includes the global
#   oriom-categories script (Sieve `include :global` in 1.x);
# - port 25: catch-all for oriom.dev, the ingest script's headers and the category
#   filing, relay refused; the Gmail copy is queued for the copy-to address;
# - port 465: login, From check (oriom-submit), local delivery;
# - outbound routes: a domain whose MX is Google's (google.com, googlemail.com) is
#   delivered over IPv4 only, another one IPv6 first (MX records from dnsmasq);
# - IMAP 993: TLS 1.3 only;
# - Caddy publishes JMAP only;
# - the web interface on the tailnet host (adminTailnet, without the sidecar): its
#   index.html names the registered client oriom-mail-webui; sign-in on that host
#   back to https://<tailnet host>/account/oauth/callback, then an app password made
#   with that token works for IMAP;
#   a client_id URL (client metadata document) is still refused;
# - a new certificate is used after the restart that ACME's reload causes;
# - stalwart-export.service writes a dump and starts Stalwart again;
# - no errors about the configuration in the journal.
{ pkgs, lib, inputs, ... }:
let
  copyTo = "copy.test@gmail.example";
  ownerPassword = "Owner-Passw0rd-2026!";

  fixture = pkgs.runCommand "mail1-test-fixture"
    { nativeBuildInputs = [ pkgs.age pkgs.sops pkgs.openssl pkgs.libargon2 ]; } ''
    mkdir -p $out
    age-keygen -o $out/key.txt 2> /dev/null
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out rsa.pem 2> /dev/null
    openssl genpkey -algorithm ed25519 -out ed.pem
    {
      echo "fallback-admin-hash: '$(openssl passwd -6 test-admin-password)'"
      echo "admin-password-hash: '$(printf %s test-recovery-password | argon2 "$(head -c 16 /dev/urandom | base64)" -id -t 3 -m 16 -p 1 -e)'"
      echo 'dkim-rsa: |'; sed 's/^/  /' rsa.pem
      echo 'dkim-ed25519: |'; sed 's/^/  /' ed.pem
      echo 'copy-to: |'; echo '  ${copyTo}'
      echo 'tailscale-authkey: TS_AUTHKEY=unused'
    } > plain.yaml
    sops --encrypt --age "$(age-keygen -y $out/key.txt)" \
      --input-type yaml --output-type yaml plain.yaml > $out/secrets.yaml
    for n in a b; do
      openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=mail.oriom.dev \
        -addext subjectAltName=DNS:mail.oriom.dev \
        -keyout $out/tls-key-$n.pem -out $out/tls-cert-$n.pem 2> /dev/null
    done
  '';

  helper = pkgs.writeScriptBin "mailtest" ''
    #!${pkgs.python3}/bin/python3
    import base64, json, os, smtplib, ssl, sys, urllib.request

    BASE = "http://127.0.0.1:8180"
    USER, PASSWORD = "owner@oriom.dev", "${ownerPassword}"

    def req(method, path, body=None, ctype="application/json"):
        data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
        r = urllib.request.Request(BASE + path, data=data, method=method)
        r.add_header("Authorization", "Basic " + base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode())
        if data is not None:
            r.add_header("Content-Type", ctype)
        with urllib.request.urlopen(r) as resp:
            return json.loads(resp.read() or b"null")

    def account():
        return req("GET", "/.well-known/jmap")["primaryAccounts"]["urn:ietf:params:jmap:mail"]

    def jmap(calls):
        return req("POST", "/jmap/", {"using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"],
                                      "methodCalls": calls})["methodResponses"]

    def mailboxes():
        res = jmap([["Mailbox/get", {"accountId": account(), "properties": ["name", "parentId"]}, "0"]])
        boxes = res[0][1]["list"]
        byid = {b["id"]: b for b in boxes}
        def full(b):
            return (full(byid[b["parentId"]]) + "/" if b.get("parentId") else "") + b["name"]
        return {b["id"]: full(b) for b in boxes}

    cmd = sys.argv[1]
    if cmd == "list":
        acc = account()
        names = mailboxes()
        res = jmap([
            ["Email/query", {"accountId": acc}, "q"],
            ["Email/get", {"accountId": acc, "#ids": {"resultOf": "q", "name": "Email/query", "path": "/ids"},
                           "properties": ["subject", "mailboxIds", "keywords",
                                          "header:X-Oriom-Original-To:asText:all",
                                          "header:X-Oriom-Category:asText:all"]}, "g"]])
        print(json.dumps({e["subject"]: {
            "mailboxes": sorted(names[m] for m in e["mailboxIds"]),
            "keywords": sorted(e["keywords"]),
            "original": e["header:X-Oriom-Original-To:asText:all"],
            "category": e["header:X-Oriom-Category:asText:all"],
        } for e in res[1][1]["list"]}, ensure_ascii=False))
    elif cmd == "send":
        # send PORT RCPT SUBJECT; MAILTEST_FROM / MAILTEST_HEADER_FROM for 465.
        port, rcpt, subject = int(sys.argv[2]), sys.argv[3], sys.argv[4]
        body = (f"From: Sender <sender@example.com>\r\nTo: <{rcpt}>\r\nSubject: {subject}\r\n"
                f"Message-ID: <{subject}@example.com>\r\nDate: Thu, 10 Dec 2026 12:00:00 +0000\r\n"
                f"\r\nHello {subject}\r\n")
        try:
            if port == 465:
                ctx = ssl.create_default_context()
                ctx.check_hostname = False
                ctx.verify_mode = ssl.CERT_NONE
                s = smtplib.SMTP_SSL("127.0.0.1", 465, context=ctx, timeout=60)
                s.login(USER, PASSWORD)
                sender = os.environ.get("MAILTEST_FROM", USER)
                hfrom = os.environ.get("MAILTEST_HEADER_FROM", f"Owner <{sender}>")
                body = body.replace("Sender <sender@example.com>", hfrom)
            else:
                s = smtplib.SMTP("127.0.0.1", 25, local_hostname="sender.example.com", timeout=60)
                sender = "sender@example.com"
            s.sendmail(sender, [rcpt], body.encode())
            s.quit()
            print("accepted")
        except smtplib.SMTPRecipientsRefused as e:
            code, msg = list(e.recipients.values())[0]
            print("refused", code, msg.decode(errors="replace"))
        except smtplib.SMTPDataError as e:
            print("data-refused", e.smtp_code)
        except smtplib.SMTPResponseException as e:
            print("error", e.smtp_code)
    elif cmd == "app-password":
        # app-password TOKEN: as /account does, through the admin listener (the
        # tailnet sidecar's upstream), with the token from the web interface's client.
        def call(path, body=None):
            data = None if body is None else json.dumps(body).encode()
            r = urllib.request.Request("http://127.0.0.1:8181" + path, data=data,
                                       method="GET" if data is None else "POST")
            r.add_header("Host", "${adminHost}")
            r.add_header("Authorization", "Bearer " + sys.argv[2])
            if data is not None:
                r.add_header("Content-Type", "application/json")
            with urllib.request.urlopen(r) as resp:
                return json.loads(resp.read())
        s = call("/jmap/session")
        acc = s["primaryAccounts"].get("urn:stalwart:jmap") or s["primaryAccounts"]["urn:ietf:params:jmap:mail"]
        res = call("/jmap/", {"using": ["urn:ietf:params:jmap:core", "urn:stalwart:jmap"],
                              "methodCalls": [["x:AppPassword/set", {"accountId": acc,
                                               "create": {"a": {"description": "thunderbird"}}}, "0"]]})
        print(json.dumps(res))
    elif cmd == "imap":
        # imap USER PASSWORD
        import imaplib
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        try:
            m = imaplib.IMAP4_SSL("127.0.0.1", 993, ssl_context=ctx, timeout=20)
            m.login(sys.argv[2], sys.argv[3])
            m.logout()
            print(json.dumps({"ok": True}))
        except imaplib.IMAP4.error as e:
            print(json.dumps({"ok": False, "error": str(e)}))
    elif cmd == "tls":
        import socket
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        v = {"1.2": ssl.TLSVersion.TLSv1_2, "1.3": ssl.TLSVersion.TLSv1_3}[sys.argv[2]]
        ctx.minimum_version = ctx.maximum_version = v
        try:
            with socket.create_connection(("127.0.0.1", 993), timeout=10) as raw:
                with ctx.wrap_socket(raw) as t:
                    print(json.dumps({"ok": True, "greeting": t.recv(200).decode(errors="replace")}))
        except (ssl.SSLError, OSError) as e:
            print(json.dumps({"ok": False, "error": type(e).__name__}))
  '';

  # Through the VM's own eth1 address: Stalwart 1.x refuses (400) an X-Forwarded-For
  # that names a loopback address, which is what Caddy sends for a client on 127.0.0.1.
  adminHost = "mail-admin.tailc8f497.ts.net";
  caddyCurl = "curl -sk --resolve mail.oriom.dev:443:$(ip -4 -o addr show dev eth1 | tr -s ' ' | cut -d' ' -f4 | cut -d/ -f1)";
  certDir = "/var/lib/mail-test-cert";
  mxIPv6 = "fd25::25";
in
pkgs.testers.runNixOSTest {
  name = "mail1";

  nodes.mail = { config, lib, ... }: {
    imports = [
      ../hosts/common
      inputs.sops-nix.nixosModules.sops
      ../containers/mail
    ];
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    environment.systemPackages = [ helper pkgs.curl pkgs.openssl pkgs.jq ];
    networking.hosts."127.0.0.1" = [ "mail.oriom.dev" adminHost ];

    services.oriom-mail = {
      enable = true;
      version = "1";
      secrets = [ "fallback-admin-hash" "admin-password-hash" "dkim-rsa" "dkim-ed25519" "copy-to" ];
      directInbound = true;
      gmailCopy.enable = true;
      imap.enable = true;
      # A file that can be replaced, as ACME does.
      certificate = { cert = "${certDir}/cert.pem"; key = "${certDir}/key.pem"; };
      caddyLocalCerts = true;
      sourceAddresses.ipv4 = "127.0.0.1";
      sourceAddresses.ipv6 = "::1";
      # IPv6 first, Google's MX over IPv4 only (googleIPv4Only, the default).
      outboundIPv6 = true;
      v1.catchAllAddress = "owner@oriom.dev";
      # The admin listener on 127.0.0.1:8181 and the web interface's client; the
      # sidecar itself (tailscaled) is off below (no tailnet here).
      adminTailnet.enable = true;
      # A stand-in for the webmail's files: the test checks the sign-in paths and
      # Stalwart's OAuth client, not the app (its own repository tests that).
      webmail.enable = true;
      webmail.package = pkgs.runCommand "webmail-stub" { } ''
        mkdir -p $out
        echo stub > $out/index.html
        echo missing > $out/404.html
      '';
      # No Internet: sender checks off, DNS fails fast (test only).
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
    system.activationScripts.mailTestCert.text = ''
      if [ ! -e ${certDir}/cert.pem ]; then
        install -D -m 0400 ${fixture}/tls-cert-a.pem ${certDir}/cert.pem
        install -D -m 0400 ${fixture}/tls-key-a.pem ${certDir}/key.pem
      fi
    '';

    # Stalwart's resolver (127.0.0.1:53, above): MX records for the outbound routes.
    # gtest.test and gmtest.test have Google's MX names, other.test does not; every
    # MX host is this VM (eth1's IPv4 and an extra IPv6), so Stalwart connects to
    # its own port 25 (and is refused as a relay there). Names under these domains
    # that are not listed get NXDOMAIN (TLSA, MTA-STS); others are refused.
    networking.interfaces.eth1.ipv6.addresses = [ { address = mxIPv6; prefixLength = 64; } ];
    services.dnsmasq = {
      enable = true;
      resolveLocalQueries = false;
      settings = {
        listen-address = "127.0.0.1";
        bind-interfaces = true;
        no-resolv = true;
        local = [ "/test/" "/google.com/" "/googlemail.com/" ];
        mx-host = [
          "gtest.test,gmail-smtp-in.l.google.com,5"
          "gmtest.test,aspmx2.googlemail.com,10"
          "other.test,mx.other.test,10"
        ];
        host-record = map (h: "${h},${config.networking.primaryIPAddress},${mxIPv6}")
          [ "gmail-smtp-in.l.google.com" "aspmx2.googlemail.com" "mx.other.test" ];
      };
    };

    systemd.services.podman-mail-admin-ts.enable = lib.mkForce false;

    services.caddy.enable = true;
    services.caddy.globalConfig = ''
      local_certs
      skip_install_trust
    '';

    system.activationScripts.mailTestAgeKey.text =
      "install -D -m 0400 ${fixture}/key.txt /var/lib/sops-test/key.txt";
    system.activationScripts.setupSecrets.deps = [ "mailTestAgeKey" ];
    sops.age.keyFile = "/var/lib/sops-test/key.txt";
    sops.age.sshKeyPaths = [ ];
    sops.gnupg.sshKeyPaths = [ ];
    sops.secrets = lib.listToAttrs (map (n: lib.nameValuePair "mail/${n}"
        { sopsFile = lib.mkForce "${fixture}/secrets.yaml"; key = n; }) [ "fallback-admin-hash" "admin-password-hash" "dkim-rsa" "dkim-ed25519" "copy-to" "tailscale-authkey" ]);
  };

  testScript = { nodes, ... }: ''
    import json, re, time

    def cli(args):
        return mail.succeed(
            "STALWART_URL=http://127.0.0.1:8180 STALWART_USER=admin STALWART_PASSWORD=test-recovery-password "
            f"stalwart-cli --no-color {args}")

    def send(args, env=""):
        time.sleep(0.4)
        return mail.succeed(f"{env} mailtest send {args}").strip()

    start_all()
    mail.wait_for_unit("stalwart.service", timeout=600)
    mail.wait_for_unit("caddy.service")
    for port in [25, 465, 993, 8180, 8181, 443]:
        mail.wait_for_open_port(port)

    with subtest("first start in recovery mode, then only this module's listeners"):
        jlog = mail.succeed("journalctl -b -u stalwart.service -o cat")
        assert "first start: applying the configuration in recovery mode" in jlog, jlog
        mail.succeed("test -e /var/lib/stalwart-v1/.provisioned")
        mail.succeed("test ! -e /var/lib/stalwart")
        ss = mail.succeed("ss -ltnpH | grep stalwart")
        print(ss)
        assert "127.0.0.1:8180" in ss and "127.0.0.1:8181" in ss, ss
        for port in ("25", "465", "993"):
            assert f"*:{port} " in ss or f"[::]:{port} " in ss, (port, ss)
        for port in ("8080", "443", "4190", "995", "110", "143", "18181"):
            assert f":{port} " not in ss, (port, ss)
        props = mail.succeed("systemctl show stalwart -p MemoryMax -p User -p Type")
        assert "MemoryMax=536870912" in props and "User=stalwart" in props and "Type=notify" in props, props

    with subtest("recovery administrator: the password against the hash in admin-password-hash"):
        mail.succeed("grep -q '^[$]argon2id[$]' /run/secrets/mail/admin-password-hash")
        mail.fail("grep -rq test-recovery-password /run/secrets /run/credentials /var/lib/stalwart-v1 /etc/systemd")
        code = mail.succeed("curl -s -o /dev/null -w '%{http_code}' -u admin:test-recovery-password http://127.0.0.1:8180/jmap/session").strip()
        assert code == "200", code
        code = mail.succeed("curl -s -o /dev/null -w '%{http_code}' -u admin:wrong-password http://127.0.0.1:8180/jmap/session").strip()
        assert code == "401", code
        out = cli("query NetworkListener --json")
        names = sorted(json.loads(l)["name"] for l in out.splitlines() if l.strip())
        assert names == ["admin", "http", "imaps", "smtp", "submissions"], names
        code = mail.succeed("curl -s -o /dev/null -w '%{http_code}' -u admin:test-admin-password http://127.0.0.1:8180/jmap/session").strip()
        assert code == "401", code

    with subtest("settings from the plan"):
        dkim = cli("query DkimSignature --json")
        assert "s2026r" in dkim and "s2026e" in dkim, dkim
        print(cli("get MtaStageData --json"))
        scripts = cli("query SieveUserScript --json")
        assert "oriom-categories" in scripts, scripts
        # The copy address is filled in at provisioning time; the plan has a placeholder.
        plan = mail.succeed("cat ${nodes.mail.services.oriom-mail.v1.plan}")
        assert "@COPY_TO@" in plan and "${copyTo}" not in plan
        sid = json.loads(scripts.splitlines()[0])["id"]
        assert "${copyTo}" in cli(f"get SieveUserScript {sid} --json")

    with subtest("an account and the global category script"):
        dom = json.loads(cli("query Domain --json").splitlines()[0])
        assert dom["name"] == "oriom.dev", dom
        cli("create Account/User --json '" + json.dumps({
            "name": "owner", "domainId": dom["id"],
            "credentials": {"0": {"@type": "Password", "secret": "${ownerPassword}"}}}) + "'")
        out = mail.succeed("printf '${ownerPassword}\n' | ${pkgs.python3.interpreter} ${../lib/mail/jmap-setup.py} --url http://127.0.0.1:8180 owner@oriom.dev shop bank")
        print(out)
        assert "script 'oriom' created and active" in out and "Categories/shop created" in out, out

    with subtest("port 25: catch-all, categories, relay refused"):
        assert send("25 shop.amazon@oriom.dev registered") == "accepted"
        assert send("25 promo.x@oriom.dev unregistered") == "accepted"
        assert send("25 'weird_addr@oriom.dev' nocategory") == "accepted"
        out = send("25 someone@example.net relay")
        assert out.startswith("refused 5"), out
        mail.wait_until_succeeds("mailtest list | jq -e 'has(\"registered\") and has(\"unregistered\") and has(\"nocategory\")'", timeout=60)
        got = json.loads(mail.succeed("mailtest list"))
        print(json.dumps(got, indent=1, ensure_ascii=False))
        assert got["registered"]["mailboxes"] == ["Categories/shop", "Inbox"], got["registered"]
        assert got["registered"]["original"] == ["shop.amazon@oriom.dev"], got["registered"]
        assert got["registered"]["category"] == ["shop"], got["registered"]
        assert "$cat_shop" in got["registered"]["keywords"], got["registered"]
        assert got["unregistered"]["mailboxes"] == ["Unregistered/promo"], got["unregistered"]
        assert got["nocategory"]["mailboxes"] == ["Unregistered"], got["nocategory"]

    with subtest("the Gmail copy is queued for the copy-to address"):
        mail.wait_until_succeeds("STALWART_URL=http://127.0.0.1:8180 STALWART_USER=admin STALWART_PASSWORD=test-recovery-password "
                                 "stalwart-cli --no-color query QueuedMessage --fields recipients,returnPath --json | grep -q '${copyTo}'", timeout=60)
        queued = [json.loads(l) for l in cli("query QueuedMessage --fields recipients,returnPath --json").splitlines() if "${copyTo}" in l]
        print(queued)
        # The account's own address as envelope sender (no SRS), as with 0.15.
        assert all(q["returnPath"] == "owner@oriom.dev" for q in queued), queued

    with subtest("port 465: login, From check, local delivery"):
        assert send("465 shop.amazon@oriom.dev submitted") == "accepted"
        out = send("465 shop.amazon@oriom.dev forged-from", "MAILTEST_HEADER_FROM='Other <other@example.com>'")
        assert out.startswith("data-refused 5") or out.startswith("error 5"), out
        mail.wait_until_succeeds("mailtest list | jq -e 'has(\"submitted\")'", timeout=60)

    with subtest("outbound routes: Google's MX over IPv4 only, other MX IPv6 first"):
        rules = cli("get MtaOutboundStrategy --json")
        print(rules)
        assert "mx-ipv4" in rules and "googlemail.com" in rules, rules
        routes = cli("query MtaRoute --json")
        assert "mx-ipv4" in routes, routes
        for rcpt in ("someone@gtest.test", "someone@gmtest.test", "someone@other.test"):
            assert send(f"465 {rcpt} out-{rcpt.split('@')[1]}") == "accepted", rcpt
        v4 = "${nodes.mail.networking.primaryIPAddress}"
        def connects():
            out = mail.succeed("journalctl -u stalwart.service -o json --output-fields=MESSAGE,DOMAIN,REMOTEIP,LOCALIP,HOSTNAME")
            seen = {}
            for line in out.splitlines():
                e = json.loads(line)
                if e.get("MESSAGE") == "Connecting to remote server" and e.get("DOMAIN", "").endswith(".test"):
                    seen.setdefault(e["DOMAIN"], []).append((e.get("HOSTNAME"), e.get("LOCALIP"), e.get("REMOTEIP")))
            return seen
        for _ in range(60):
            seen = connects()
            if len(seen) == 3:
                break
            time.sleep(2)
        print(json.dumps(seen, indent=1))
        for dom in ("gtest.test", "gmtest.test"):
            assert all(r == v4 and l == "127.0.0.1" for _, l, r in seen[dom]), (dom, seen[dom])
        assert seen["other.test"][0][2] == "${mxIPv6}" and seen["other.test"][0][1] == "::1", seen["other.test"]

    with subtest("IMAP 993: TLS 1.3 only"):
        r13 = json.loads(mail.succeed("mailtest tls 1.3"))
        assert r13["ok"] and "* OK" in r13["greeting"], r13
        r12 = json.loads(mail.succeed("mailtest tls 1.2"))
        assert not r12["ok"], r12

    with subtest("Caddy publishes JMAP only"):
        mail.wait_until_succeeds("${caddyCurl} -sf -o /dev/null -u owner@oriom.dev:'${ownerPassword}' https://mail.oriom.dev/.well-known/jmap", timeout=60)
        s = json.loads(mail.succeed("${caddyCurl} -L -u owner@oriom.dev:'${ownerPassword}' https://mail.oriom.dev/.well-known/jmap"))
        assert s["apiUrl"].startswith("https://mail.oriom.dev/"), s["apiUrl"]
        for path in ["/api/schema", "/admin", "/account", "/api", "/healthz/live"]:
            code = mail.succeed(f"${caddyCurl} -o /dev/null -w '%{{http_code}}' -u admin:test-recovery-password https://mail.oriom.dev{path}").strip()
            assert code == "404", (path, code)

    def signin(user, password, redirect="https://mail.oriom.dev/"):
        ip = mail.succeed("ip -4 -o addr show dev eth1 | tr -s ' ' | cut -d' ' -f4 | cut -d/ -f1").strip()
        out = mail.succeed(f"CONNECT_TO={ip} ${pkgs.python3.interpreter} ${./stalwart1-signin.py} "
                           f"https://mail.oriom.dev oriom-webmail {redirect} {user} '{password}'")
        return json.loads(out.strip().splitlines()[-1])

    with subtest("webmail sign-in on 1.x: /login, code with PKCE, token (through Caddy)"):
        cfg = json.loads(mail.succeed("${caddyCurl} https://mail.oriom.dev/config.json"))
        assert cfg["signIn"] == "authorize", cfg
        page = mail.succeed("${caddyCurl} --compressed https://mail.oriom.dev/login")
        asset = re.search(r"/ui-[0-9a-f]{12}\.js", page)
        assert asset, page[:300]
        code = mail.succeed("${caddyCurl} -o /dev/null -w '%{http_code}' https://mail.oriom.dev" + asset.group(0)).strip()
        assert code == "200", code
        out = signin("owner@oriom.dev", "${ownerPassword}")
        print(out)
        assert out["login"] == "authenticated" and out["state_ok"] and out["redirect"] == "https://mail.oriom.dev/", out
        assert out["token_status"] == 200 and out["refresh"] and out["username"] == "owner@oriom.dev", out
        assert out["reuse_status"] in (400, 401), out
        # Refresh with client_id works through Caddy; after /auth/revoke it does not.
        assert out["refresh_status"] == 200 and out["refresh_access"], out
        assert out["revoke_status"] == 200 and out["after_revoke_status"] in (400, 401), out
        bad = signin("owner@oriom.dev", "wrong-password")
        print(bad)
        assert "token_status" not in bad, bad
        # Another redirect URI is refused for this client.
        other = signin("owner@oriom.dev", "${ownerPassword}", "https://evil.example/")
        print(other)
        assert "token_status" not in other, other

    with subtest("web interface on the tailnet host: registered client, sign-in, app password"):
        # Stalwart unpacks the interface after the start; its index.html then names
        # the registered client.
        mail.wait_until_succeeds("curl -sf -H 'Host: ${adminHost}' http://127.0.0.1:8181/account/ | grep -q 'name=\"oauth-client-id\" content=\"oriom-mail-webui\"'", timeout=180)
        page = mail.succeed("curl -sf -H 'Host: ${adminHost}' http://127.0.0.1:8181/admin/")
        assert 'content="oriom-mail-webui"' in page, page[:500]
        cid = json.loads([l for l in cli("query OAuthClient --json").splitlines() if "oriom-mail-webui" in l][0])["id"]
        client = json.loads(cli(f"get OAuthClient {cid} --json"))
        print(client)
        assert sorted(client["redirectUris"]) == ["https://${adminHost}/account/oauth/callback",
                                                  "https://${adminHost}/admin/oauth/callback"], client
        # The interface reads its endpoints from /api/discover on its own host: they
        # are relative, so sign-in (/login, /api/auth, /auth/token) stays on the
        # tailnet host. Here through the admin listener, the sidecar's upstream.
        disc = json.loads(mail.succeed("curl -sf -H 'Host: ${adminHost}' http://127.0.0.1:8181/api/discover/owner@oriom.dev"))
        print(disc)
        assert disc["authorization_endpoint"] == "/login" and disc["token_endpoint"] == "/auth/token", disc
        def admin_signin(cid, redirect, env=""):
            out = mail.succeed(
                f"{env} ${pkgs.python3.interpreter} ${./stalwart1-signin.py} "
                f"http://${adminHost}:8181 '{cid}' {redirect} owner@oriom.dev '${ownerPassword}'")
            return json.loads(out.strip().splitlines()[-1])
        out = admin_signin("oriom-mail-webui", "https://${adminHost}/account/oauth/callback", "SIGNIN_ACCESS=1")
        assert out["login"] == "authenticated" and out["state_ok"], {k: v for k, v in out.items() if k != "access"}
        assert out["redirect"] == "https://${adminHost}/account/oauth/callback", out["redirect"]
        assert out["token_status"] == 200 and out["access"], out["token_status"]
        access = out["access"]
        res = json.loads(mail.succeed(f"mailtest app-password '{access}'"))
        print(json.dumps(res, indent=1))
        created = res["methodResponses"][0][1]["created"]["a"]
        secret = created.get("secret") or created.get("password")
        assert secret, created
        r = json.loads(mail.succeed(f"mailtest imap owner@oriom.dev '{secret}'"))
        assert r["ok"], r
        r = json.loads(mail.succeed("mailtest imap owner@oriom.dev 'not-the-app-password'"))
        assert not r["ok"], r
        # Another host's redirect is refused for this client, and a client_id URL
        # (client metadata document) is still refused.
        for cid, redirect in [("oriom-mail-webui", "https://evil.example/account/oauth/callback"),
                              ("https://evil.example/oauth-client.json", "https://evil.example/account/oauth/callback")]:
            bad = admin_signin(cid, redirect)
            print(cid, bad)
            assert "token_status" not in bad, bad

    def fingerprint():
        return mail.succeed("openssl s_client -connect 127.0.0.1:465 </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256").strip()

    with subtest("certificate renewal: the restart that ACME's reload causes uses the new one"):
        before = fingerprint()
        want = mail.succeed("openssl x509 -in ${fixture}/tls-cert-b.pem -noout -fingerprint -sha256").strip()
        assert before != want
        mail.succeed("install -m 0400 ${fixture}/tls-cert-b.pem ${certDir}/cert.pem")
        mail.succeed("install -m 0400 ${fixture}/tls-key-b.pem ${certDir}/key.pem")
        # security.acme's reloadServices runs this.
        mail.succeed("systemctl try-reload-or-restart stalwart.service")
        mail.wait_for_unit("stalwart.service")
        mail.wait_for_open_port(465)
        after = fingerprint()
        assert after == want, (after, want)

    with subtest("provisioning again changes nothing"):
        since = mail.succeed("date +%s").strip()
        t0 = time.time()
        mail.succeed("systemctl restart stalwart.service")
        mail.wait_for_open_port(25)
        print(f"restart with provisioning: {time.time() - t0:.1f} s")
        last = mail.succeed(f"journalctl -u stalwart.service -o cat --since @{since}")
        print(last)
        assert "applying the configuration in recovery mode" in last and "first start" not in last, last
        assert "configuration applied" in last, last
        assert "created" not in last or "0 created" in last or "created\": 0" in last, last

    with subtest("export"):
        mail.succeed("systemctl start stalwart-export.service")
        mail.succeed("test -n \"$(ls -A /var/lib/stalwart-export/data)\"")
        mail.wait_for_unit("stalwart.service")
        mail.wait_for_open_port(25)

    with subtest("no configuration errors in the journal"):
        jlog = mail.succeed("journalctl -b -u stalwart.service -o cat")
        bad = [l for l in jlog.splitlines()
               if ("ERROR" in l or "error" in l.lower() and "build" in l.lower())
               and not any(k in l for k in ("dns", "DNS", "resolver", "Resolver", "spam-filter", "Connection refused", "connect"))]
        print("\n".join(bad))
        for word in ("Sieve", "sieve", "Dkim", "DKIM", "Certificate", "certificate", "registry"):
            assert not any(word in l for l in bad), (word, bad)
  '';
}
