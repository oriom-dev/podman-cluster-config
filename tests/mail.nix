# mail: the real containers/mail module (Stalwart) at stage 1.5, behind Caddy.
#
#   nix build .#vmTests.mail -L
#
# One VM without Internet. Secrets (admin password, DKIM keys) come from a sops file
# encrypted at build time with a throwaway age key; the certificate is self-signed
# (no ACME) and Caddy uses its internal CA. Checks:
# - only JMAP is reachable through Caddy; management stays on 127.0.0.1:8180;
# - port 25 accepts only the secret address at in.oriom.dev, and only from the
#   allowed source addresses; oriom.dev recipients, other in.oriom.dev addresses
#   and other domains (relay) are refused without authentication;
# - port 465 refuses unauthenticated senders, and an authenticated account cannot
#   use another address in MAIL FROM or in the From header;
# - the ingest and category Sieve scripts: registered category -> Inbox and
#   Categories/<cat> (one message, two mailboxes), unregistered -> 未登録, forged
#   X-Oriom-Envelope-To / X-Oriom-Original-To handled (spam -> Junk is not
#   checked: no spam rules without Internet);
# - an authenticated submission on 465 to oriom.dev is queued for its MX, not
#   delivered locally;
# - stalwart-export.service writes a dump and starts Stalwart again;
# - no configuration errors in the log (Sieve, DKIM keys, certificate).
{ pkgs, lib, inputs, ... }:
let
  ingest = "k7test0ingest0address0q2@in.oriom.dev";

  # Throwaway keys and values. Never used outside this test.
  fixture = pkgs.runCommand "mail-test-fixture"
    { nativeBuildInputs = [ pkgs.age pkgs.sops pkgs.openssl ]; } ''
    mkdir -p $out
    age-keygen -o $out/key.txt 2> /dev/null
    # The same commands the README gives the owner.
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out rsa.pem 2> /dev/null
    openssl genpkey -algorithm ed25519 -out ed.pem
    {
      # As the README asks: a SHA-512 crypt hash, not the password.
      echo "mail-admin-secret: '$(openssl passwd -6 test-admin-password)'"
      echo 'mail-dkim-rsa: |'; sed 's/^/  /' rsa.pem
      echo 'mail-dkim-ed25519: |'; sed 's/^/  /' ed.pem
    } > plain.yaml
    sops --encrypt --age "$(age-keygen -y $out/key.txt)" \
      --input-type yaml --output-type yaml plain.yaml > $out/secrets.yaml
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=mail.oriom.dev \
      -addext subjectAltName=DNS:mail.oriom.dev \
      -keyout $out/tls-key.pem -out $out/tls-cert.pem 2> /dev/null
  '';

  # JMAP and SMTP helper run inside the VM (Python standard library only).
  helper = pkgs.writeScriptBin "mailtest" ''
    #!${pkgs.python3}/bin/python3
    import base64, json, os, smtplib, ssl, sys, urllib.request

    BASE = "http://127.0.0.1:8180"

    def req(method, path, body=None, user="owner", password="owner-password", ctype="application/json"):
        data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
        r = urllib.request.Request(BASE + path, data=data, method=method)
        r.add_header("Authorization", "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode())
        if data is not None:
            r.add_header("Content-Type", ctype)
        with urllib.request.urlopen(r) as resp:
            return json.loads(resp.read() or b"null")

    def admin(method, path, body=None):
        return req(method, path, body, "admin", "test-admin-password")

    def session():
        return req("GET", "/.well-known/jmap")

    def account():
        return session()["primaryAccounts"]["urn:ietf:params:jmap:mail"]

    def jmap(calls, using=("urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail")):
        return req("POST", "/jmap/", {"using": list(using), "methodCalls": calls})["methodResponses"]

    def mailboxes():
        acc = account()
        res = jmap([["Mailbox/get", {"accountId": acc, "properties": ["name", "parentId", "role"]}, "0"]])
        boxes = res[0][1]["list"]
        byid = {b["id"]: b for b in boxes}
        def full(b):
            return (full(byid[b["parentId"]]) + "/" if b.get("parentId") else "") + b["name"]
        return {b["id"]: full(b) for b in boxes}

    cmd = sys.argv[1]
    if cmd == "setup":
        for d in ["oriom.dev", "in.oriom.dev"]:
            admin("POST", "/api/principal", {"type": "domain", "name": d})
        admin("POST", "/api/principal", {
            "type": "individual", "name": "owner", "secrets": ["owner-password"],
            "emails": ["owner@oriom.dev", "${ingest}"], "roles": ["user"]})
    elif cmd == "activate-sieve":
        acc = account()
        script = b'require ["include"];\r\ninclude :global "oriom-categories";\r\n'
        up = req("POST", f"/jmap/upload/{acc}/", script, ctype="application/sieve")
        res = jmap([["SieveScript/set", {"accountId": acc,
                      "create": {"s": {"name": "oriom", "blobId": up["blobId"]}},
                      "onSuccessActivateScript": "#s"}, "0"]],
                   using=("urn:ietf:params:jmap:core", "urn:ietf:params:jmap:sieve"))
        print(json.dumps(res))
        assert "s" in res[0][1].get("created", {}), res
    elif cmd == "mkdir":
        acc = account()
        parent = None
        for part in sys.argv[2].split("/"):
            existing = {v: k for k, v in mailboxes().items()}
            name_full = ([mailboxes()[parent]] if parent else []) + [part]
            full = "/".join(name_full)
            if full in existing:
                parent = existing[full]
                continue
            res = jmap([["Mailbox/set", {"accountId": acc, "create": {"m": {"name": part, "parentId": parent}}}, "0"]])
            parent = res[0][1]["created"]["m"]["id"]
    elif cmd == "list":
        acc = account()
        names = mailboxes()
        res = jmap([
            ["Email/query", {"accountId": acc}, "q"],
            ["Email/get", {"accountId": acc, "#ids": {"resultOf": "q", "name": "Email/query", "path": "/ids"},
                           "properties": ["subject", "mailboxIds", "keywords",
                                          "header:X-Oriom-Original-To:asText:all",
                                          "header:X-Oriom-Category:asText:all",
                                          "header:Delivered-To:asText:all"]}, "g"]])
        out = {}
        for e in res[1][1]["list"]:
            out[e["subject"]] = {
                "mailboxes": sorted(names[m] for m in e["mailboxIds"]),
                "keywords": sorted(e["keywords"]),
                "original": e["header:X-Oriom-Original-To:asText:all"],
                "category": e["header:X-Oriom-Category:asText:all"],
                "delivered": e["header:Delivered-To:asText:all"],
            }
        print(json.dumps(out, ensure_ascii=False))
    elif cmd == "send":
        # send PORT RCPT SUBJECT [HEADER: VALUE ...]; prints the SMTP outcome.
        # Environment: MAILTEST_SOURCE (25: connect from and to this address),
        # MAILTEST_HOST (address to connect to, default 127.0.0.1),
        # MAILTEST_NOAUTH=1 (465 without login), MAILTEST_FROM (465: MAIL FROM and
        # From), MAILTEST_HEADER_FROM (465: From header only).
        port, rcpt, subject = int(sys.argv[2]), sys.argv[3], sys.argv[4]
        # A "Body: ..." argument goes into the body (GTUBE is looked for there).
        extra = "".join(h + "\r\n" for h in sys.argv[5:] if not h.startswith("Body: "))
        text = "".join(h[6:] + "\r\n" for h in sys.argv[5:] if h.startswith("Body: "))
        body = (f"From: Sender <sender@example.com>\r\nTo: <{rcpt}>\r\nSubject: {subject}\r\n"
                f"Message-ID: <{subject}@example.com>\r\nDate: Thu, 10 Dec 2026 12:00:00 +0000\r\n"
                f"{extra}\r\nHello {subject}\r\n{text}")
        try:
            if port == 465:
                ctx = ssl.create_default_context()
                ctx.check_hostname = False
                ctx.verify_mode = ssl.CERT_NONE
                s = smtplib.SMTP_SSL(os.environ.get("MAILTEST_HOST", "127.0.0.1"), 465, context=ctx, timeout=60)
                if not os.environ.get("MAILTEST_NOAUTH"):
                    s.login("owner", "owner-password")
                sender = os.environ.get("MAILTEST_FROM", "owner@oriom.dev")
                hfrom = os.environ.get("MAILTEST_HEADER_FROM", f"Owner <{sender}>")
                body = body.replace("Sender <sender@example.com>", hfrom)
            else:
                src = os.environ.get("MAILTEST_SOURCE")
                s = smtplib.SMTP(src or os.environ.get("MAILTEST_HOST", "127.0.0.1"), 25, local_hostname="sender.example.com",
                                 timeout=60, source_address=(src, 0) if src else None)
                sender = "sender@example.com"
            s.sendmail(sender, [rcpt], body.encode())
            s.quit()
            print("accepted")
        except smtplib.SMTPRecipientsRefused as e:
            print("refused", list(e.recipients.values())[0][0])
        except smtplib.SMTPSenderRefused as e:
            print("sender-refused", e.smtp_code)
        except smtplib.SMTPDataError as e:
            print("data-refused", e.smtp_code)
        except smtplib.SMTPResponseException as e:
            print("error", e.smtp_code)
    elif cmd == "queue":
        print(json.dumps(admin("GET", "/api/queue/messages?values=1")))
  '';

  caddyCurl = "curl -sk --resolve mail.oriom.dev:443:127.0.0.1";
in
pkgs.testers.runNixOSTest {
  name = "mail";

  nodes.mail = { lib, ... }: {
    imports = [
      ../hosts/common
      inputs.sops-nix.nixosModules.sops
      ../containers/mail
    ];
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    environment.systemPackages = [ helper pkgs.curl ];

    services.oriom-mail = {
      enable = true;
      secrets = [ "mail-admin-secret" "mail-dkim-rsa" "mail-dkim-ed25519" ];
      certificate = {
        cert = "${fixture}/tls-cert.pem";
        key = "${fixture}/tls-key.pem";
      };
      caddyLocalCerts = true;
      # The test client connects from 127.0.0.1; eth1's address stands for a
      # stranger who knows the secret address.
      ingestSourcePrefixes = [ "127." "::1" ];
      sourceAddresses = { ipv4 = "127.0.0.1"; ipv6 = "::1"; };
      outboundIPv6 = true;
    };

    # No Internet in the VM: every DNS lookup (SPF, DKIM, DMARC, iprev, DNSBL) would
    # wait for its timeout and the SMTP client would give up first. Turn the sender
    # checks off and make the remaining lookups (spam filter) fail fast. These
    # overrides are test-only; production keeps Stalwart's defaults.
    services.stalwart.settings = {
      resolver = { type = "custom"; custom = [ "udp://127.0.0.1:53" ]; timeout = "1s"; attempts = 1; };
      auth.spf.verify.ehlo = "disable";
      auth.spf.verify.mail-from = "disable";
      auth.dkim.verify = "disable";
      auth.arc.verify = "disable";
      auth.dmarc.verify = "disable";
      auth.iprev.verify = "disable";
    };

    services.caddy.enable = true;
    services.caddy.globalConfig = ''
      local_certs
      skip_install_trust
    '';

    # sops-nix refuses a key file in the Nix store; copy it out before it runs.
    system.activationScripts.mailTestAgeKey.text =
      "install -D -m 0400 ${fixture}/key.txt /var/lib/sops-test/key.txt";
    system.activationScripts.setupSecrets.deps = [ "mailTestAgeKey" ];
    sops.age.keyFile = "/var/lib/sops-test/key.txt";
    sops.age.sshKeyPaths = [ ];
    sops.gnupg.sshKeyPaths = [ ];
    sops.secrets = lib.genAttrs [ "mail-admin-secret" "mail-dkim-rsa" "mail-dkim-ed25519" ]
      (_: { sopsFile = lib.mkForce "${fixture}/secrets.yaml"; });
  };

  testScript = ''
    import json
    start_all()
    mail.wait_for_unit("stalwart.service")
    mail.wait_for_unit("caddy.service")
    for port in [25, 465, 8180, 443]:
        mail.wait_for_open_port(port)

    with subtest("listeners: 8180 on loopback only, SMTP on all addresses"):
        ss = mail.succeed("ss -ltnH")
        print(ss)
        assert "127.0.0.1:8180" in ss
        assert "0.0.0.0:8180" not in ss and "[::]:8180" not in ss and "*:8180" not in ss
        # SMTP on IPv6 (and IPv4 through the same dual-stack sockets).
        # Dual-stack sockets show as *:25 (or [::]:25 with v6only).
        for port in ("25", "465"):
            assert f"*:{port} " in ss or f"[::]:{port} " in ss, ss

    with subtest("accounts and the category script"):
        mail.succeed("mailtest setup")
        mail.succeed("mailtest activate-sieve")
        mail.succeed("mailtest mkdir Categories/shop")

    with subtest("Caddy publishes JMAP only"):
        print(mail.wait_until_succeeds("${caddyCurl} -o /dev/null -w '%{http_code} %{redirect_url}' https://mail.oriom.dev/.well-known/jmap", timeout=60))
        s = json.loads(mail.succeed("${caddyCurl} -L -u owner:owner-password https://mail.oriom.dev/.well-known/jmap"))
        assert s["apiUrl"].startswith("https://mail.oriom.dev/"), s["apiUrl"]
        for path in ["/api/principal", "/login", "/", "/manage"]:
            code = mail.succeed(f"${caddyCurl} -o /dev/null -w '%{{http_code}}' -u admin:test-admin-password https://mail.oriom.dev{path}").strip()
            assert code == "404", (path, code)

    with subtest("port 25 (stage 1.5): only the secret in.oriom.dev address"):
        out = mail.succeed("mailtest send 25 other@in.oriom.dev refused-in")
        assert out.startswith("refused 5"), out
        out = mail.succeed("mailtest send 25 shop.amazon@oriom.dev refused-direct")
        assert out.startswith("refused 5"), out

    with subtest("port 25: no relay, secret address only from allowed sources"):
        out = mail.succeed("mailtest send 25 someone@example.net relay")
        assert out.startswith("refused 5"), out
        ip = mail.succeed("ip -4 -o addr show dev eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        out = mail.succeed(f"MAILTEST_SOURCE={ip} mailtest send 25 ${ingest} wrong-source")
        assert out.startswith("refused 5"), out

    with subtest("IPv6: port 25 and 465 over ::1"):
        out = mail.succeed("MAILTEST_HOST=::1 mailtest send 25 ${ingest} ipv6-in 'X-Oriom-Envelope-To: shop.v6@oriom.dev'")
        assert out.strip() == "accepted", out
        out = mail.succeed("MAILTEST_HOST=::1 mailtest send 25 shop.v6@oriom.dev ipv6-refused")
        assert out.startswith("refused 5"), out
        import time
        time.sleep(1.5)
        out = mail.succeed("MAILTEST_HOST=::1 mailtest send 465 someone@example.net ipv6-submit")
        assert out.strip() == "accepted", out

    with subtest("port 465: authentication required, own sender only"):
        # One connection per second or so: Stalwart's inbound "ip" limit is 5/s.
        import time
        def send465(env, subject):
            time.sleep(1.5)
            return mail.succeed(f"{env} mailtest send 465 someone@example.net {subject}")
        out = send465("MAILTEST_NOAUTH=1", "noauth")
        assert out.split()[0] in ("sender-refused", "refused", "error") and out.split()[1].startswith("5"), out
        for other in ["other@oriom.dev", "x@example.com"]:
            out = send465(f"MAILTEST_FROM={other}", "spoof-env")
            assert out.startswith("sender-refused 5"), (other, out)
        for hdr in ["Bank <x@example.com>", "Other <other@oriom.dev>",
                    "Owner <owner@oriom.dev>, Bank <x@example.com>"]:
            out = send465(f"MAILTEST_HEADER_FROM='{hdr}'", "spoof-hdr")
            assert out.startswith("data-refused 5"), (hdr, out)

    with subtest("delivery through the Worker path"):
        cases = [
            ("registered", "X-Oriom-Envelope-To: shop.amazon@oriom.dev"),
            ("plus", "X-Oriom-Envelope-To: Shop+news@oriom.dev"),
            ("unregistered", "X-Oriom-Envelope-To: news.example@oriom.dev"),
            ("hyphen", "X-Oriom-Envelope-To: my-shop.amazon@oriom.dev"),
            ("forged-two", "X-Oriom-Envelope-To: shop.evil@oriom.dev' 'X-Oriom-Envelope-To: news.x@oriom.dev"),
            ("forged-orig", "X-Oriom-Original-To: shop.bank@oriom.dev' 'X-Oriom-Category: shop' 'X-Oriom-Envelope-To: news.x@oriom.dev"),
            ("none", "X-Other: 1"),
        ]
        for subject, headers in cases:
            out = mail.succeed(f"mailtest send 25 ${ingest} {subject} '{headers}'")
            assert out.strip() == "accepted", (subject, out)
        gtube = "XJS*C4JDBQADN1.NSBN3*2IDNEN*GTUBE-STANDARD-ANTI-UBE-TEST-EMAIL*C.34X"
        mail.succeed(f"mailtest send 25 ${ingest} gtube 'X-Oriom-Envelope-To: shop.spam@oriom.dev' 'Body: {gtube}'")

        def listing():
            return json.loads(mail.succeed("mailtest list"))
        mail.wait_until_succeeds("mailtest list | grep -q gtube", timeout=120)
        got = listing()
        print(json.dumps(got, ensure_ascii=False, indent=1))

        r = got["registered"]
        assert r["mailboxes"] == ["Categories/shop", "Inbox"], r
        assert r["original"] == ["shop.amazon@oriom.dev"] and r["category"] == ["shop"], r
        assert "$cat_shop" in r["keywords"], r
        assert r["delivered"] == ["${ingest}"], r

        p = got["plus"]
        assert p["mailboxes"] == ["Categories/shop", "Inbox"] and p["original"] == ["shop+news@oriom.dev"], p

        u = got["unregistered"]
        assert u["mailboxes"] == ["未登録"] and u["category"] == ["news"] and "$cat_news" in u["keywords"], u

        h = got["hyphen"]
        assert h["mailboxes"] == ["未登録"] and h["original"] == ["my-shop.amazon@oriom.dev"] and not h["category"], h

        f2 = got["forged-two"]
        assert f2["mailboxes"] == ["未登録"] and not f2["original"] and not f2["category"], f2

        fo = got["forged-orig"]
        assert fo["original"] == ["news.x@oriom.dev"] and fo["category"] == ["news"], fo
        assert fo["mailboxes"] == ["未登録"], fo

        n = got["none"]
        assert n["mailboxes"] == ["未登録"] and not n["original"], n

        # Spam -> Junk is not asserted: Stalwart downloads its spam-filter rules
        # (GTUBE included) from GitHub at start, which fails without Internet
        # ("Resource error"), so nothing is scored as spam in this VM.
        print("gtube (not asserted, no spam rules offline):", got["gtube"])

    with subtest("authenticated submission to oriom.dev goes to the MX queue"):
        out = mail.succeed("mailtest send 465 shop.amazon@oriom.dev outgoing-local")
        assert out.strip() == "accepted", out
        out = mail.succeed("mailtest send 465 someone@example.net outgoing-remote")
        assert out.strip() == "accepted", out
        q = mail.succeed("mailtest queue")
        print(q)
        assert "shop.amazon@oriom.dev" in q and "someone@example.net" in q, q
        cfgfile = mail.succeed("systemctl cat stalwart.service | grep -o '/nix/store/[^ ]*stalwart.toml' | head -1").strip()
        conf = mail.succeed(f"cat {cfgfile}")
        assert 'ip-lookup = "ipv6_then_ipv4"' in conf and '"::1"' in conf, conf
        assert "outgoing-local" not in json.dumps(json.loads(mail.succeed("mailtest list")))

    with subtest("export for restic"):
        mail.succeed("systemctl start stalwart-export.service")
        mail.succeed("test -n \"$(ls -A /var/lib/stalwart-export/data)\"")
        mail.wait_for_unit("stalwart.service")
        mail.wait_for_open_port(25)

    with subtest("no configuration errors"):
        # Errors that only come from the missing Internet in the VM are skipped:
        # the pyzor host lookup and the ASN/Geo and spam-rule downloads.
        offline = ["failed to lookup address", "Failed to download", "Failed to fetch"]
        bad = []
        for line in mail.succeed("journalctl -u stalwart.service -o json --no-pager").splitlines():
            e = json.loads(line)
            msg, details = str(e.get("MESSAGE", "")), str(e.get("DETAILS", ""))
            if any(k in msg for k in ["build error", "Build error", "parse error", "Parse error", "Failed to compile"]) \
                    and not any(k in details for k in offline):
                bad.append(f"{msg}: {details}")
        print("\n".join(bad))
        assert not bad, bad
  '';
}
