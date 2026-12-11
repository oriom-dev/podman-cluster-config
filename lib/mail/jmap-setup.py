"""Activate the category Sieve script and create Categories/<name> mailboxes over JMAP.

Also moves the old Japanese-named mailbox "未登録" to "Unregistered" (mailbox names
are English only): renamed in place when "Unregistered" does not exist yet, otherwise
its messages and sub-mailboxes move into "Unregistered" and the empty old mailbox is
removed. Messages keep their keywords ($cat_<category>).

Used by bin/mail-setup.sh (through an SSH tunnel to Stalwart's 127.0.0.1:8180) and by
tests/mail.nix. Idempotent: an existing script named "oriom" is updated in place and
made active; existing mailboxes are left alone.

The password is read from the terminal (no echo), or from the first line of stdin
when stdin is not a terminal (tests). It is never taken from arguments or files.

    python3 jmap-setup.py --url http://127.0.0.1:8180 LOGIN [CATEGORY ...]
"""

import argparse
import base64
import getpass
import json
import re
import sys
import urllib.error
import urllib.request

SCRIPT_NAME = "oriom"
UNREGISTERED = "Unregistered"
OLD_UNREGISTERED = "未登録"
SCRIPT = b'require ["include"];\r\ninclude :global "oriom-categories";\r\n'
CORE = "urn:ietf:params:jmap:core"
MAIL = "urn:ietf:params:jmap:mail"
SIEVE = "urn:ietf:params:jmap:sieve"
# The category script derives categories as [a-z0-9]+ (oriom-ingest.sieve).
CATEGORY = re.compile(r"^[a-z0-9]+$")


class Client:
    def __init__(self, url, login, password):
        self.url = url.rstrip("/")
        token = base64.b64encode(f"{login}:{password}".encode()).decode()
        self.auth = "Basic " + token

    def request(self, method, path, body=None, ctype="application/json"):
        data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
        req = urllib.request.Request(self.url + path, data=data, method=method)
        req.add_header("Authorization", self.auth)
        if data is not None:
            req.add_header("Content-Type", ctype)
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                return json.loads(resp.read() or b"null")
        except urllib.error.HTTPError as e:
            if e.code == 401:
                sys.exit("error: login failed (wrong login or password)")
            sys.exit(f"error: {method} {path}: HTTP {e.code}")

    def call(self, using, calls):
        res = self.request("POST", "/jmap/", {"using": using, "methodCalls": calls})
        out = res["methodResponses"]
        for name, args, _ in out:
            if name == "error":
                sys.exit(f"error: JMAP: {args}")
        return out


def set_ok(resp, key, what):
    args = resp[1]
    failed = args.get("notCreated") or args.get("notUpdated") or args.get("notDestroyed")
    if failed:
        sys.exit(f"error: {what}: {failed}")
    return args.get(key, {})


def activate_sieve(c, acc):
    got = c.call([CORE, SIEVE], [["SieveScript/get", {"accountId": acc}, "0"]])[0][1]["list"]
    active = [s["name"] for s in got if s.get("isActive")]
    blob = c.request("POST", f"/jmap/upload/{acc}/", SCRIPT, ctype="application/sieve")["blobId"]
    mine = [s for s in got if s.get("name") == SCRIPT_NAME]
    if mine:
        sid = mine[0]["id"]
        args = {"accountId": acc, "update": {sid: {"blobId": blob}},
                "onSuccessActivateScript": sid}
        set_ok(c.call([CORE, SIEVE], [["SieveScript/set", args, "0"]])[0], "updated", "Sieve")
        verb = "updated"
    else:
        args = {"accountId": acc, "create": {"s": {"name": SCRIPT_NAME, "blobId": blob}},
                "onSuccessActivateScript": "#s"}
        set_ok(c.call([CORE, SIEVE], [["SieveScript/set", args, "0"]])[0], "created", "Sieve")
        verb = "created"
    others = [n for n in active if n != SCRIPT_NAME]
    print(f"sieve: script '{SCRIPT_NAME}' {verb} and active"
          + (f" (was active: {', '.join(others)}; now inactive)" if others else ""))


