"""oriom-mail-session: the webmail's sign-in gateway (a backend for frontend) at
https://mail.oriom.dev/session/*. See README.md ("Sign-in with Kanidm").

The browser signs in on Kanidm's own pages (auth.oriom.dev), never on this origin.
This service is the confidential OAuth2 client `oriom-mail` (client secret, PKCE
S256); it keeps the refresh token and gives the page only a short access token,
which the page sends to JMAP as `Authorization: Bearer` (Stalwart checks it against
Kanidm: the OIDC directory).

  GET  /session/login     new state, nonce and PKCE verifier; redirect to Kanidm.
  GET  /session/callback  check state (bound to this browser by a cookie), trade the
                          code, start a session; redirect to /.
  POST /session/token     an access token for the session (refreshed when needed).
  POST /session/logout    revoke the refresh token at Kanidm, end the session.

Cookies: `__Host-` names, HttpOnly, Secure, SameSite=Lax, Path=/.
- __Host-oriom-mail-login: one sign-in in progress (10 minutes, used once).
- __Host-oriom-mail-session: the session, 30 days at most; it ends after 14 days
  without use (checked here; the cookie itself only carries the 30 days).

The session id in the cookie is random (32 bytes); the database (SQLite, this
service's state directory only) keeps its SHA-256 and the refresh and access tokens
encrypted with a key derived from the session id (AES-256-GCM), so the database
alone (a copy, a backup) opens no session. POSTs need the page's own Origin and the
header X-Oriom-Session: 1 (a cross-site page cannot send it without CORS, which this
service never allows). Tokens, codes and cookies are never logged.

Configuration (environment): OIDC_ISSUER, OIDC_CLIENT_ID, OIDC_SCOPES, PUBLIC_ORIGIN,
LISTEN_PORT, SESSION_DB, SESSION_MAX_AGE, SESSION_IDLE (seconds); the client secret
is the systemd credential mail-session-oidc-secret.
"""

import base64
import hashlib
import hmac
import json
import os
import secrets
import sqlite3
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

ISSUER = os.environ["OIDC_ISSUER"].rstrip("/")
CLIENT_ID = os.environ["OIDC_CLIENT_ID"]
SCOPES = os.environ.get("OIDC_SCOPES", "openid")
PUBLIC_ORIGIN = os.environ["PUBLIC_ORIGIN"].rstrip("/")
REDIRECT_URI = PUBLIC_ORIGIN + "/session/callback"
LISTEN_PORT = int(os.environ.get("LISTEN_PORT", "8190"))
DB_PATH = os.environ["SESSION_DB"]
MAX_AGE = int(os.environ.get("SESSION_MAX_AGE", str(30 * 86400)))
IDLE = int(os.environ.get("SESSION_IDLE", str(14 * 86400)))
LOGIN_MAX_AGE = 600
# An access token with less than this left is refreshed before it is handed out
# (seconds; tests set it above the token's lifetime to refresh every time).
MIN_TOKEN_LEFT = int(os.environ.get("TOKEN_MIN_LEFT", "120"))

SESSION_COOKIE = "__Host-oriom-mail-session"
LOGIN_COOKIE = "__Host-oriom-mail-login"


def read_secret():
    path = os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "mail-session-oidc-secret")
    with open(path, encoding="utf-8") as f:
        value = f.read().strip()
    if not value:
        sys.exit("mail-session-oidc-secret is empty")
    return value


