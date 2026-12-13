# mail-migrate: moving the mail from Stalwart 0.15 to 1.x with vandelay, and back
# (README, "Stalwart 1.x").
#
#   nix build .#vmTests.mail-migrate -L
#
# Two VMs: `old` runs containers/mail as now (0.15), `new` runs it with
# version = "1". Checks:
# - vandelay reads the 0.15 account over JMAP into an archive and writes it into the
#   1.x account: the same mailboxes (Categories, Unregistered), messages (by
#   Message-ID), keywords ($seen, $flagged, $cat_*) and Sieve scripts (the active
#   `oriom` script that includes the global category script);
# - mail received by 1.x after the move is filed by the moved script;
# - a second export with --update-keywords adds only what changed since (flags set on
#   0.15 after the first copy, a message received in between);
# - back: the 1.x account copied into a fresh 0.15 account gives the same contents.
{ pkgs, lib, inputs, ... }:
let
  ownerPassword = "Owner-Passw0rd-2026!";
  # The account copied by oriom-mail-migrate: a password stored as a hash (as the
  # webadmin stores it) and TOTP, as on production.
  toolPassword = "Tool-Passw0rd-2026!";
  toolTotp = "JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP";

  fixture = pkgs.runCommand "mail-migrate-fixture"
    { nativeBuildInputs = [ pkgs.age pkgs.sops pkgs.openssl pkgs.libargon2 ]; } ''
    mkdir -p $out
    age-keygen -o $out/key.txt 2> /dev/null
    openssl genpkey -algorithm ed25519 -out ed.pem
    {
      echo "fallback-admin-hash: '$(openssl passwd -6 test-admin-password)'"
      echo "admin-password-hash: '$(printf %s test-recovery-password | argon2 "$(head -c 16 /dev/urandom | base64)" -id -t 3 -m 16 -p 1 -e)'"
      echo 'dkim-ed25519: |'; sed 's/^/  /' ed.pem
    } > plain.yaml
    sops --encrypt --age "$(age-keygen -y $out/key.txt)" \
      --input-type yaml --output-type yaml plain.yaml > $out/secrets.yaml
    openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=mail.oriom.dev \
      -addext subjectAltName=DNS:mail.oriom.dev \
      -keyout $out/tls-key.pem -out $out/tls-cert.pem 2> /dev/null
    openssl passwd -6 '${toolPassword}' | tr -d '
