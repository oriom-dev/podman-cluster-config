"""Act as the browser for the webmail's sign-in through the gateway (tests/mail-session.nix):
https://mail.oriom.dev/session/* and Kanidm's pages at https://auth.oriom.dev, cookies
kept in a JSON file. Kanidm's sign-in page is driven through its JSON API (what its
page sends), with a password.

usage (KANIDM_PASSWORD in the environment for login):
  mail-session-flow.py login JAR USER         sign in; prints the cookies set
  mail-session-flow.py login-stop JAR         start a sign-in, stop at Kanidm; prints the callback URL
                                              (after USER has signed in) without visiting it
  mail-session-flow.py visit JAR URL          GET URL with JAR's cookies; prints status and Location
  mail-session-flow.py token JAR [MODE]       POST /session/token; MODE: ok (default), no-origin,
                                              other-origin, no-header
  mail-session-flow.py logout JAR             POST /session/logout
  mail-session-flow.py jmap TOKEN             GET /jmap/session with the bearer token
  mail-session-flow.py get PATH [METHOD]      status of PATH on mail.oriom.dev (no cookies)

The connection to mail.oriom.dev goes to CONNECT_TO when set (not a loopback
address: Stalwart refuses a loopback X-Forwarded-For).
"""
import http.cookies
import json
import os
import socket
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request

MAIL = "https://mail.oriom.dev"
AUTH = "https://auth.oriom.dev"

if os.environ.get("CONNECT_TO"):
    _real = socket.getaddrinfo
    socket.getaddrinfo = lambda h, *a, **k: _real(os.environ["CONNECT_TO"] if h == "mail.oriom.dev" else h, *a, **k)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


opener = urllib.request.build_opener(
    urllib.request.HTTPSHandler(context=ssl.create_default_context()), NoRedirect())


def load(jar):
    try:
        with open(jar) as f:
            return json.load(f)
    except FileNotFoundError:
        return {}


def save(jar, cookies):
    with open(jar, "w") as f:
        json.dump(cookies, f)


def request(method, url, jar=None, headers=None, body=None):
    headers = dict(headers or {})
    host = urllib.parse.urlsplit(url).hostname
    cookies = load(jar) if jar else {}
    mine = {k: v["value"] for k, v in cookies.items() if v["host"] == host}
    if mine:
        headers["Cookie"] = "; ".join(f"{k}={v}" for k, v in mine.items())
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        resp = opener.open(req, timeout=60)
    except urllib.error.HTTPError as e:
        resp = e
    set_cookies = resp.headers.get_all("Set-Cookie") or []
    if jar:
        for raw in set_cookies:
            c = http.cookies.SimpleCookie()
            c.load(raw)
            for name, morsel in c.items():
                if morsel["max-age"] == "0":
                    cookies.pop(name, None)
                else:
                    cookies[name] = {"value": morsel.value, "host": host}
        save(jar, cookies)
    return resp.status, resp.headers, resp.read(), set_cookies


def kanidm_bearer(user):
    """Sign in to Kanidm as USER with KANIDM_PASSWORD (its JSON API)."""
    password = os.environ["KANIDM_PASSWORD"]
    s, h, b, _ = request("POST", AUTH + "/v1/auth",
                         body={"step": {"init2": {"username": user, "issue": "token", "privileged": False}}})
    assert s == 200, (s, b)
    sess = {"X-KANIDM-AUTH-SESSION-ID": h.get("X-KANIDM-AUTH-SESSION-ID")}
    s, _, b, _ = request("POST", AUTH + "/v1/auth", headers=sess, body={"step": {"begin": "password"}})
    assert s == 200, (s, b)
    s, _, b, _ = request("POST", AUTH + "/v1/auth", headers=sess, body={"step": {"cred": {"password": password}}})
    assert s == 200, (s, b)
    state = json.loads(b)["state"]
    assert "success" in state, state
    return {"Authorization": "Bearer " + state["success"]}


def to_kanidm(jar, user):
    """/session/login, then Kanidm's authorisation as USER; returns (login Location, callback URL)."""
    s, h, b, set_cookies = request("GET", MAIL + "/session/login", jar)
    assert s == 303, (s, b)
    location = h["Location"]
    q = urllib.parse.parse_qs(urllib.parse.urlsplit(location).query)
    bearer = kanidm_bearer(user)
    s, h, b, _ = request("GET", AUTH + "/oauth2/authorise?" + urllib.parse.urlencode({k: v[0] for k, v in q.items()}),
                         headers=bearer)
    if s == 200:
        reply = json.loads(b)
        assert "ConsentRequested" in reply, reply
        s, h, b, _ = request("GET", AUTH + "/oauth2/authorise/permit?"
                             + urllib.parse.urlencode({"token": reply["ConsentRequested"]["consent_token"]}),
                             headers=bearer)
    assert s == 302, (s, b)
    return location, set_cookies, h["Location"]


cmd = sys.argv[1]
if cmd == "login":
    jar, user = sys.argv[2:4]
    location, login_cookies, callback = to_kanidm(jar, user)
    s, h, b, set_cookies = request("GET", callback, jar)
    print(json.dumps({"login_location": location, "login_set_cookie": login_cookies,
                      "callback": callback.split("?")[0], "status": s, "location": h.get("Location"),
                      "set_cookie": set_cookies}))
elif cmd == "login-stop":
    jar, user = sys.argv[2:4]
    _, _, callback = to_kanidm(jar, user)
    print(callback)
elif cmd == "visit":
    jar, url = sys.argv[2:4]
    s, h, b, set_cookies = request("GET", url, jar)
    print(json.dumps({"status": s, "location": h.get("Location"), "set_cookie": set_cookies}))
elif cmd in ("token", "logout"):
    jar = sys.argv[2]
    mode = sys.argv[3] if len(sys.argv) > 3 else "ok"
    headers = {"Origin": MAIL, "X-Oriom-Session": "1"}
    if mode == "no-origin":
        del headers["Origin"]
    elif mode == "other-origin":
        headers["Origin"] = "https://evil.example"
    elif mode == "no-header":
        del headers["X-Oriom-Session"]
    s, h, b, set_cookies = request("POST", f"{MAIL}/session/{cmd}", jar, headers=headers)
    try:
        body = json.loads(b)
    except ValueError:
        body = b.decode(errors="replace")[:200]
    print(json.dumps({"status": s, "body": body, "set_cookie": set_cookies,
                      "cache_control": h.get("Cache-Control")}))
elif cmd == "jmap":
    s, h, b, _ = request("GET", MAIL + "/jmap/session", headers={"Authorization": "Bearer " + sys.argv[2]})
    body = json.loads(b) if s == 200 else b.decode(errors="replace")[:200]
    print(json.dumps({"status": s, "username": body.get("username") if isinstance(body, dict) else None}))
elif cmd == "get":
    method = sys.argv[3] if len(sys.argv) > 3 else "GET"
    s, h, b, _ = request(method, MAIL + sys.argv[2], body={} if method == "POST" else None)
    print(json.dumps({"status": s}))