CLIENT_SECRET = read_secret()
TLS = ssl.create_default_context()


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def b64url_decode(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


# --- Kanidm (OIDC provider) ---

_discovery = {"doc": None, "at": 0.0}
_discovery_lock = threading.Lock()


def discovery():
    """The provider's metadata, read again after an hour (or after a failure)."""
    with _discovery_lock:
        if _discovery["doc"] is None or time.time() - _discovery["at"] > 3600:
            url = ISSUER + "/.well-known/openid-configuration"
            with urllib.request.urlopen(url, timeout=15, context=TLS) as r:
                doc = json.load(r)
            if doc.get("issuer", "").rstrip("/") != ISSUER:
                raise RuntimeError("issuer in the provider metadata does not match")
            _discovery.update(doc=doc, at=time.time())
        return _discovery["doc"]


class ProviderError(Exception):
    def __init__(self, status, error):
        super().__init__(f"{status} {error}")
        self.status = status
        self.error = error


def provider_post(endpoint, form):
    """POST a form to the provider with HTTP Basic client authentication."""
    creds = f"{urllib.parse.quote(CLIENT_ID, safe='')}:{urllib.parse.quote(CLIENT_SECRET, safe='')}"
    req = urllib.request.Request(
        endpoint,
        data=urllib.parse.urlencode(form).encode(),
        method="POST",
        headers={
            "Content-Type": "application/x-www-form-urlencoded",
            "Accept": "application/json",
            "Authorization": "Basic " + base64.b64encode(creds.encode()).decode(),
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=20, context=TLS) as r:
            body = r.read()
            return json.loads(body) if body else {}
    except urllib.error.HTTPError as e:
        try:
            error = json.loads(e.read()).get("error", "")
        except Exception:
            error = ""
        raise ProviderError(e.code, str(error)[:80]) from None


def check_id_token(id_token, nonce):
    """Claims of the ID token from the token endpoint (received directly over TLS
    from the provider, OIDC Core 3.1.3.7: iss, aud, azp, exp and nonce are
    checked; the signature is left to TLS)."""
    try:
        claims = json.loads(b64url_decode(id_token.split(".")[1]))
    except Exception:
        raise ValueError("unreadable ID token") from None
    aud = claims.get("aud")
    auds = aud if isinstance(aud, list) else [aud]
    if claims.get("iss", "").rstrip("/") != ISSUER:
        raise ValueError("ID token: issuer")
    if CLIENT_ID not in auds or (len(auds) > 1 and claims.get("azp") != CLIENT_ID):
        raise ValueError("ID token: audience")
    if not isinstance(claims.get("exp"), (int, float)) or claims["exp"] < time.time() - 60:
        raise ValueError("ID token: expired")
    if not hmac.compare_digest(str(claims.get("nonce", "")), nonce):
        raise ValueError("ID token: nonce")
    return claims


# --- Storage ---

_db_lock = threading.Lock()
_db = sqlite3.connect(DB_PATH, check_same_thread=False, isolation_level=None)
_db.execute("PRAGMA journal_mode=WAL")
_db.execute("""CREATE TABLE IF NOT EXISTS logins (
    id TEXT PRIMARY KEY, browser TEXT NOT NULL, verifier TEXT NOT NULL,
    nonce TEXT NOT NULL, created REAL NOT NULL)""")
_db.execute("""CREATE TABLE IF NOT EXISTS sessions (
    id TEXT PRIMARY KEY, created REAL NOT NULL, last_used REAL NOT NULL,
    subject TEXT NOT NULL, tokens BLOB NOT NULL)""")
# Sessions are refreshed one at a time: Kanidm rotates refresh tokens, and two
# refreshes with the same token would end the session.
_refresh_lock = threading.Lock()


def seal(session_id, data):
    key = hashlib.sha256(b"oriom-mail-session tokens\0" + session_id.encode()).digest()
    nonce = secrets.token_bytes(12)
    return nonce + AESGCM(key).encrypt(nonce, json.dumps(data).encode(), b"tokens")


def unseal(session_id, blob):
    key = hashlib.sha256(b"oriom-mail-session tokens\0" + session_id.encode()).digest()
    return json.loads(AESGCM(key).decrypt(blob[:12], blob[12:], b"tokens"))


def sweep():
    now = time.time()
    with _db_lock:
        _db.execute("DELETE FROM logins WHERE created < ?", (now - LOGIN_MAX_AGE,))
        _db.execute("DELETE FROM sessions WHERE created < ? OR last_used < ?", (now - MAX_AGE, now - IDLE))


# --- HTTP ---

def cookie_header(name, value, max_age):
    return f"{name}={value}; Max-Age={max_age}; Path=/; Secure; HttpOnly; SameSite=Lax"


class Handler(BaseHTTPRequestHandler):
    server_version = "oriom-mail-session"
    sys_version = ""

    def log_message(self, fmt, *args):
        # Only the path, never the query (code, state).
        log(f"{self.command} {self.path.split('?', 1)[0]} {args[1] if len(args) > 1 else ''}")

    def cookies(self):
        out = {}
        for part in self.headers.get("Cookie", "").split(";"):
            if "=" in part:
                k, v = part.strip().split("=", 1)
                out.setdefault(k, v)
        return out

    def send(self, status, body=b"", ctype="text/plain; charset=utf-8", headers=()):
        self.send_response(status)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def redirect(self, location, headers=()):
        self.send(303, headers=[("Location", location), *headers])

    def json(self, status, data, headers=()):
        self.send(status, json.dumps(data).encode(), "application/json", headers)

    # GET

    def do_GET(self):
        path, _, query = self.path.partition("?")
        if path == "/session/login":
            return self.login()
        if path == "/session/callback":
            return self.callback(urllib.parse.parse_qs(query))
        self.send(404, b"not found")

    def login(self):
        try:
            authorize = discovery()["authorization_endpoint"]
        except Exception as e:
            log(f"login: provider metadata unavailable: {type(e).__name__}")
            return self.redirect("/?signin=unavailable")
        sweep()
        state = secrets.token_urlsafe(24)
        browser = secrets.token_urlsafe(24)
        verifier = secrets.token_urlsafe(48)
        nonce = secrets.token_urlsafe(24)
        with _db_lock:
            _db.execute("INSERT INTO logins VALUES (?, ?, ?, ?, ?)",
                        (digest(state), digest(browser), verifier, nonce, time.time()))
        challenge = b64url(hashlib.sha256(verifier.encode()).digest())
        query = urllib.parse.urlencode({
            "response_type": "code",
            "client_id": CLIENT_ID,
            "redirect_uri": REDIRECT_URI,
            "scope": SCOPES,
            "state": state,
            "nonce": nonce,
            "code_challenge": challenge,
            "code_challenge_method": "S256",
        })
        self.redirect(f"{authorize}?{query}",
                      [("Set-Cookie", cookie_header(LOGIN_COOKIE, browser, LOGIN_MAX_AGE))])

    def callback(self, q):
        clear_login = ("Set-Cookie", cookie_header(LOGIN_COOKIE, "", 0))
        state = (q.get("state") or [""])[0]
        browser = self.cookies().get(LOGIN_COOKIE, "")
        row = None
        if state and browser:
            with _db_lock:
                row = _db.execute("SELECT browser, verifier, nonce, created FROM logins WHERE id = ?",
                                  (digest(state),)).fetchone()
                if row is not None and hmac.compare_digest(row[0], digest(browser)):
                    # Used once, whatever happens next. Another browser's request does
                    # not use it up.
                    _db.execute("DELETE FROM logins WHERE id = ?", (digest(state),))
                else:
                    row = None
        if row is None or time.time() - row[3] > LOGIN_MAX_AGE:
            log("callback: unknown, expired or foreign sign-in")
            return self.redirect("/?signin=failed", [clear_login])
        code = (q.get("code") or [""])[0]
        if not code:
            log(f"callback: provider returned {str((q.get('error') or [''])[0])[:40]}")
            return self.redirect("/?signin=failed", [clear_login])
        try:
            tokens = provider_post(discovery()["token_endpoint"], {
                "grant_type": "authorization_code",
                "code": code,
                "redirect_uri": REDIRECT_URI,
                "code_verifier": row[1],
            })
            claims = check_id_token(tokens.get("id_token", ""), row[2])
            if not tokens.get("access_token") or not tokens.get("refresh_token"):
                raise ValueError("no access or refresh token")
        except (ProviderError, ValueError, KeyError, OSError) as e:
            log(f"callback: code exchange failed: {e}")
            return self.redirect("/?signin=failed", [clear_login])

        session_id = secrets.token_urlsafe(32)
        now = time.time()
        data = {
            "refresh_token": tokens["refresh_token"],
            "access_token": tokens["access_token"],
            "expires_at": now + int(tokens.get("expires_in") or 300),
        }
        with _db_lock:
            _db.execute("INSERT INTO sessions VALUES (?, ?, ?, ?, ?)",
                        (digest(session_id), now, now, str(claims.get("sub", "")), seal(session_id, data)))
        log(f"session started for {str(claims.get('sub', ''))[:64]}")
        self.redirect("/", [clear_login, ("Set-Cookie", cookie_header(SESSION_COOKIE, session_id, MAX_AGE))])

    # POST

    def same_origin(self):
        return (self.headers.get("Origin") == PUBLIC_ORIGIN
                and self.headers.get("X-Oriom-Session") == "1")

    def do_POST(self):
        path = self.path.split("?", 1)[0]
        if path not in ("/session/token", "/session/logout"):
            return self.send(404, b"not found")
        if not self.same_origin():
            return self.send(403, b"forbidden")
        length = int(self.headers.get("Content-Length") or 0)
        if length > 4096:
            return self.send(413, b"too large")
        self.rfile.read(length)
        if path == "/session/token":
            return self.token()
        return self.logout()

    def load_session(self):
        session_id = self.cookies().get(SESSION_COOKIE, "")
        if not session_id:
            return None, None, None
        with _db_lock:
            row = _db.execute("SELECT created, last_used, tokens FROM sessions WHERE id = ?",
                              (digest(session_id),)).fetchone()
        if row is None:
            return session_id, None, None
        now = time.time()
        if now - row[0] > MAX_AGE or now - row[1] > IDLE:
            self.drop(session_id)
            return session_id, None, None
        try:
            return session_id, row, unseal(session_id, row[2])
        except Exception:
            self.drop(session_id)
            return session_id, None, None

    @staticmethod
    def drop(session_id):
        with _db_lock:
            _db.execute("DELETE FROM sessions WHERE id = ?", (digest(session_id),))

    def token(self):
        clear = ("Set-Cookie", cookie_header(SESSION_COOKIE, "", 0))
        with _refresh_lock:
            session_id, row, data = self.load_session()
            if data is None:
                return self.json(401, {"error": "no_session"}, [clear] if session_id else [])
            now = time.time()
            if data["expires_at"] - now < MIN_TOKEN_LEFT:
                try:
                    tokens = provider_post(discovery()["token_endpoint"], {
                        "grant_type": "refresh_token",
                        "refresh_token": data["refresh_token"],
                    })
                    if not tokens.get("access_token"):
                        raise ValueError("no access token")
                except ProviderError as e:
                    if e.status in (400, 401):
                        # invalid_grant: the Kanidm session ended (expiry, revoked).
                        log(f"token: refresh refused ({e.error}); session ended")
                        self.drop(session_id)
                        return self.json(401, {"error": "session_ended"}, [clear])
                    log(f"token: refresh failed: {e}")
                    return self.json(502, {"error": "provider"})
                except (ValueError, KeyError, OSError) as e:
                    log(f"token: refresh failed: {type(e).__name__}")
                    return self.json(502, {"error": "provider"})
                data = {
                    "refresh_token": tokens.get("refresh_token") or data["refresh_token"],
                    "access_token": tokens["access_token"],
                    "expires_at": now + int(tokens.get("expires_in") or 300),
                }
            with _db_lock:
                _db.execute("UPDATE sessions SET last_used = ?, tokens = ? WHERE id = ?",
                            (now, seal(session_id, data), digest(session_id)))
        self.json(200, {"access_token": data["access_token"],
                        "expires_in": max(int(data["expires_at"] - now), 1)})

    def logout(self):
        clear = ("Set-Cookie", cookie_header(SESSION_COOKIE, "", 0))
        with _refresh_lock:
            session_id, _, data = self.load_session()
            if session_id:
                self.drop(session_id)
        if data is not None:
            try:
                endpoint = discovery().get("revocation_endpoint")
                if endpoint:
                    provider_post(endpoint, {"token": data["refresh_token"],
                                             "token_type_hint": "refresh_token"})
                    log("refresh token revoked")
                else:
                    log("logout: the provider has no revocation endpoint")
            except (ProviderError, OSError, KeyError) as e:
                log(f"logout: revocation failed: {e}")
            log("session ended (logout)")
        self.send(204, headers=[clear])


def main():
    sweep()
    httpd = ThreadingHTTPServer(("127.0.0.1", LISTEN_PORT), Handler)
    httpd.daemon_threads = True
    log(f"listening on 127.0.0.1:{LISTEN_PORT} for {PUBLIC_ORIGIN}, issuer {ISSUER}")
    httpd.serve_forever()


if __name__ == "__main__":
    main()