' > $out/tool-hash
  '';

  helper = pkgs.writeScriptBin "mig" ''
    #!${pkgs.python3}/bin/python3
    import base64, json, smtplib, sys, urllib.request

    def client(base, user, password):
        auth = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()
        def req(method, path, body=None, ctype="application/json"):
            data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
            r = urllib.request.Request(base + path, data=data, method=method)
            r.add_header("Authorization", auth)
            if data is not None:
                r.add_header("Content-Type", ctype)
            with urllib.request.urlopen(r, timeout=60) as resp:
                return json.loads(resp.read() or b"null")
        return req

    cmd = sys.argv[1]
    if cmd == "dump":
        # dump BASE USER PASSWORD: mailboxes, messages by Message-ID, Sieve scripts.
        req = client(*sys.argv[2:5])
        s = req("GET", "/jmap/session")
        acc = s["primaryAccounts"]["urn:ietf:params:jmap:mail"]
        def jmap(calls, using=("urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail")):
            return req("POST", "/jmap/", {"using": list(using), "methodCalls": calls})["methodResponses"]
        boxes = jmap([["Mailbox/get", {"accountId": acc, "properties": ["name", "parentId", "role"]}, "0"]])[0][1]["list"]
        byid = {b["id"]: b for b in boxes}
        def full(b):
            return (full(byid[b["parentId"]]) + "/" if b.get("parentId") else "") + b["name"]
        names = {b["id"]: full(b) for b in boxes}
        res = jmap([["Email/query", {"accountId": acc, "limit": 1000}, "q"],
                    ["Email/get", {"accountId": acc, "#ids": {"resultOf": "q", "name": "Email/query", "path": "/ids"},
                                   "properties": ["messageId", "mailboxIds", "keywords", "receivedAt"]}, "g"]])
        emails = {}
        for e in res[1][1]["list"]:
            emails[(e["messageId"] or ["?"])[0]] = {
                "mailboxes": sorted(names[m] for m in e["mailboxIds"]),
                # 1.x sets $hasattachment / $hasnoattachment itself; not copied data.
                "keywords": sorted(k for k in e["keywords"] if k not in ("$hasattachment", "$hasnoattachment")),
                "receivedAt": e["receivedAt"],
            }
        sieve = jmap([["SieveScript/get", {"accountId": acc}, "0"]],
                     using=("urn:ietf:params:jmap:core", "urn:ietf:params:jmap:sieve"))[0][1]["list"]
        print(json.dumps({
            "mailboxes": sorted(names.values()),
            "emails": emails,
            "sieve": sorted((x["name"], bool(x.get("isActive"))) for x in sieve),
        }, ensure_ascii=False, sort_keys=True))
    elif cmd == "flag":
        # flag BASE USER PASSWORD MESSAGE-ID KEYWORD
        req = client(*sys.argv[2:5])
        acc = req("GET", "/jmap/session")["primaryAccounts"]["urn:ietf:params:jmap:mail"]
        using = ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"]
        # By Message-ID in Python: a header filter depends on the search index (async).
        q = req("POST", "/jmap/", {"using": using, "methodCalls": [
            ["Email/query", {"accountId": acc, "limit": 1000}, "q"],
            ["Email/get", {"accountId": acc, "#ids": {"resultOf": "q", "name": "Email/query", "path": "/ids"},
                           "properties": ["messageId"]}, "g"]]})
        ids = [e["id"] for e in q["methodResponses"][1][1]["list"] if sys.argv[5] in (e["messageId"] or [])]
        assert len(ids) == 1, ids
        r = req("POST", "/jmap/", {"using": using, "methodCalls": [
            ["Email/set", {"accountId": acc, "update": {ids[0]: {f"keywords/{sys.argv[6]}": True}}}, "0"]]})
        assert ids[0] in r["methodResponses"][0][1]["updated"], r
    elif cmd == "send":
        # send HOST RCPT SUBJECT: a message from outside on port 25.
        host, rcpt, subject = sys.argv[2:5]
        s = smtplib.SMTP(host, 25, local_hostname="sender.example.com", timeout=60)
        s.sendmail("sender@example.com", [rcpt],
                   (f"From: Sender <sender@example.com>\r\nTo: <{rcpt}>\r\nSubject: {subject}\r\n"
                    f"Message-ID: <{subject}@example.com>\r\nDate: Thu, 10 Dec 2026 12:00:00 +0000\r\n"
                    f"\r\nHello {subject}\r\n").encode())
        s.quit()
        print("accepted")
  '';

  common = { lib, ... }: {
    imports = [
      ../hosts/common
      inputs.sops-nix.nixosModules.sops
      ../containers/mail
    ];
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    environment.systemPackages = [ helper pkgs.curl pkgs.jq pkgs.stalwart-vandelay ];
    networking.hosts."127.0.0.1" = [ "mail.oriom.dev" ];
    services.oriom-mail = {
      enable = true;
      directInbound = true;
      imap.enable = true;
      certificate = { cert = "${fixture}/tls-cert.pem"; key = "${fixture}/tls-key.pem"; };
      caddyLocalCerts = true;
      migration.enable = true;
      # A stand-in for the webmail: with it, 1.x registers the webmail's OAuth client,
      # which the sign-in check below uses.
      webmail.enable = true;
      webmail.package = pkgs.runCommand "webmail-stub" { } "mkdir -p $out; echo stub > $out/index.html; echo missing > $out/404.html";
    };
    system.activationScripts.mailTestAgeKey.text =
      "install -D -m 0400 ${fixture}/key.txt /var/lib/sops-test/key.txt";
    system.activationScripts.setupSecrets.deps = [ "mailTestAgeKey" ];
    sops.age.keyFile = "/var/lib/sops-test/key.txt";
    sops.age.sshKeyPaths = [ ];
    sops.gnupg.sshKeyPaths = [ ];
    sops.secrets = lib.listToAttrs (map (n: lib.nameValuePair "mail/${n}"
        { sopsFile = lib.mkForce "${fixture}/secrets.yaml"; key = n; }) [ "fallback-admin-hash" "admin-password-hash" "dkim-ed25519" ]);
    # The test network has no DNS.
    # 8099: the dump passed from old to new (test only).
    networking.firewall.allowedTCPPorts = [ 8190 8099 ];
  };
