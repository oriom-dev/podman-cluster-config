"""Import the oriom.dev mail that Cloudflare Email Routing forwarded to Gmail.

Before the MX of oriom.dev moved to this server, Cloudflare forwarded every message
for oriom.dev to Gmail. This script copies those messages (and only those) from
Gmail into a Stalwart account, filed as if Stalwart had received them:

- spam (Gmail's Spam folder)          -> Junk
- registered category (Categories/<cat> exists)
                                      -> Categories/<cat> (and Inbox with --inbox)
- unregistered category               -> Unregistered/<cat>
- no category                         -> Unregistered

Each imported message keeps its Gmail date (receivedAt) and read/starred state and
gets the keyword $oriom_gmail_import (plus $cat_<cat>, and $oriom_guess when the
original address was guessed from To/Cc). The category rule is the one of
containers/mail/sieve/oriom-ingest.sieve: the local part up to the first "+" or ".",
[a-z0-9]+ only, and only when exactly one oriom.dev address applies.

Selected: messages in All Mail (and Spam) received before --until whose first
Received hop with a "from" clause comes from Cloudflare (--relay). Skipped:
- copies Stalwart sent to Gmail (gmailCopy): X-Oriom-* headers or a hop through
  mail.oriom.dev;
- mail sent to the Gmail address itself (no Cloudflare hop);
- messages whose Message-ID is already in the Stalwart account (delivered here
  directly, or imported before).

The original address comes from Cloudflare's X-Forwarded-For header, else from the
Cloudflare hop's "for <...>", else from To/Cc (a guess).

Gmail is read only (BODY.PEEK: nothing is marked read, moved or deleted). Stalwart
is reached over JMAP on 127.0.0.1:8180. Passwords are read from the terminal (no
echo), or one per line from stdin when stdin is not a terminal (tests): first the
Gmail app password, then the Stalwart password. They are never taken from
arguments, the environment or files. The output has counts only, no addresses or
subjects.

    python3 gmail-import.py --account LOGIN --gmail ADDRESS --dry-run
    python3 gmail-import.py --account LOGIN --gmail ADDRESS
    python3 gmail-import.py --account LOGIN --undo [--yes]
"""

import argparse
import base64
import datetime
import email.parser
import email.policy
import email.utils
import getpass
import imaplib
import json
import re
import ssl
import sys
import urllib.error
import urllib.request

CORE = "urn:ietf:params:jmap:core"
MAIL = "urn:ietf:params:jmap:mail"
MARK = "$oriom_gmail_import"
GUESS = "$oriom_guess"
DOMAIN = "oriom.dev"
ADDRESS = re.compile(r"^[a-z0-9._+=-]+@oriom\.dev$")
CATEGORY = re.compile(r"^([a-z0-9]+)([+.][^@]*)?@oriom\.dev$")
FIND_ADDRESSES = re.compile(r"[A-Za-z0-9._+=-]+@[A-Za-z0-9.-]+")
HEADER_FIELDS = ("RECEIVED X-FORWARDED-FOR X-FORWARDED-TO TO CC MESSAGE-ID "
                 "X-ORIOM-ORIGINAL-TO X-ORIOM-CATEGORY X-ORIOM-ENVELOPE-TO")
BATCH = 100


def die(msg):
    sys.exit("error: " + msg)


def read_secret(prompt):
    if sys.stdin.isatty():
        return getpass.getpass(prompt)
    line = sys.stdin.readline()
    if not line:
        die("no password on stdin")
    return line.rstrip("\r\n")


# ---------------------------------------------------------------- JMAP (Stalwart)

