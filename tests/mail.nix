# mail: the real containers/mail module (Stalwart) at stage 2 (the MX of oriom.dev
# points here), behind Caddy, with the Gmail copy on.
#
#   nix build .#vmTests.mail -L
#
# One VM without Internet. Secrets (admin password, DKIM keys) come from a sops file
# encrypted at build time with a throwaway age key; the certificate is self-signed
# (no ACME) and Caddy uses its internal CA. Checks:
# - only JMAP, the webmail and its two sign-in endpoints (POST /api/oauth, POST
#   /auth/token) are reachable through Caddy; management stays on 127.0.0.1:8180;
# - the webmail: static files with the CSP and other headers, the meta CSP with
#   script hashes, config.json, immutable /_next/static, a 404 page; sign-in as the
#   browser does it (password -> code -> token, refresh, Bearer JMAP); downloads
#   sandboxed by CSP; registering a category with the webmail's JMAP calls;
# - port 25 refuses oriom.dev before the domain exists in Stalwart; afterwards it
#   accepts any oriom.dev address (catch-all) from any source, over IPv4 and IPv6,
#   and refuses other domains (relay) and the old in.oriom.dev address;
# - messages over the size limit are refused with a 5xx;
# - port 465 refuses unauthenticated senders, and an authenticated account cannot
#   use another address in MAIL FROM or in the From header;
# - the ingest and category Sieve scripts work from the envelope recipient:
#   registered category -> Inbox and Categories/<cat> (one message, two mailboxes),
#   unregistered -> Unregistered/<cat>, no category -> Unregistered, forged
#   X-Oriom-* headers removed or ignored, several recipients -> Unregistered (spam ->
#   Junk is not checked: no spam rules without Internet);
# - jmap-setup.py moves an old "未登録" mailbox to "Unregistered": renamed when
#   Unregistered is missing, merged (messages and keywords kept) when it exists;
# - the Gmail copy: each received message is queued for the copy-to address
#   with the account's address as envelope sender; the address is not in the
#   configuration file in the Nix store;
# - a DMARC aggregate report to postmaster@oriom.dev is parsed (management API) and
#   still delivered to the mailbox;
# - an authenticated submission on 465 to oriom.dev is delivered locally;
# - adminTailnet: the sidecar container starts with its secret and reaches Stalwart's
#   admin listener (127.0.0.1:8181, loopback only); URLs in responses follow the
#   listener (tailnet name on 8181, mail.oriom.dev on 8180). tailscaled itself cannot
#   run offline: a stand-in image takes the sidecar's place;
# - IMAP: 993 only (no 143), implicit TLS 1.3 only (1.2 refused) over IPv4 and IPv6;
#   no ban for failed logins (120 failures from one address, then a correct login
#   works), and failed logins are in the journal; the firewall's connection limits
#   are in place for 25, 465 and 993;
# - the webmail's config.json names Stalwart's authserv-id;
# - gmail-import.py against a fake Gmail (another Stalwart account over IMAP 993):
#   dry-run counts, Cloudflare-forwarded mail only, gmailCopy copies, mail already
#   here and mail after --until skipped, filed like received mail (Categories,
#   Unregistered, Junk) with its date and flags; a second run imports nothing; --undo;
# - stalwart-export.service writes a dump and starts Stalwart again;
# - no configuration errors in the log (Sieve, DKIM keys, certificate).
{ pkgs, lib, inputs, ... }:
let
  copyTo = "copy.test@gmail.example";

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
      echo "fallback-admin-hash: '$(openssl passwd -6 test-admin-password)'"
      echo 'dkim-rsa: |'; sed 's/^/  /' rsa.pem
      echo 'dkim-ed25519: |'; sed 's/^/  /' ed.pem
      # A block scalar on purpose: the value ends with a newline.
      echo 'copy-to: |'; echo '  ${copyTo}'
      # The bare key, as the owner stored it (TS_AUTHKEY=... works too).
      echo 'tailscale-authkey: tskey-auth-test-not-real'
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
        admin("POST", "/api/principal", {"type": "domain", "name": "oriom.dev"})
        # "@oriom.dev" is the catch-all alias (README).
        admin("POST", "/api/principal", {
            "type": "individual", "name": "owner", "secrets": ["owner-password"],
            "emails": ["owner@oriom.dev", "@oriom.dev"], "roles": ["user"]})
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
    elif cmd == "move":
        # move SUBJECT MAILBOX: put one message into that mailbox only.
        acc = account()
        ids = {v: k for k, v in mailboxes().items()}
        q = jmap([["Email/query", {"accountId": acc}, "q"],
                  ["Email/get", {"accountId": acc, "#ids": {"resultOf": "q", "name": "Email/query", "path": "/ids"},
                                 "properties": ["subject"]}, "g"]])
        eid = [e["id"] for e in q[1][1]["list"] if e["subject"] == sys.argv[2]][0]
        res = jmap([["Email/set", {"accountId": acc, "update": {eid: {"mailboxIds": {ids[sys.argv[3]]: True}}}}, "0"]])
        assert eid in res[0][1].get("updated", {}), res
    elif cmd == "list":
        acc = account()
        names = mailboxes()
        res = jmap([
            ["Email/query", {"accountId": acc}, "q"],
            ["Email/get", {"accountId": acc, "#ids": {"resultOf": "q", "name": "Email/query", "path": "/ids"},
                           "properties": ["subject", "mailboxIds", "keywords",
                                          "header:X-Oriom-Original-To:asText:all",
                                          "header:X-Oriom-Category:asText:all",
                                          "header:X-Oriom-Envelope-To:asText:all",
                                          "header:Delivered-To:asText:all", "receivedAt"]}, "g"]])
        out = {}
        for e in res[1][1]["list"]:
            out[e["subject"]] = {
                "mailboxes": sorted(names[m] for m in e["mailboxIds"]),
                "keywords": sorted(e["keywords"]),
                "original": e["header:X-Oriom-Original-To:asText:all"],
                "category": e["header:X-Oriom-Category:asText:all"],
                "envto": e["header:X-Oriom-Envelope-To:asText:all"],
                "delivered": e["header:Delivered-To:asText:all"],
                "receivedAt": e["receivedAt"],
            }
        print(json.dumps(out, ensure_ascii=False))
    elif cmd == "send":
        # send PORT RCPT[,RCPT] SUBJECT [HEADER: VALUE ...]; prints the SMTP outcome.
        # Environment: MAILTEST_SOURCE (25: connect from and to this address),
        # MAILTEST_HOST (address to connect to, default 127.0.0.1),
        # MAILTEST_NOAUTH=1 (465 without login), MAILTEST_FROM (465: MAIL FROM and
        # From), MAILTEST_HEADER_FROM (465: From header only), MAILTEST_PAD (bytes
        # of filler in the body).
        port, rcpts, subject = int(sys.argv[2]), sys.argv[3].split(","), sys.argv[4]
        rcpt = rcpts[0]
        # A "Body: ..." argument goes into the body (GTUBE is looked for there).
        extra = "".join(h + "\r\n" for h in sys.argv[5:] if not h.startswith("Body: "))
        text = "".join(h[6:] + "\r\n" for h in sys.argv[5:] if h.startswith("Body: "))
        body = (f"From: Sender <sender@example.com>\r\nTo: <{rcpt}>\r\nSubject: {subject}\r\n"
                f"Message-ID: <{subject}@example.com>\r\nDate: Thu, 10 Dec 2026 12:00:00 +0000\r\n"
                f"{extra}\r\nHello {subject}\r\n{text}")
        pad = int(os.environ.get("MAILTEST_PAD", "0"))
        body += ("x" * 998 + "\r\n") * (pad // 1000)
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
            s.sendmail(sender, rcpts, body.encode())
            s.quit()
            print("accepted")
        except smtplib.SMTPRecipientsRefused as e:
            code, msg = list(e.recipients.values())[0]
            print("refused", code, msg.decode(errors="replace"))
        except smtplib.SMTPSenderRefused as e:
            print("sender-refused", e.smtp_code)
        except smtplib.SMTPDataError as e:
            print("data-refused", e.smtp_code)
        except smtplib.SMTPResponseException as e:
            print("error", e.smtp_code)
    elif cmd == "report":
        # A DMARC aggregate report to postmaster@oriom.dev on port 25.
        from email.message import EmailMessage
        xml = ("<?xml version=\"1.0\"?><feedback><report_metadata><org_name>example.net</org_name>"
               "<email>noreply-dmarc@example.net</email><report_id>vmtest-1</report_id>"
               "<date_range><begin>1765324800</begin><end>1765411199</end></date_range></report_metadata>"
               "<policy_published><domain>oriom.dev</domain><adkim>r</adkim><aspf>r</aspf><p>none</p>"
               "<sp>none</sp><pct>100</pct></policy_published><record><row><source_ip>133.18.180.180</source_ip>"
               "<count>1</count><policy_evaluated><disposition>none</disposition><dkim>pass</dkim>"
               "<spf>pass</spf></policy_evaluated></row><identifiers><header_from>oriom.dev</header_from>"
               "</identifiers><auth_results><dkim><domain>oriom.dev</domain><result>pass</result></dkim>"
               "<spf><domain>oriom.dev</domain><result>pass</result></spf></auth_results></record></feedback>")
        m = EmailMessage()
        m["From"] = "noreply-dmarc@example.net"
        m["To"] = "postmaster@oriom.dev"
        m["Subject"] = "dmarc-report"
        m["Message-ID"] = "<dmarc-report@example.net>"
        m.set_content("DMARC aggregate report")
        m.add_attachment(xml.encode(), maintype="application", subtype="xml",
                         filename="example.net!oriom.dev!1765324800!1765411199.xml")
        s = smtplib.SMTP("127.0.0.1", 25, local_hostname="sender.example.com", timeout=60)
        s.sendmail("noreply-dmarc@example.net", ["postmaster@oriom.dev"], m.as_bytes())
        s.quit()
        print("accepted")
    elif cmd in ("webmail-signin", "webmail-register"):
        # What the webmail does in the browser, through Caddy (https://mail.oriom.dev).
        import subprocess
        def curl(*args):
            return subprocess.run(["curl", "-sk", "--resolve", "mail.oriom.dev:443:127.0.0.1", *args],
                                  check=True, capture_output=True, text=True).stdout
        if cmd == "webmail-signin":
            # lib/auth/stalwart-oauth.ts: password -> one-time code -> tokens.
            password = sys.argv[2] if len(sys.argv) > 2 else "owner-password"
            basic = base64.b64encode(f"owner:{password}".encode()).decode()
            out = curl("-w", "\n%{http_code}", "-X", "POST", "-H", "Authorization: Basic " + basic,
                       "-H", "Content-Type: application/json",
                       "-d", json.dumps({"type": "code", "client_id": "oriom-webmail",
                                         "redirect_uri": "https://mail.oriom.dev/"}),
                       "https://mail.oriom.dev/api/oauth")
            body, status = out.rsplit("\n", 1)
            if status != "200":
                print(json.dumps({"status": int(status)}))
                sys.exit(0)
            code = json.loads(body)["data"]["code"]
            print(curl("-X", "POST", "--data-urlencode", "grant_type=authorization_code",
                       "--data-urlencode", "code=" + code, "--data-urlencode", "client_id=oriom-webmail",
                       "--data-urlencode", "redirect_uri=https://mail.oriom.dev/",
                       "https://mail.oriom.dev/auth/token"))
        else:
            # lib/oriom/categories.ts registerCategory, with a Bearer token.
            cat, token = sys.argv[2], sys.argv[3]
            def bjmap(calls):
                out = curl("-X", "POST", "-H", "Authorization: Bearer " + token, "-H", "Content-Type: application/json",
                           "-d", json.dumps({"using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"],
                                             "methodCalls": calls}), "https://mail.oriom.dev/jmap/")
                return json.loads(out)["methodResponses"]
            acc = account()
            ids = {v: k for k, v in mailboxes().items()}
            src, inbox = ids[f"Unregistered/{cat}"], ids["Inbox"]
            r = bjmap([["Mailbox/set", {"accountId": acc, "create": {"c": {"name": cat, "parentId": ids["Categories"]}}}, "0"]])
            dst = r[0][1]["created"]["c"]["id"]
            # A mailbox with mail is not destroyed (onDestroyRemoveEmails false).
            early = bjmap([["Mailbox/set", {"accountId": acc, "destroy": [src], "onDestroyRemoveEmails": False}, "0"]])
            q = bjmap([["Email/query", {"accountId": acc, "filter": {"inMailbox": src}, "limit": 500}, "0"]])[0][1]["ids"]
            patch = {f"mailboxIds/{src}": None, f"mailboxIds/{inbox}": True, f"mailboxIds/{dst}": True}
            upd = bjmap([["Email/set", {"accountId": acc, "update": {i: patch for i in q}}, "0"]])
            gone = bjmap([["Mailbox/set", {"accountId": acc, "destroy": [src], "onDestroyRemoveEmails": False}, "0"]])
            # unregisterCategory reads mailboxIds (Email/get) to tell mail that is only in
            # Categories/<cat> from mail also in Inbox. inMailboxOtherThan is only
            # recorded: Stalwart 0.15.5 returns nothing for it here (not as RFC 8621 says).
            other = bjmap([["Email/query", {"accountId": acc, "filter": {"inMailbox": dst, "inMailboxOtherThan": [dst]}}, "0"]])
            got = bjmap([["Email/get", {"accountId": acc, "ids": q, "properties": ["mailboxIds"]}, "0"]])
            print(json.dumps({
                "early": (early[0][1].get("notDestroyed") or {}).get(src, {}).get("type"),
                "moved": len(q),
                "updated": len(upd[0][1].get("updated") or {}),
                "destroyed": gone[0][1].get("destroyed") == [src],
                "boxes": sorted(len(e["mailboxIds"]) for e in got[0][1]["list"]),
                "otherThan": len(other[0][1].get("ids", [])),
            }))
    elif cmd == "fakegmail":
        # A stand-in for Gmail: account "gmailfake" with "All Mail" and "Spam", read by
        # gmail-import.py over IMAP 993. Headers as Gmail stores mail that Cloudflare
        # Email Routing forwarded (and mail that did not come that way).
        admin("POST", "/api/principal", {"type": "individual", "name": "gmailfake",
                                         "secrets": ["gmail-password"], "roles": ["user"]})
        def greq(method, path, body=None, ctype="application/json"):
            return req(method, path, body, "gmailfake", "gmail-password", ctype)
        s = greq("GET", "/.well-known/jmap")
        acc = s["primaryAccounts"]["urn:ietf:params:jmap:mail"]
        def gjmap(calls):
            return greq("POST", "/jmap/", {"using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"],
                                           "methodCalls": calls})["methodResponses"]
        r = gjmap([["Mailbox/set", {"accountId": acc, "create": {"a": {"name": "All Mail"}, "s": {"name": "Spam"}}}, "0"]])
        box = {k: v["id"] for k, v in r[0][1]["created"].items()}
        top = "Received: by 2002:a05:6000:1:b0:1 with SMTP id x1;\r\n        Tue, 1 Oct 2024 10:00:01 -0700 (PDT)\r\n"
        def cf(for_=""):
            return ("Received: from a1-2.mx.cloudflare.net (a1-2.mx.cloudflare.net. [104.30.0.1])\r\n"
                    f"        by mx.google.com with ESMTPS id y1{for_};\r\n        Tue, 1 Oct 2024 10:00:00 -0700 (PDT)\r\n")
        xff = lambda a: f"X-Forwarded-To: fake@gmail.example\r\nX-Forwarded-For: {a} fake@gmail.example\r\n"
        msgs = [
            # subject, folder, headers, To, Message-ID, receivedAt, keywords
            ("gi-reg", "a", top + cf() + xff("shop.old@oriom.dev"), "shop.old@oriom.dev", "gi-reg", "2024-10-01T17:00:00Z", ["$seen"]),
            ("gi-unreg", "a", top + cf() + xff("promo.old@oriom.dev"), "promo.old@oriom.dev", "gi-unreg", "2024-10-02T17:00:00Z", ["$flagged"]),
            ("gi-for", "a", top + cf(" for <bank.x@oriom.dev>"), "Someone <list@example.org>", "gi-for", "2024-10-03T17:00:00Z", []),
            ("gi-guess", "a", top + cf(), "travel.y@oriom.dev", "gi-guess", "2024-10-04T17:00:00Z", []),
            ("gi-two", "a", top + cf() + xff("shop.a@oriom.dev, news.b@oriom.dev"), "shop.a@oriom.dev", "gi-two", "2024-10-05T17:00:00Z", []),
            ("gi-direct", "a", top + "Received: from mail-sor-f41.google.com (mail-sor-f41.google.com. [209.85.220.41])\r\n        by mx.google.com with SMTPS id z1;\r\n        Tue, 1 Oct 2024 10:00:00 -0700\r\n",
             "fake@gmail.example", "gi-direct", "2024-10-06T17:00:00Z", []),
            ("gi-copy", "a", top + "Received: from mail.oriom.dev (mail.oriom.dev. [133.18.180.180])\r\n        by mx.google.com with ESMTPS id c1;\r\n        Fri, 11 Dec 2026 01:00:00 +0000\r\nX-Oriom-Original-To: shop.new@oriom.dev\r\nX-Oriom-Category: shop\r\n",
             "shop.new@oriom.dev", "gi-copy", "2026-12-11T01:00:00Z", []),
            # The same Message-ID as "registered", already delivered here.
            ("gi-dup", "a", top + cf() + xff("shop.amazon@oriom.dev"), "shop.amazon@oriom.dev", "registered", "2026-12-10T12:00:00Z", []),
            ("gi-new", "a", top + cf() + xff("shop.late@oriom.dev"), "shop.late@oriom.dev", "gi-new", "2026-12-20T12:00:00Z", []),
            ("gi-spam", "s", top + cf() + xff("shop.spam2@oriom.dev"), "shop.spam2@oriom.dev", "gi-spam", "2026-12-01T12:00:00Z", []),
        ]
        for subject, folder, headers, to, mid, received, kw in msgs:
            raw = (headers + f"From: Sender <sender@example.com>\r\nTo: {to}\r\nSubject: {subject}\r\n"
                   f"Message-ID: <{mid}@example.com>\r\nDate: Tue, 1 Oct 2024 10:00:00 -0700\r\n\r\nHello {subject}\r\n").encode()
            up = greq("POST", f"/jmap/upload/{acc}/", raw, ctype="message/rfc822")
            r = gjmap([["Email/import", {"accountId": acc, "emails": {"e": {
                "blobId": up["blobId"], "mailboxIds": {box[folder]: True},
                "keywords": {k: True for k in kw}, "receivedAt": received}}}, "0"]])
            assert "e" in r[0][1].get("created", {}), r
        print("ok")
    elif cmd == "tls":
        # tls HOST VERSION: the IMAP greeting over implicit TLS with only that version.
        import socket
        host, version = sys.argv[2], sys.argv[3]
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        v = {"1.2": ssl.TLSVersion.TLSv1_2, "1.3": ssl.TLSVersion.TLSv1_3}[version]
        ctx.minimum_version = ctx.maximum_version = v
        try:
            with socket.create_connection((host, 993), timeout=10) as raw:
                with ctx.wrap_socket(raw) as t:
                    print(json.dumps({"ok": True, "version": t.version(), "greeting": t.recv(200).decode(errors="replace")}))
        except (ssl.SSLError, OSError) as e:
            print(json.dumps({"ok": False, "error": type(e).__name__}))
    elif cmd == "imap-fail":
        # imap-fail SOURCE N: N connections from SOURCE, 3 wrong passwords each.
        import imaplib, socket
        src, n = sys.argv[2], int(sys.argv[3])
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        out = {"failed": 0, "refused": 0}
        for _ in range(n):
            try:
                raw = socket.create_connection((src, 993), timeout=10, source_address=(src, 0))
                t = ctx.wrap_socket(raw)
                f = t.makefile("rb")
                f.readline()
                for k in range(3):
                    t.sendall(f"a{k} LOGIN owner wrong-{k}\r\n".encode())
                    line = f.readline()
                    if line.startswith(f"a{k} NO".encode()) or line.startswith(f"a{k} BAD".encode()):
                        out["failed"] += 1
                    if not line:
                        break
                t.close()
            except (ssl.SSLError, OSError):
                out["refused"] += 1
        print(json.dumps(out))
    elif cmd == "imap-login":
        # imap-login SOURCE: log in as owner over 993 from SOURCE; prints INBOX's count.
        import imaplib
        src = sys.argv[2]
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        class Src(imaplib.IMAP4_SSL):
            def _create_socket(self, timeout):
                import socket
                raw = socket.create_connection((self.host, self.port), timeout, source_address=(src, 0))
                return self.ssl_context.wrap_socket(raw, server_hostname=self.host)
        m = Src(src, 993, ssl_context=ctx, timeout=10)
        m.login("owner", "owner-password")
        typ, data = m.select("INBOX", readonly=True)
        print(json.dumps({"login": True, "inbox": int(data[0])}))
        m.logout()
    elif cmd == "reports":
        print(json.dumps(admin("GET", "/api/reports/dmarc")))
    elif cmd == "queue":
        print(json.dumps(admin("GET", "/api/queue/messages?values=1")))
  '';

  caddyCurl = "curl -sk --resolve mail.oriom.dev:443:127.0.0.1";
  # Stand-in for the tailscale image (offline VM): same container options, Python
  # to probe the network from inside the sidecar's namespace.
  probeImage = pkgs.dockerTools.buildImage {
    name = "localhost/mail-admin-ts-probe";
    tag = "test";
    copyToRoot = pkgs.buildEnv { name = "probe-root"; paths = [ pkgs.python3 pkgs.coreutils ]; pathsToLink = [ "/bin" ]; };
    config.Cmd = [ "sleep" "infinity" ];
  };
  probe = pkgs.writeText "probe.py" ''
    import json, os, urllib.request
    out = {"authkey": os.environ.get("TS_AUTHKEY", "").startswith("tskey-auth-"),
           "hostname": os.environ.get("TS_HOSTNAME")}
    with urllib.request.urlopen("http://127.0.0.1:8181/.well-known/oauth-authorization-server", timeout=10) as r:
        out["issuer"] = json.load(r).get("issuer")
    print(json.dumps(out))
  '';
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
    environment.systemPackages = [ helper pkgs.curl pkgs.openssl ];
    # gmail-import.py checks the IMAP certificate (CN mail.oriom.dev) against --cafile.
    networking.hosts."127.0.0.1" = [ "mail.oriom.dev" ];

    services.oriom-mail = {
      enable = true;
      secrets = [ "fallback-admin-hash" "dkim-rsa" "dkim-ed25519" "copy-to" ];
      directInbound = true;
      gmailCopy.enable = true;
      certificate = {
        cert = "${fixture}/tls-cert.pem";
        key = "${fixture}/tls-key.pem";
      };
      caddyLocalCerts = true;
      sourceAddresses = { ipv4 = "127.0.0.1"; ipv6 = "::1"; };
      outboundIPv6 = true;
      adminTailnet.enable = true;
      imap.enable = true;
      gmailImport.enable = true;
      webmail = {
        enable = true;
        package = inputs.webmail.packages.${pkgs.stdenv.hostPlatform.system}.webmail;
      };
    };
    virtualisation.oci-containers.containers.mail-admin-ts = {
      image = lib.mkForce "localhost/mail-admin-ts-probe:test";
      imageFile = probeImage;
      volumes = [ "${probe}:/probe.py:ro" ];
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
    sops.secrets = lib.listToAttrs (map (n: lib.nameValuePair "mail/${n}"
        { sopsFile = lib.mkForce "${fixture}/secrets.yaml"; key = n; }) [ "fallback-admin-hash" "dkim-rsa" "dkim-ed25519" "copy-to" "tailscale-authkey" ]);
  };

  testScript = ''
    import json
    start_all()
    mail.wait_for_unit("stalwart.service")
    mail.wait_for_unit("caddy.service")
    for port in [25, 465, 993, 8180, 443]:
        mail.wait_for_open_port(port)

    with subtest("listeners: 8180 on loopback only, SMTP on all addresses"):
        ss = mail.succeed("ss -ltnH")
        print(ss)
        assert "127.0.0.1:8180" in ss
        assert "0.0.0.0:8180" not in ss and "[::]:8180" not in ss and "*:8180" not in ss
        # SMTP on IPv6 (and IPv4 through the same dual-stack sockets).
        # Dual-stack sockets show as *:25 (or [::]:25 with v6only).
        for port in ("25", "465", "993"):
            assert f"*:{port} " in ss or f"[::]:{port} " in ss, ss
        # No plain IMAP, no STARTTLS port, no ManageSieve.
        for port in ("143", "4190"):
            assert f":{port} " not in ss, (port, ss)

    import time
    def send(args, env=""):
        # Stalwart's inbound "ip" limit is 5 connections/s.
        time.sleep(0.4)
        return mail.succeed(f"{env} mailtest send {args}").strip()

    with subtest("port 25 before the domain exists in Stalwart"):
        out = send("25 shop.amazon@oriom.dev before-setup")
        print("before setup:", out)
        assert out.startswith("refused 5"), out

    with subtest("accounts, catch-all and the category script"):
        mail.succeed("mailtest setup")
        # An old "未登録" mailbox (before the names became English) is renamed.
        mail.succeed("mailtest mkdir 未登録")
        # bin/mail-setup.sh's JMAP part (the SSH tunnel is not tested here). The
        # password comes on stdin, as it does when stdin is not a terminal.
        out = mail.succeed("printf 'owner-password\n' | ${pkgs.python3.interpreter} ${../lib/mail/jmap-setup.py} owner shop bank")
        print(out)
        assert "script 'oriom' created and active" in out and "Categories/shop created" in out, out
        assert "未登録 renamed to Unregistered" in out, out
        out = mail.succeed("printf 'owner-password\n' | ${pkgs.python3.interpreter} ${../lib/mail/jmap-setup.py} owner shop")
        print(out)
        assert "script 'oriom' updated and active" in out and "Categories/shop exists" in out, out
        out = mail.fail("printf 'wrong\n' | ${pkgs.python3.interpreter} ${../lib/mail/jmap-setup.py} owner shop 2>&1")
        assert "login failed" in out, out
        out = mail.fail("printf 'owner-password\n' | ${pkgs.python3.interpreter} ${../lib/mail/jmap-setup.py} owner Shop.x 2>&1")
        assert "lower-case" in out, out

    with subtest("Caddy publishes JMAP only"):
        print(mail.wait_until_succeeds("${caddyCurl} -o /dev/null -w '%{http_code} %{redirect_url}' https://mail.oriom.dev/.well-known/jmap", timeout=60))
        s = json.loads(mail.succeed("${caddyCurl} -L -u owner:owner-password https://mail.oriom.dev/.well-known/jmap"))
        assert s["apiUrl"].startswith("https://mail.oriom.dev/"), s["apiUrl"]
        for path in ["/api/principal", "/login", "/manage", "/api", "/auth/authorize", "/.well-known/oauth-authorization-server"]:
            code = mail.succeed(f"${caddyCurl} -o /dev/null -w '%{{http_code}}' -u admin:test-admin-password https://mail.oriom.dev{path}").strip()
            assert code == "404", (path, code)
        # The sign-in endpoints answer POST only; the rest of the management API stays closed.
        for method, path in [("GET", "/api/oauth"), ("GET", "/auth/token"), ("POST", "/api/principal"),
                             ("POST", "/api/reload"), ("DELETE", "/api/oauth")]:
            code = mail.succeed(f"${caddyCurl} -o /dev/null -w '%{{http_code}}' -X {method} -u admin:test-admin-password https://mail.oriom.dev{path}").strip()
            assert code == "404", (method, path, code)

    with subtest("webmail: static site and headers"):
        hdr = mail.succeed("${caddyCurl} -D - -o /tmp/index.html https://mail.oriom.dev/").lower()
        print(hdr)
        assert hdr.startswith("http/2 200"), hdr
        for want in ["content-security-policy: default-src 'self'", "frame-ancestors 'none'",
                     "strict-transport-security: max-age=31536000", "x-content-type-options: nosniff",
                     "referrer-policy: no-referrer", "cross-origin-opener-policy: same-origin",
                     "cross-origin-resource-policy: same-origin", "permissions-policy: camera=()",
                     "cache-control: no-cache"]:
            assert want in hdr, want
        assert "\nserver:" not in hdr, hdr
        login = mail.succeed("${caddyCurl} https://mail.oriom.dev/en/login/")
        assert 'data-csp="inline-hashes"' in login and "script-src 'self' 'sha256-" in login
        cfgjson = json.loads(mail.succeed("${caddyCurl} https://mail.oriom.dev/config.json"))
        assert cfgjson == {"appName": "oriom mail", "jmapServerUrl": "", "oauthClientId": "oriom-webmail",
                           "authServId": "mail.oriom.dev"}, cfgjson
        asset = mail.succeed("grep -o '/_next/static/[^\"]*[.]js' /tmp/index.html | head -1").strip()
        ahdr = mail.succeed(f"${caddyCurl} -D - -o /dev/null https://mail.oriom.dev{asset}").lower()
        assert "cache-control: public, max-age=31536000, immutable" in ahdr, ahdr
        nf = mail.succeed("${caddyCurl} -D - -o /tmp/nf.html https://mail.oriom.dev/no/such/page").lower()
        print(nf)
        assert nf.startswith("http/2 404") and "<html" in mail.succeed("cat /tmp/nf.html").lower(), nf
        # The error page gets the same headers (CSP frame-ancestors, connect-src, ...).
        for want in ["content-security-policy: default-src 'self'", "frame-ancestors 'none'",
                     "strict-transport-security: max-age=31536000", "x-content-type-options: nosniff",
                     "referrer-policy: no-referrer", "cross-origin-opener-policy: same-origin",
                     "cache-control: no-cache"]:
            assert want in nf, (want, nf)
        assert "\nserver:" not in nf, nf

    with subtest("webmail sign-in through Caddy: code, token, refresh, Bearer JMAP"):
        tok = json.loads(mail.succeed("mailtest webmail-signin"))
        assert tok.get("access_token") and tok.get("refresh_token") and tok.get("expires_in"), tok
        at, rt = tok["access_token"], tok["refresh_token"]
        bad = json.loads(mail.succeed("mailtest webmail-signin wrong-password"))
        assert bad == {"status": 401}, bad
        s = json.loads(mail.succeed(f"${caddyCurl} -L -H 'Authorization: Bearer {at}' https://mail.oriom.dev/.well-known/jmap"))
        assert s["apiUrl"].startswith("https://mail.oriom.dev/"), s
        ref = json.loads(mail.succeed(f"${caddyCurl} -X POST --data-urlencode grant_type=refresh_token --data-urlencode refresh_token={rt} https://mail.oriom.dev/auth/token"))
        assert ref.get("access_token"), ref
        # Refresh tokens live 1 day, not Stalwart's default 30 (oauth.expiry).
        # Introspection is not published; ask Stalwart on loopback.
        intro = json.loads(mail.succeed(f"curl -sS -X POST -H 'Authorization: Bearer {at}' --data-urlencode token={rt} http://127.0.0.1:8180/auth/introspect"))
        print(intro)
        assert intro.get("active") and intro["exp"] - intro["iat"] == 86400, intro
        # Downloads are sandboxed when opened directly.
        acc = s["primaryAccounts"]["urn:ietf:params:jmap:mail"]
        up = json.loads(mail.succeed(f"echo '<script>alert(1)</script>' | ${caddyCurl} -X POST -H 'Authorization: Bearer {at}' -H 'Content-Type: text/html' --data-binary @- https://mail.oriom.dev/jmap/upload/{acc}/"))
        blob = up["blobId"]
        dhdr = mail.succeed(f"${caddyCurl} -D - -o /dev/null -H 'Authorization: Bearer {at}' 'https://mail.oriom.dev/jmap/download/{acc}/{blob}/x.html?accept=text/html'").lower()
        print(dhdr)
        assert "content-security-policy: sandbox; default-src 'none'" in dhdr, dhdr
        assert "content-disposition: attachment" in dhdr, dhdr
        webmail_token = at

    with subtest("port 25: no relay, no old in.oriom.dev address, size limit"):
        out = send("25 someone@example.net relay")
        assert out.startswith("refused 5"), out
        out = send("25 k7test0ingest0address0q2@in.oriom.dev old-ingest")
        assert out.startswith("refused 5"), out
        out = send("25 shop.big@oriom.dev too-big", "MAILTEST_PAD=27000000")
        print("too big:", out)
        assert out.split()[0] in ("sender-refused", "data-refused") and out.split()[1].startswith("5"), out

    with subtest("port 465: authentication required, own sender only"):
        def send465(env, subject):
            time.sleep(1.5)
            return mail.succeed(f"{env} mailtest send 465 someone@example.net {subject}")
        out = send465("MAILTEST_NOAUTH=1", "noauth")
        assert out.split()[0] in ("sender-refused", "refused", "error") and out.split()[1].startswith("5"), out
        out = send465("MAILTEST_FROM=x@example.com", "spoof-env")
        assert out.startswith("sender-refused 5"), out
        # The catch-all alias makes every oriom.dev address the account's own, so
        # it may send as any of them (envelope and From header the same).
        out = send465("MAILTEST_FROM=other@oriom.dev", "catch-all-sender")
        assert out.strip() == "accepted", out
        for hdr in ["Bank <x@example.com>", "Other <other@oriom.dev>",
                    "Owner <owner@oriom.dev>, Bank <x@example.com>"]:
            out = send465(f"MAILTEST_HEADER_FROM='{hdr}'", "spoof-hdr")
            assert out.startswith("data-refused 5"), (hdr, out)

    with subtest("direct delivery from outside domains"):
        # The refusal before the setup is cached for a minute (negative TTL).
        mail.wait_until_succeeds("mailtest send 25 probe@oriom.dev probe | grep -qx accepted", timeout=150)
        ip = mail.succeed("ip -4 -o addr show dev eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        cases = [
            ("registered", "shop.amazon@oriom.dev", "X-Other: 1", ""),
            ("plus", "Shop+news@oriom.dev", "X-Other: 1", ""),
            ("unregistered", "news.example@oriom.dev", "X-Other: 1", ""),
            ("hyphen", "my-shop.amazon@oriom.dev", "X-Other: 1", ""),
            ("forged", "news.x@oriom.dev",
             "X-Oriom-Original-To: shop.bank@oriom.dev' 'X-Oriom-Category: shop' 'X-Oriom-Envelope-To: shop.evil@oriom.dev", ""),
            ("two-rcpts", "shop.a@oriom.dev,news.b@oriom.dev", "X-Other: 1", ""),
            ("outside-ip", "shop.ext@oriom.dev", "X-Other: 1", f"MAILTEST_SOURCE={ip}"),
            ("ipv6", "shop.v6@oriom.dev", "X-Other: 1", "MAILTEST_HOST=::1"),
        ]
        for subject, rcpt, headers, env in cases:
            out = send(f"25 {rcpt} {subject} '{headers}'", env)
            assert out == "accepted", (subject, out)
        gtube = "XJS*C4JDBQADN1.NSBN3*2IDNEN*GTUBE-STANDARD-ANTI-UBE-TEST-EMAIL*C.34X"
        send(f"25 shop.spam@oriom.dev gtube 'Body: {gtube}'")

        mail.wait_until_succeeds("mailtest list | grep -q gtube", timeout=120)
        got = json.loads(mail.succeed("mailtest list"))
        print(json.dumps(got, ensure_ascii=False, indent=1))

        for subject in ["registered", "outside-ip", "ipv6"]:
            r = got[subject]
            assert r["mailboxes"] == ["Categories/shop", "Inbox"], (subject, r)
            assert r["category"] == ["shop"] and "$cat_shop" in r["keywords"], (subject, r)
        assert got["registered"]["original"] == ["shop.amazon@oriom.dev"], got["registered"]

        p = got["plus"]
        assert p["mailboxes"] == ["Categories/shop", "Inbox"] and p["original"] == ["shop+news@oriom.dev"], p

        u = got["unregistered"]
        assert u["mailboxes"] == ["Unregistered/news"] and u["category"] == ["news"] and "$cat_news" in u["keywords"], u

        h = got["hyphen"]
        assert h["mailboxes"] == ["Unregistered"] and h["original"] == ["my-shop.amazon@oriom.dev"] and not h["category"], h

        f = got["forged"]
        assert f["original"] == ["news.x@oriom.dev"] and f["category"] == ["news"], f
        assert f["mailboxes"] == ["Unregistered/news"] and not f["envto"], f

        t2 = got["two-rcpts"]
        assert t2["mailboxes"] == ["Unregistered"] and not t2["original"] and not t2["category"], t2

        # Spam -> Junk is not asserted: Stalwart downloads its spam-filter rules
        # (GTUBE included) from GitHub at start, which fails without Internet
        # ("Resource error"), so nothing is scored as spam in this VM.
        print("gtube (not asserted, no spam rules offline):", got["gtube"])

    with subtest("old 未登録 merged into an existing Unregistered"):
        mail.succeed("mailtest mkdir 未登録")
        mail.succeed("mailtest move unregistered 未登録")
        out = mail.succeed("printf 'owner-password\n' | ${pkgs.python3.interpreter} ${../lib/mail/jmap-setup.py} owner")
        print(out)
        assert "未登録 merged into Unregistered (1 messages moved)" in out, out
        u = json.loads(mail.succeed("mailtest list"))["unregistered"]
        assert u["mailboxes"] == ["Unregistered"] and "$cat_news" in u["keywords"], u
        assert "未登録" not in mail.succeed("mailtest list")

    with subtest("webmail: registering a category (the JMAP calls the webmail makes)"):
        out = json.loads(mail.succeed(f"mailtest webmail-register news {webmail_token}"))
        print(out)
        assert {k: v for k, v in out.items() if k != "otherThan"} == {
            "early": "mailboxHasEmail", "moved": 1, "updated": 1, "destroyed": True, "boxes": [2]}, out
        f = json.loads(mail.succeed("mailtest list"))["forged"]
        assert f["mailboxes"] == ["Categories/news", "Inbox"], f
        # From now on Sieve files news.* into Inbox and Categories/news.
        assert send("25 news.after@oriom.dev after-register") == "accepted"
        mail.wait_until_succeeds("mailtest list | grep -q after-register", timeout=60)
        a = json.loads(mail.succeed("mailtest list"))["after-register"]
        assert a["mailboxes"] == ["Categories/news", "Inbox"], a

    with subtest("DMARC report to postmaster@ is parsed and kept in the mailbox"):
        time.sleep(0.5)
        assert mail.succeed("mailtest report").strip() == "accepted"
        mail.wait_until_succeeds("mailtest reports | grep -q '\"total\": [1-9]'", timeout=60)
        print(mail.succeed("mailtest reports"))
        mail.wait_until_succeeds("mailtest list | grep -q dmarc-report", timeout=60)

    with subtest("Gmail copy: queued for the secret address, sent as the account"):
        def copies():
            q = json.loads(mail.succeed("mailtest queue"))
            items = (q.get("data") or q).get("items", [])
            return [m for m in items if "${copyTo}" in json.dumps(m)]
        mail.wait_until_succeeds("mailtest queue | grep -q '${copyTo}'", timeout=120)
        c = copies()
        print(json.dumps(c, indent=1))
        assert len(c) >= 8, len(c)
        for m in c:
            assert m.get("return_path") == "owner@oriom.dev", m
        cfgfile = mail.succeed("systemctl cat stalwart.service | grep -o '/nix/store/[^ ]*stalwart.toml' | head -1").strip()
        conf = mail.succeed(f"cat {cfgfile}")
        assert "${copyTo}" not in conf, "copy address in the Nix store"
        assert "redirect :copy" in conf and "copy-to" in conf, conf

    with subtest("authenticated submission: oriom.dev locally, others to the MX queue"):
        time.sleep(1.5)
        out = mail.succeed("mailtest send 465 shop.self@oriom.dev outgoing-local")
        assert out.strip() == "accepted", out
        time.sleep(1.5)
        out = mail.succeed("mailtest send 465 someone@example.net outgoing-remote")
        assert out.strip() == "accepted", out
        q = mail.succeed("mailtest queue")
        assert "someone@example.net" in q, q
        conf = mail.succeed(f"cat {cfgfile}")
        assert 'ip-lookup = "ipv6_then_ipv4"' in conf and '"::1"' in conf, conf
        mail.wait_until_succeeds("mailtest list | grep -q outgoing-local", timeout=60)

    with subtest("adminTailnet: sidecar, admin listener and URLs"):
        mail.wait_for_open_port(8181)
        ss = mail.succeed("ss -ltnH")
        assert "127.0.0.1:8181" in ss and "*:8181" not in ss and "0.0.0.0:8181" not in ss, ss
        mail.wait_for_unit("podman-mail-admin-ts.service")
        mail.succeed("test \"$(stat -c %a /run/secrets/mail/tailscale-authkey)\" = 400")
        mail.succeed("test \"$(stat -c %a /run/mail-admin-ts/env)\" = 600")
        mail.succeed("grep -qx 'TS_AUTHKEY=tskey-auth-test-not-real' /run/mail-admin-ts/env")
        mail.wait_until_succeeds("podman exec mail-admin-ts true", timeout=60)
        r = json.loads(mail.succeed("podman exec mail-admin-ts python3 /probe.py"))
        print(r)
        assert r["authkey"], r
        assert r["hostname"] == "kytos-mail-admin", r
        assert r["issuer"].startswith("https://mail-admin.tailc8f497.ts.net"), r
        direct = json.loads(mail.succeed("curl -sf http://127.0.0.1:8180/.well-known/oauth-authorization-server"))
        assert direct["issuer"].startswith("https://mail.oriom.dev"), direct
        conf = mail.succeed(f"cat {cfgfile}")
        assert "tskey" not in conf

    with subtest("IMAP 993: TLS 1.3 only, IPv4 and IPv6"):
        for host in ("127.0.0.1", "::1"):
            r = json.loads(mail.succeed(f"mailtest tls {host} 1.3"))
            assert r["ok"] and r["version"] == "TLSv1.3" and r["greeting"].startswith("* OK"), r
            r = json.loads(mail.succeed(f"mailtest tls {host} 1.2"))
            assert not r["ok"], r
        mail.fail("${pkgs.netcat}/bin/nc -z -w 3 127.0.0.1 143")

    with subtest("firewall: connection limits on the public mail ports"):
        # iptables prints 60/minute as 1/sec and leaves out the default /32 mask.
        for cmd, mask, name in (("iptables", "32", "mail4"), ("ip6tables", "64", "mail6")):
            rules = mail.succeed(f"{cmd} -S nixos-fw")
            print(rules)
            assert "--dports 25,465,993" in rules, rules
            assert f"--connlimit-above 20 --connlimit-mask {mask}" in rules, rules
            assert "--hashlimit-above 1/sec --hashlimit-burst 120" in rules and f"--hashlimit-name {name}" in rules, rules
        assert "--hashlimit-srcmask 64" in mail.succeed("ip6tables -S nixos-fw")
        assert "--dport 993 -j nixos-fw-accept" in mail.succeed("iptables -S nixos-fw")

    with subtest("no ban for failed logins; failures are logged"):
        # Loopback is never banned by Stalwart: use the VM's own eth1 address.
        ip = mail.succeed("ip -4 -o addr show dev eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        r = json.loads(mail.succeed(f"mailtest imap-fail {ip} 40"))
        print(r)
        # Stalwart's default would ban this address after 100 failures.
        assert r["failed"] >= 110 and r["refused"] == 0, r
        r = json.loads(mail.succeed(f"mailtest imap-login {ip}"))
        assert r["login"], r
        assert send("25 shop.afterfail@oriom.dev after-fail", f"MAILTEST_SOURCE={ip}") == "accepted"
        nfail = mail.succeed("journalctl -u stalwart.service -o json --no-pager | grep -c 'Authentication failed' || true").strip()
        print("failed logins in the journal:", nfail)
        assert int(nfail) >= 100, nfail
        assert "Authentication ban" not in mail.succeed("journalctl -u stalwart.service -o cat --no-pager")

    with subtest("gmail-import: dry run, import, second run, undo"):
        assert mail.succeed("mailtest fakegmail").strip() == "ok"
        gi = ("--account owner --gmail gmailfake --imap-host mail.oriom.dev "
              "--cafile ${fixture}/tls-cert.pem --all-mailbox 'All Mail' --spam-mailbox Spam")
        pw = "printf 'gmail-password\\nowner-password\\n' |"
        before = json.loads(mail.succeed("mailtest list"))
        dry = json.loads(mail.succeed(f"{pw} oriom-gmail-import {gi} --dry-run"))
        print(json.dumps(dry, indent=1))
        assert dry["scanned"] == 9 and dry["copy"] == 1 and dry["direct"] == 1, dry
        assert dry["cloudflare"] == 7 and dry["duplicate"] == 1 and dry["would_import"] == 6, dry
        assert dry["guessed"] == 1 and dry["imported"] == 0, dry
        assert dry["by_mailbox"] == {"Categories/bank": 1, "Categories/shop": 1, "Junk": 1,
                                     "Unregistered": 1, "Unregistered/promo": 1, "Unregistered/travel": 1}, dry
        assert json.loads(mail.succeed("mailtest list")) == before, "dry run changed the mailbox"
        # Gmail is only read: the fake Gmail's messages keep their flags.
        out = json.loads(mail.succeed(f"{pw} oriom-gmail-import {gi}"))
        print(json.dumps(out, indent=1))
        assert out["imported"] == 6, out
        got = json.loads(mail.succeed("mailtest list"))
        mark = "$oriom_gmail_import"
        r = got["gi-reg"]
        assert r["mailboxes"] == ["Categories/shop"] and r["receivedAt"] == "2024-10-01T17:00:00Z", r
        assert {mark, "$cat_shop", "$seen"} <= set(r["keywords"]), r
        r = got["gi-unreg"]
        assert r["mailboxes"] == ["Unregistered/promo"] and {mark, "$cat_promo", "$flagged"} <= set(r["keywords"]), r
        assert got["gi-for"]["mailboxes"] == ["Categories/bank"], got["gi-for"]
        r = got["gi-guess"]
        assert r["mailboxes"] == ["Unregistered/travel"] and "$oriom_guess" in r["keywords"], r
        assert got["gi-two"]["mailboxes"] == ["Unregistered"], got["gi-two"]
        assert got["gi-spam"]["mailboxes"] == ["Junk Mail"], got["gi-spam"]
        for subject in ("gi-direct", "gi-copy", "gi-dup", "gi-new"):
            assert subject not in got, subject
        again = json.loads(mail.succeed(f"{pw} oriom-gmail-import {gi}"))
        assert again["imported"] == 0 and again["duplicate"] == 7, again
        u = json.loads(mail.succeed("printf 'owner-password\\n' | oriom-gmail-import --account owner --undo"))
        assert u == {"undo": True, "marked": 6, "deleted": 0}, u
        u = json.loads(mail.succeed("printf 'owner-password\\n' | oriom-gmail-import --account owner --undo --yes"))
        assert u["deleted"] == 6, u
        left = json.loads(mail.succeed("mailtest list"))
        assert not [k for k in left if k.startswith("gi-")], left
        out = mail.fail("printf 'wrong\\nowner-password\\n' | oriom-gmail-import " + gi + " --dry-run 2>&1")
        assert "Gmail login failed" in out, out

    with subtest("export for restic"):
        mail.succeed("systemctl start stalwart-export.service")
        mail.succeed("test -n \"$(ls -A /var/lib/stalwart-export/data)\"")
        mail.wait_for_unit("stalwart.service")
        mail.wait_for_open_port(25)

    with subtest("an expired access token is refused, also after it was cached"):
        # patches/auth-cache-expiry.patch: unpatched 0.15.5 trusts a cached token
        # once the cache entry has expired. Access tokens live 10s from here on
        # (database setting; the deployment keeps the 1h default).
        setting = json.dumps([{"type": "insert", "prefix": None,
                               "values": [["oauth.expiry.token", "10s"]], "assert_empty": False}])
        print(mail.succeed(f"curl -sSf -u admin:test-admin-password -H 'Content-Type: application/json' -d '{setting}' http://127.0.0.1:8180/api/settings"))
        # /api/reload does not apply oauth.expiry; a restart does.
        mail.succeed("systemctl restart stalwart.service")
        mail.wait_for_unit("stalwart.service")
        mail.wait_for_open_port(8180)
        mail.wait_for_open_port(443)
        tok = json.loads(mail.succeed("mailtest webmail-signin"))
        assert tok.get("expires_in") == 10, tok
        # A JMAP API call (Core/echo) on loopback; the status says whether the
        # credentials were accepted.
        echo = json.dumps({"using": ["urn:ietf:params:jmap:core"], "methodCalls": [["Core/echo", {}, "0"]]})
        def jmap_status(auth):
            return mail.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {auth} -H 'Content-Type: application/json' -d '{echo}' http://127.0.0.1:8180/jmap/").strip()
        bearer = f"-H 'Authorization: Bearer {tok['access_token']}'"
        code = jmap_status(bearer)
        assert code == "200", f"fresh token got {code}"
        code = jmap_status(bearer)
        assert code == "200", f"fresh token from the cache got {code}"
        mail.succeed("sleep 15")
        code = jmap_status(bearer)
        assert code == "401", f"expired token got {code}"
        # A new token works; Basic still works and is still checked.
        new_at = json.loads(mail.succeed("mailtest webmail-signin"))["access_token"]
        code = jmap_status(f"-H 'Authorization: Bearer {new_at}'")
        assert code == "200", f"new token got {code}"
        for _ in range(2):
            code = jmap_status("-u owner:owner-password")
            assert code == "200", f"basic got {code}"
        code = jmap_status("-u owner:wrong")
        assert code == "401", f"wrong password got {code}"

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