def mailboxes(c, acc):
    res = c.call([CORE, MAIL], [["Mailbox/get", {"accountId": acc,
                                                 "properties": ["name", "parentId"]}, "0"]])
    return res[0][1]["list"]


def migrate_unregistered(c, acc):
    boxes = mailboxes(c, acc)
    top = {b["name"]: b["id"] for b in boxes if not b.get("parentId")}
    old = top.get(OLD_UNREGISTERED)
    if not old:
        return
    new = top.get(UNREGISTERED)
    if not new:
        args = {"accountId": acc, "update": {old: {"name": UNREGISTERED}}}
        set_ok(c.call([CORE, MAIL], [["Mailbox/set", args, "0"]])[0], "updated", "Mailbox")
        print(f"mailbox: {OLD_UNREGISTERED} renamed to {UNREGISTERED} (contents unchanged)")
        return
    moved = 0
    while True:
        q = c.call([CORE, MAIL], [["Email/query", {"accountId": acc, "filter": {"inMailbox": old},
                                                   "limit": 200}, "0"]])[0][1]["ids"]
        if not q:
            break
        upd = {i: {f"mailboxIds/{old}": None, f"mailboxIds/{new}": True} for i in q}
        set_ok(c.call([CORE, MAIL], [["Email/set", {"accountId": acc, "update": upd}, "0"]])[0],
               "updated", "Email")
        moved += len(q)
    for b in boxes:
        if b.get("parentId") == old:
            args = {"accountId": acc, "update": {b["id"]: {"parentId": new}}}
            set_ok(c.call([CORE, MAIL], [["Mailbox/set", args, "0"]])[0], "updated", "Mailbox")
    args = {"accountId": acc, "destroy": [old], "onDestroyRemoveEmails": False}
    set_ok(c.call([CORE, MAIL], [["Mailbox/set", args, "0"]])[0], "destroyed", "Mailbox")
    print(f"mailbox: {OLD_UNREGISTERED} merged into {UNREGISTERED} ({moved} messages moved)")


def ensure_mailbox(c, acc, name, parent):
    for b in mailboxes(c, acc):
        if b["name"] == name and b.get("parentId") == parent:
            return b["id"], False
    args = {"accountId": acc, "create": {"m": {"name": name, "parentId": parent}}}
    created = set_ok(c.call([CORE, MAIL], [["Mailbox/set", args, "0"]])[0], "created", "Mailbox")
    return created["m"]["id"], True


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--url", default="http://127.0.0.1:8180")
    p.add_argument("login")
    p.add_argument("categories", nargs="*")
    a = p.parse_args()
    bad = [x for x in a.categories if not CATEGORY.match(x)]
    if bad:
        sys.exit(f"error: categories are lower-case letters and digits only: {' '.join(bad)}")

    if sys.stdin.isatty():
        password = getpass.getpass(f"Password for {a.login}: ")
    else:
        password = sys.stdin.readline().rstrip("\r\n")
    if not password:
        sys.exit("error: empty password")

    c = Client(a.url, a.login, password)
    session = c.request("GET", "/jmap/session")
    acc = session.get("primaryAccounts", {}).get(MAIL)
    if not acc:
        sys.exit("error: no mail account for this login")

    migrate_unregistered(c, acc)
    activate_sieve(c, acc)
    if a.categories:
        root, new = ensure_mailbox(c, acc, "Categories", None)
        print(f"mailbox: Categories {'created' if new else 'exists'}")
        for cat in dict.fromkeys(a.categories):
            _, new = ensure_mailbox(c, acc, cat, root)
            print(f"mailbox: Categories/{cat} {'created' if new else 'exists'}")


if __name__ == "__main__":
    main()