class Jmap:
    def __init__(self, url, login, password):
        self.url = url.rstrip("/")
        self.auth = "Basic " + base64.b64encode(f"{login}:{password}".encode()).decode()
        session = self.request("GET", "/.well-known/jmap")
        self.account = session["primaryAccounts"][MAIL]

    def request(self, method, path, body=None, ctype="application/json"):
        data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
        req = urllib.request.Request(self.url + path, data=data, method=method)
        req.add_header("Authorization", self.auth)
        if data is not None:
            req.add_header("Content-Type", ctype)
        try:
            with urllib.request.urlopen(req, timeout=120) as resp:
                return json.loads(resp.read() or b"null")
        except urllib.error.HTTPError as e:
            if e.code == 401:
                die("Stalwart login failed (wrong login or password)")
            die(f"Stalwart: {method} {path}: HTTP {e.code}")

    def call(self, calls):
        res = self.request("POST", "/jmap/", {"using": [CORE, MAIL], "methodCalls": calls})
        for name, args, _ in res["methodResponses"]:
            if name == "error":
                die(f"JMAP: {args}")
        return res["methodResponses"]

    def mailboxes(self):
        got = self.call([["Mailbox/get", {"accountId": self.account,
                                          "properties": ["name", "parentId", "role"]}, "0"]])
        boxes = got[0][1]["list"]
        byid = {b["id"]: b for b in boxes}

        def full(b):
            return (full(byid[b["parentId"]]) + "/" if b.get("parentId") else "") + b["name"]

        return {full(b): b for b in boxes}

    def ensure_mailbox(self, path):
        boxes = self.mailboxes()
        parent = None
        done = []
        for part in path.split("/"):
            done.append(part)
            name = "/".join(done)
            if name in boxes:
                parent = boxes[name]["id"]
                continue
            res = self.call([["Mailbox/set", {"accountId": self.account,
                                              "create": {"m": {"name": part, "parentId": parent}}}, "0"]])
            created = res[0][1].get("created") or {}
            if "m" not in created:
                die(f"cannot create mailbox {name}: {res[0][1].get('notCreated')}")
            parent = created["m"]["id"]
            boxes = self.mailboxes()
        return parent

    def message_ids(self):
        """Every Message-ID in the account (without angle brackets)."""
        found, position = set(), 0
        while True:
            res = self.call([
                ["Email/query", {"accountId": self.account, "position": position, "limit": 500}, "q"],
                ["Email/get", {"accountId": self.account, "properties": ["messageId"],
                               "#ids": {"resultOf": "q", "name": "Email/query", "path": "/ids"}}, "g"]])
            page = res[0][1].get("ids") or []
            for e in res[1][1].get("list") or []:
                found.update(e.get("messageId") or [])
            if len(page) < 500:
                return found
            position += len(page)

    def import_message(self, raw, mailbox_ids, keywords, received_at):
        blob = self.request("POST", f"/jmap/upload/{self.account}/", raw, ctype="message/rfc822")["blobId"]
        res = self.call([["Email/import", {"accountId": self.account, "emails": {"e": {
            "blobId": blob,
            "mailboxIds": {m: True for m in mailbox_ids},
            "keywords": {k: True for k in keywords},
            "receivedAt": received_at,
        }}}, "0"]])
        if "e" not in (res[0][1].get("created") or {}):
            die(f"import failed: {res[0][1].get('notCreated')}")

    def marked(self):
        ids, position = [], 0
        while True:
            res = self.call([["Email/query", {"accountId": self.account,
                                              "filter": {"hasKeyword": MARK},
                                              "position": position, "limit": 500}, "0"]])
            page = res[0][1].get("ids") or []
            ids += page
            if len(page) < 500:
                return ids
            position += len(page)

    def destroy(self, ids):
        for i in range(0, len(ids), 200):
            res = self.call([["Email/set", {"accountId": self.account, "destroy": ids[i:i + 200]}, "0"]])
            if res[0][1].get("notDestroyed"):
                die(f"delete failed: {res[0][1]['notDestroyed']}")


# ---------------------------------------------------------------- classification

def hop_from(received):
    """The host part of a Received header's "from" clause, or None."""
    text = " ".join(received.split())
    m = re.match(r"(?i)from\s+(.*?)(?:\s+by\s|$)", text)
    return m.group(1) if m else None


def oriom_addresses(values):
    out = []
    for value in values:
        for addr in FIND_ADDRESSES.findall(value or ""):
            addr = addr.lower().strip(".")
            if addr.endswith("@" + DOMAIN) and addr not in out:
                out.append(addr)
    return out