in
pkgs.testers.runNixOSTest {
  name = "mail-migrate";

  nodes.old = { lib, ... }: {
    imports = [ common ];
    services.oriom-mail.secrets = [ "fallback-admin-hash" "dkim-ed25519" ];
    services.stalwart.settings = {
      # Test only: JMAP for the other VM (vandelay on `new`), and no DNS lookups.
      server.listener.migrate = { bind = [ "[::]:8190" ]; protocol = "http"; };
      config.local-keys = [ "server.listener.migrate.*" "authentication.master.*" ];
      # Test only: to read an account that has TOTP (tool%master).
      authentication.master = { user = "master"; secret = "test-master"; };
      # vandelay follows the URLs of the JMAP session: this listener's own.
      http.url = lib.mkForce [
        { "if" = "listener == 'migrate'"; "then" = "'http://old:8190'"; }
        { "else" = "'https://mail.oriom.dev'"; }
      ];
      resolver = { type = "custom"; custom = [ "udp://127.0.0.1:53" ]; timeout = "1s"; attempts = 1; };
      auth.spf.verify.ehlo = "disable";
      auth.spf.verify.mail-from = "disable";
      auth.dkim.verify = "disable";
      auth.arc.verify = "disable";
      auth.dmarc.verify = "disable";
      auth.iprev.verify = "disable";
    };
  };

  nodes.new = { lib, ... }: {
    imports = [ common ];
    # vandelay follows the URLs of the JMAP session; through Caddy from 127.0.0.1 it
    # would get 400 (loopback X-Forwarded-For), so the session names port 8180.
    systemd.services.stalwart.environment.STALWART_PUBLIC_URL = lib.mkForce "http://127.0.0.1:8180/";
    services.oriom-mail = {
      version = "1";
      secrets = [ "admin-password-hash" "dkim-ed25519" ];
      v1.catchAllAddress = "owner@oriom.dev";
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
  };

  testScript = ''
    import json, time

    OLD = "http://old:8190"
    NEW = "http://127.0.0.1:8180"

    def dump(machine, base, user, password):
        return json.loads(machine.succeed(f"mig dump {base} {user} '{password}'"))

    def send(machine, rcpt, subject):
        time.sleep(0.4)
        assert machine.succeed(f"mig send 127.0.0.1 {rcpt} {subject}").strip() == "accepted"

    start_all()
    old.wait_for_unit("stalwart.service")
    old.wait_for_open_port(8190)
    new.wait_for_unit("stalwart.service", timeout=600)

    with subtest("0.15: an account with categories, mail and flags"):
        admin = "-u admin:test-admin-password -H 'Content-Type: application/json'"
        old.succeed(f"curl -sf {admin} -d '{{\"type\":\"domain\",\"name\":\"oriom.dev\"}}' http://127.0.0.1:8180/api/principal")
        old.succeed(f"curl -sf {admin} -d '" + json.dumps({
            "type": "individual", "name": "owner", "secrets": ["${ownerPassword}"],
            "emails": ["owner@oriom.dev", "@oriom.dev"], "roles": ["user"]}) + "' http://127.0.0.1:8180/api/principal")
        old.succeed("printf '${ownerPassword}\n' | ${pkgs.python3.interpreter} ${../lib/mail/jmap-setup.py} owner shop bank")
        send(old, "shop.amazon@oriom.dev", "m-registered")
        send(old, "bank.x@oriom.dev", "m-bank")
        send(old, "promo.x@oriom.dev", "m-unregistered")
        send(old, "weird_addr@oriom.dev", "m-nocategory")
        old.wait_until_succeeds("mig dump http://127.0.0.1:8180 owner '${ownerPassword}' | jq -e '.emails | length == 4'", timeout=60)
        old.succeed("mig flag http://127.0.0.1:8180 owner '${ownerPassword}' m-registered@example.com '$seen'")
        old.succeed("mig flag http://127.0.0.1:8180 owner '${ownerPassword}' m-bank@example.com '$flagged'")
        before = dump(old, "http://127.0.0.1:8180", "owner", "${ownerPassword}")
        print(json.dumps(before, indent=1, ensure_ascii=False))
        assert ("oriom", True) in [tuple(x) for x in before["sieve"]], before["sieve"]

    with subtest("1.x: the account, then vandelay import (0.15) and export (1.x)"):
        dom = json.loads(new.succeed(
            "STALWART_URL=http://127.0.0.1:8180 STALWART_USER=admin STALWART_PASSWORD=test-recovery-password "
            "stalwart-cli --no-color query Domain --json").splitlines()[0])
        new.succeed(
            "STALWART_URL=http://127.0.0.1:8180 STALWART_USER=admin STALWART_PASSWORD=test-recovery-password "
            "stalwart-cli --no-color create Account/User --json '" + json.dumps({
                "name": "owner", "domainId": dom["id"],
                "credentials": {"0": {"@type": "Password", "secret": "${ownerPassword}"}}}) + "'")
        out = new.succeed(f"VANDELAY_PASSWORD='${ownerPassword}' vandelay --color never import jmap --url {OLD} "
                          "--auth-basic owner --account-name owner /tmp/archive.sqlite 2>&1")
        print(out)
        out = new.succeed(f"VANDELAY_PASSWORD='${ownerPassword}' vandelay --color never export --url {NEW} "
                          "--auth-basic owner@oriom.dev --account-name owner@oriom.dev /tmp/archive.sqlite 2>&1")
        print(out)
        after = dump(new, NEW, "owner@oriom.dev", "${ownerPassword}")
        print(json.dumps(after, indent=1, ensure_ascii=False))
        assert after["mailboxes"] == before["mailboxes"], (after["mailboxes"], before["mailboxes"])
        for mid, e in before["emails"].items():
            assert mid in after["emails"], mid
            assert after["emails"][mid]["mailboxes"] == e["mailboxes"], (mid, after["emails"][mid], e)
            assert after["emails"][mid]["keywords"] == e["keywords"], (mid, after["emails"][mid], e)
        assert [tuple(x) for x in after["sieve"]] == [tuple(x) for x in before["sieve"]], (after["sieve"], before["sieve"])

    with subtest("1.x files new mail with the moved script"):
        send(new, "shop.new@oriom.dev", "m-after")
        new.wait_until_succeeds(f"mig dump {NEW} owner@oriom.dev '${ownerPassword}' | jq -e '.emails[\"m-after@example.com\"]'", timeout=60)
        got = dump(new, NEW, "owner@oriom.dev", "${ownerPassword}")["emails"]["m-after@example.com"]
        assert got["mailboxes"] == ["Categories/shop", "Inbox"], got

    with subtest("catch-up: --update-keywords brings later flags and mail"):
        send(old, "promo.y@oriom.dev", "m-late")
        old.wait_until_succeeds("mig dump http://127.0.0.1:8180 owner '${ownerPassword}' | jq -e '.emails[\"m-late@example.com\"]'", timeout=60)
        old.succeed("mig flag http://127.0.0.1:8180 owner '${ownerPassword}' m-unregistered@example.com '$seen'")
        new.succeed(f"VANDELAY_PASSWORD='${ownerPassword}' vandelay --color never import jmap --url {OLD} "
                    "--auth-basic owner --account-name owner /tmp/archive.sqlite 2>&1")
        out = new.succeed(f"VANDELAY_PASSWORD='${ownerPassword}' vandelay --color never export --update-keywords --url {NEW} "
                          "--auth-basic owner@oriom.dev --account-name owner@oriom.dev /tmp/archive.sqlite 2>&1")
        print(out)
        got = dump(new, NEW, "owner@oriom.dev", "${ownerPassword}")["emails"]
        assert got["m-late@example.com"]["mailboxes"] == ["Unregistered/promo"], got
        assert "$seen" in got["m-unregistered@example.com"]["keywords"], got
        # Nothing doubled, and mail received only by 1.x is kept.
        assert len(got) == 6, sorted(got)

    with subtest("back to 0.15: the 1.x account into a fresh 0.15 account"):
        old.succeed(f"curl -sf {admin} -d '" + json.dumps({
            "type": "individual", "name": "back", "secrets": ["${ownerPassword}"],
            "emails": ["back@oriom.dev"], "roles": ["user"]}) + "' http://127.0.0.1:8180/api/principal")
        new.succeed(f"VANDELAY_PASSWORD='${ownerPassword}' vandelay --color never import jmap --url {NEW} "
                    "--auth-basic owner@oriom.dev --account-name owner@oriom.dev /tmp/back.sqlite 2>&1")
        status, out = new.execute(f"VANDELAY_PASSWORD='${ownerPassword}' vandelay --color never export --url {OLD} "
                                  "--auth-basic back --account-name back /tmp/back.sqlite 2>&1")
        print(out)
        # The identity owner@oriom.dev is refused: `back` has another address (a test
        # account beside `owner`). Nothing else may be refused or fail.
        # Rows: Created Matched Refused Updated Destroyed Failed.
        rows = {l.split()[0]: [int(x) for x in l.split()[-6:]] for l in out.splitlines()
                if len(l.split()) >= 7 and all(x.isdigit() for x in l.split()[-6:])}
        assert status == 0 or (status == 5 and rows["Identities"][2] == 1
                               and rows["Total"][2] == 1 and rows["Total"][5] == 0), out
        src = dump(new, NEW, "owner@oriom.dev", "${ownerPassword}")
        dst = dump(old, "http://127.0.0.1:8180", "back", "${ownerPassword}")
        assert dst["mailboxes"] == src["mailboxes"], (dst["mailboxes"], src["mailboxes"])
        for mid, e in src["emails"].items():
            assert dst["emails"].get(mid, {}).get("mailboxes") == e["mailboxes"], (mid, dst["emails"].get(mid), e)
            assert dst["emails"][mid]["keywords"] == e["keywords"], (mid, dst["emails"][mid], e)
        print("SIEVE back:", dst["sieve"])

    with subtest("oriom-mail-migrate: dump -> archive (stage 3) -> accounts and export into 1.x (stage 4)"):
        admin = "-u admin:test-admin-password -H 'Content-Type: application/json'"
        tool_hash = open("${fixture}/tool-hash").read().strip()
        old.succeed(f"curl -sf {admin} -d '" + json.dumps({
            "type": "individual", "name": "tool",
            "secrets": [tool_hash, "otpauth://totp/oriom:tool@oriom.dev?secret=${toolTotp}&issuer=oriom"],
            "emails": ["tool@oriom.dev", "toolme@oriom.dev"], "roles": ["user"]}) + "' http://127.0.0.1:8180/api/principal")
        send(old, "tool@oriom.dev", "t-one")
        send(old, "toolme@oriom.dev", "t-two")
        old.wait_until_succeeds("mig dump http://127.0.0.1:8180 'tool%master' test-master | jq -e '.emails | length == 2'", timeout=60)
        # An account whose primary address (the first) is not its name: 1.x names the
        # account after the primary address and keeps the name as an alias.
        old.succeed(f"curl -sf {admin} -d '" + json.dumps({
            "type": "individual", "name": "pair",
            "emails": ["pairme@oriom.dev", "pair@oriom.dev"], "roles": ["user"]}) + "' http://127.0.0.1:8180/api/principal")
        send(old, "pairme@oriom.dev", "p-one")
        old.wait_until_succeeds("mig dump http://127.0.0.1:8180 'pair%master' test-master | jq -e '.emails | length == 1'", timeout=60)
        # Stage 3 on the 0.15 host: from stalwart-export's dump, 0.15 itself only read.
        old.succeed("systemctl start stalwart-export.service")
        out = old.succeed("oriom-mail-migrate archive 2>&1")
        print(out)
        assert "tool: archived" in out and "owner: archived" in out, out
        old.succeed("systemctl is-active stalwart.service")
        old.fail("ss -ltn | grep -q ':18180 '")
        old.succeed("test ! -e /var/lib/oriom-mail-migrate/scratch")
        print(old.succeed("oriom-mail-migrate inspect"))
        # Stage 4 on the 1.x host, from the dump taken at the switch.
        old.succeed("tar -C /var/lib/stalwart-export -czf /root/dump.tgz data")
        old.succeed("cd /root && (${pkgs.python3.interpreter} -m http.server 8099 >/dev/null 2>&1 &)")
        old.wait_for_open_port(8099)
        new.succeed("mkdir -p /root/switch && curl -sf http://old:8099/dump.tgz | tar -C /root/switch -xz")
        out = new.succeed("oriom-mail-migrate archive /root/switch/data 2>&1")
        print(out)
        out = new.succeed("oriom-mail-migrate accounts /root/switch/data 2>&1")
        print(out)
        assert "owner: already in 1.x" in out, out
        assert "tool: created (1 aliases, password copied, TOTP copied)" in out, out
        assert "pairme: created (1 aliases, password none, TOTP none)" in out, out
        out = new.succeed("oriom-mail-migrate export 2>&1")
        print(out)
        assert "tool: 1.x emails 2" in out, out
        assert "pairme: 1.x emails 1" in out, out
        # Again: nothing doubled.
        out = new.succeed("oriom-mail-migrate export 2>&1")
        assert "tool: 1.x emails 2" in out, out
        # Maintenance is over: normal listeners again, no one-time credential left.
        assert "1.x: maintenance" in out and "1.x: back to normal operation" in out, out
        new.succeed("test ! -e /run/credstore/oriom-mail-maintenance")
        new.wait_for_open_port(25)
        new.fail("ss -ltn | grep -q ':18181 '")
        # The copied password and TOTP: the webmail's sign-in asks for the code, then
        # accepts it. Basic logins (IMAP, JMAP) are refused while TOTP is set.
        r = json.loads(new.succeed("${pkgs.python3.interpreter} ${./stalwart1-signin.py} http://127.0.0.1:8180 oriom-webmail "
                                   "https://mail.oriom.dev/ tool@oriom.dev '${toolPassword}' ${toolTotp}").strip().splitlines()[-1])
        print(r)
        assert r["first"] == "mfaRequired" and r["login"] == "authenticated" and r["username"] == "tool@oriom.dev", r
        new.fail("curl -sf -u 'tool@oriom.dev:${toolPassword}' http://127.0.0.1:8180/jmap/session")
        # The alias from 0.15 receives mail in 1.x.
        send(new, "toolme@oriom.dev", "t-three")
        # The 0.15 name is an alias of the account (not the catch-all's owner).
        send(new, "pair@oriom.dev", "p-two")
        # Delivered in normal operation (check runs in maintenance, where the queue stops).
        new.wait_until_succeeds("q=$(STALWART_URL=http://127.0.0.1:8180 STALWART_USER=admin STALWART_PASSWORD=test-recovery-password "
                                "stalwart-cli --no-color query QueuedMessage --json) && [ -z \"$q\" ]", timeout=300)
        out = new.succeed("oriom-mail-migrate check 2>&1")
        print(out)
        assert "tool: 1.x emails 3" in out, out
        assert "pairme: 1.x emails 2" in out, out

    with subtest("swap an account's name and its alias in one update (README, primary address)"):
        cli = ("STALWART_URL=http://127.0.0.1:8180 STALWART_USER=admin STALWART_PASSWORD=test-recovery-password "
               "stalwart-cli --no-color")
        out = new.succeed(f"{cli} query Account --json")
        print(out)
        ids = [json.loads(line)["id"] for line in out.splitlines() if line.strip()]
        accounts = [json.loads(new.succeed(f"{cli} get Account {i} --json")) for i in ids]
        tool = next(a for a in accounts if a.get("name") == "tool")
        print(tool)
        dom = next(v["domainId"] for v in tool["aliases"].values() if v["name"] == "toolme")
        new.succeed(f"{cli} update Account {tool['id']} --json '" + json.dumps({
            "name": "toolme",
            "aliases": {"0": {"name": "tool", "domainId": dom, "enable": True}}}) + "'")
        got = json.loads(new.succeed(f"{cli} get Account {tool['id']} --json"))
        print(got)
        assert got["name"] == "toolme" and [v["name"] for v in got["aliases"].values()] == ["tool"], got
        # Both addresses still reach the same account.
        send(new, "tool@oriom.dev", "t-four")
        send(new, "toolme@oriom.dev", "t-five")
        new.wait_until_succeeds("q=$(STALWART_URL=http://127.0.0.1:8180 STALWART_USER=admin STALWART_PASSWORD=test-recovery-password "
                                "stalwart-cli --no-color query QueuedMessage --json) && [ -z \"$q\" ]", timeout=300)
        out = new.succeed("oriom-mail-migrate check 2>&1")
        print(out)
        assert "tool: 1.x emails 5" in out, out
  '';
}