def classify(headers, relay):
    """(kind, address, guessed) for one message's selected headers.

    kind: "copy" (gmailCopy), "direct" (not through Cloudflare), "cloudflare".
    """
    if any(headers.get_all(h) for h in ("X-Oriom-Original-To", "X-Oriom-Category", "X-Oriom-Envelope-To")):
        return "copy", None, False
    received = [str(r) for r in headers.get_all("Received") or []]
    if any(re.search(r"(?i)\bby\s+mail\.oriom\.dev\b", " ".join(r.split())) for r in received):
        return "copy", None, False
    hop = next(((r, h) for r in received if (h := hop_from(r))), None)
    if not hop or not re.search(relay, hop[1], re.I):
        return "direct", None, False

    guessed = False
    forwarded = headers.get_all("X-Forwarded-For") or []
    found = oriom_addresses(forwarded[:1])
    if not found:
        m = re.search(r"(?i)\bfor\s+<?([^\s<>;]+@[^\s<>;]+)>?", " ".join(hop[0].split()))
        found = oriom_addresses([m.group(1)] if m else [])
    if not found:
        found = oriom_addresses([str(v) for h in ("To", "Cc") for v in headers.get_all(h) or []])
        guessed = bool(found)
    address = found[0] if len(found) == 1 and ADDRESS.match(found[0]) else None
    return "cloudflare", address, guessed and address is not None


def message_id_of(headers):
    m = re.search(r"<([^<>\s]+)>", headers.get("Message-ID") or "")
    return m.group(1) if m else None


def category_of(address):
    m = CATEGORY.match(address or "")
    return m.group(1) if m else None


# ---------------------------------------------------------------- IMAP (Gmail)

FETCH_META = re.compile(rb"UID (\d+)|FLAGS \(([^)]*)\)|INTERNALDATE \"([^\"]+)\"")


def imap_quote(name):
    return '"' + name.replace("\\", "\\\\").replace('"', '\\"') + '"'


def fetch_meta(imap, uids):
    """{uid: (flags, internaldate, headers)} for these UIDs (no body, not marked read)."""
    out = {}
    typ, data = imap.uid("FETCH", ",".join(uids),
                         f"(UID FLAGS INTERNALDATE BODY.PEEK[HEADER.FIELDS ({HEADER_FIELDS})])")
    if typ != "OK":
        die(f"IMAP FETCH: {typ}")
    for item in data:
        if not isinstance(item, tuple):
            continue
        meta, raw = item
        uid, flags, date = None, b"", None
        for m in FETCH_META.finditer(meta):
            if m.group(1):
                uid = m.group(1).decode()
            elif m.group(2) is not None:
                flags = m.group(2)
            elif m.group(3):
                date = m.group(3).decode()
        if uid is None:
            continue
        headers = email.parser.BytesHeaderParser(policy=email.policy.compat32).parsebytes(raw)
        out[uid] = (flags.decode().split(), date, headers)
    return out


def fetch_body(imap, uid):
    typ, data = imap.uid("FETCH", uid, "(BODY.PEEK[])")
    if typ != "OK":
        die(f"IMAP FETCH: {typ}")
    for item in data:
        if isinstance(item, tuple):
            return item[1]
    die(f"IMAP FETCH: no body for UID {uid}")


def received_at(internaldate):
    dt = datetime.datetime.strptime(internaldate, "%d-%b-%Y %H:%M:%S %z")
    return dt.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def imap_date(value):
    return datetime.date.fromisoformat(value).strftime("%d-%b-%Y")


# ---------------------------------------------------------------- main

def run_import(args, gmail_password, jmap):
    ctx = ssl.create_default_context(cafile=args.cafile)
    try:
        imap = imaplib.IMAP4_SSL(args.imap_host, args.imap_port, ssl_context=ctx)
        imap.login(args.gmail, gmail_password)
    except imaplib.IMAP4.error:
        die("Gmail login failed (address or app password)")
    except OSError as e:
        die(f"cannot reach {args.imap_host}:{args.imap_port}: {e}")

    counts = {"scanned": 0, "copy": 0, "direct": 0, "cloudflare": 0, "duplicate": 0,
              "imported": 0, "would_import": 0, "guessed": 0}
    dest = {}
    boxes = jmap.mailboxes()
    known = jmap.message_ids()
    role = {b.get("role"): name for name, b in boxes.items() if b.get("role")}
    if "junk" not in role:
        die("the account has no Junk mailbox")

    criteria = ["BEFORE", imap_date(args.until)]
    if args.since:
        criteria += ["SINCE", imap_date(args.since)]

    for folder, is_spam in ((args.all_mailbox, False), (args.spam_mailbox, True)):
        typ, _ = imap.select(imap_quote(folder), readonly=True)
        if typ != "OK":
            die(f"no folder {folder!r} in Gmail")
        typ, data = imap.uid("SEARCH", *criteria)
        if typ != "OK":
            die(f"IMAP SEARCH: {typ}")
        uids = data[0].split() if data and data[0] else []
        uids = [u.decode() for u in uids]
        for i in range(0, len(uids), BATCH):
            meta = fetch_meta(imap, uids[i:i + BATCH])
            for uid in uids[i:i + BATCH]:
                if uid not in meta:
                    continue
                flags, date, headers = meta[uid]
                counts["scanned"] += 1
                kind, address, guessed = classify(headers, args.relay)
                counts[kind] += 1
                if kind != "cloudflare":
                    continue
                message_id = message_id_of(headers)
                if message_id and message_id in known:
                    counts["duplicate"] += 1
                    continue
                if message_id:
                    known.add(message_id)
                cat = category_of(address)
                keywords = [MARK]
                if is_spam:
                    target = [role["junk"]]
                    label = "Junk"
                else:
                    if cat:
                        keywords.append(f"$cat_{cat}")
                    if cat and f"Categories/{cat}" in boxes:
                        target = [f"Categories/{cat}"] + ([role["inbox"]] if args.inbox and "inbox" in role else [])
                        label = f"Categories/{cat}"
                    elif cat:
                        target = [f"Unregistered/{cat}"]
                        label = f"Unregistered/{cat}"
                    else:
                        target = ["Unregistered"]
                        label = "Unregistered"
                if guessed:
                    keywords.append(GUESS)
                    counts["guessed"] += 1
                if "\\Seen" in flags:
                    keywords.append("$seen")
                if "\\Flagged" in flags:
                    keywords.append("$flagged")
                dest[label] = dest.get(label, 0) + 1
                if args.dry_run:
                    counts["would_import"] += 1
                    continue
                ids = []
                for path in target:
                    if path not in boxes:
                        jmap.ensure_mailbox(path)
                        boxes = jmap.mailboxes()
                    ids.append(boxes[path]["id"])
                jmap.import_message(fetch_body(imap, uid), ids, keywords, received_at(date))
                counts["imported"] += 1
                if counts["imported"] % 100 == 0:
                    print(f"... {counts['imported']} imported", file=sys.stderr)
        imap.close()
    imap.logout()
    print(json.dumps({"dry_run": args.dry_run, **counts, "by_mailbox": dict(sorted(dest.items()))}, indent=1))


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--account", required=True, help="Stalwart login")
    p.add_argument("--gmail", help="Gmail address (IMAP login)")
    p.add_argument("--jmap", default="http://127.0.0.1:8180", help="Stalwart's HTTP listener")
    p.add_argument("--imap-host", default="imap.gmail.com")
    p.add_argument("--imap-port", type=int, default=993)
    p.add_argument("--cafile", help="CA certificate for IMAP (tests)")
    p.add_argument("--all-mailbox", default="[Gmail]/All Mail")
    p.add_argument("--spam-mailbox", default="[Gmail]/Spam")
    p.add_argument("--since", help="YYYY-MM-DD: only mail received on or after this day (default: all)")
    p.add_argument("--until", default="2026-12-12",
                   help="YYYY-MM-DD: only mail received before this day (default: the day after the MX moved)")
    p.add_argument("--relay", default=r"cloudflare\.net",
                   help="regular expression for the first hop's host (Cloudflare Email Routing)")
    p.add_argument("--inbox", action="store_true",
                   help="registered categories also go to Inbox (default: Categories/<cat> only)")
    p.add_argument("--dry-run", action="store_true", help="count only, change nothing")
    p.add_argument("--undo", action="store_true", help=f"delete every message with {MARK}")
    p.add_argument("--yes", action="store_true", help="with --undo: really delete")
    args = p.parse_args()

    if args.undo:
        jmap = Jmap(args.jmap, args.account, read_secret("Stalwart password: "))
        ids = jmap.marked()
        if args.yes:
            jmap.destroy(ids)
        print(json.dumps({"undo": True, "marked": len(ids), "deleted": len(ids) if args.yes else 0}))
        return
    if not args.gmail:
        die("--gmail is required")
    for value in (args.until, args.since):
        if value:
            try:
                datetime.date.fromisoformat(value)
            except ValueError:
                die(f"not a date (YYYY-MM-DD): {value}")
    gmail_password = read_secret("Gmail app password: ")
    jmap = Jmap(args.jmap, args.account, read_secret("Stalwart password: "))
    run_import(args, gmail_password, jmap)


if __name__ == "__main__":
    main()
