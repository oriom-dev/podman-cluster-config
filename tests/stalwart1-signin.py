"""Sign in to Stalwart 1.x the way the webmail does (authorization code with PKCE),
without a browser: POST /api/auth (what Stalwart's /login page sends), then
/auth/token. Prints one JSON line.

usage: stalwart1-signin.py BASE CLIENT_ID REDIRECT_URI USER PASSWORD [TOTP_SECRET|-] [--no-mfa]

With SIGNIN_ACCESS=1 in the environment, the access token is printed ("access") and
the refresh token is neither used nor revoked.

With TOTP_SECRET (base32), the first try is without the code and must answer
mfaRequired; the code is then computed (RFC 6238) and sent as mfaToken.
"""
import base64, hashlib, hmac, json, os, ssl, struct, sys, time, urllib.parse, urllib.request

base, client_id, redirect_uri, user, password = sys.argv[1:6]
totp_secret = sys.argv[6] if len(sys.argv) > 6 and sys.argv[6] != "-" else None
ctx = ssl._create_unverified_context()

# CONNECT_TO=ADDR: connect to ADDR whatever the host name resolves to (as curl
# --resolve), so that Caddy sees a client that is not on a loopback address.
if os.environ.get("CONNECT_TO"):
    import socket
    _real = socket.getaddrinfo
    host = urllib.parse.urlsplit(base).hostname
    socket.getaddrinfo = lambda h, *a, **k: _real(os.environ["CONNECT_TO"] if h == host else h, *a, **k)


def post(path, body, form=False):
    data = urllib.parse.urlencode(body).encode() if form else json.dumps(body).encode()
    req = urllib.request.Request(base + path, data=data, method="POST")
    req.add_header("Content-Type", "application/x-www-form-urlencoded" if form else "application/json")
    try:
        with urllib.request.urlopen(req, timeout=30, context=ctx) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, json.loads(raw)
        except ValueError:
            return e.code, raw.decode(errors="replace")[:200]


def totp(secret):
    key = base64.b32decode(secret.upper() + "=" * (-len(secret) % 8))
    mac = hmac.new(key, struct.pack(">Q", int(time.time()) // 30), hashlib.sha1).digest()
    off = mac[-1] & 0x0F
    return "%06d" % ((struct.unpack(">I", mac[off:off + 4])[0] & 0x7FFFFFFF) % 1000000)


verifier = base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()
challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
state = base64.urlsafe_b64encode(os.urandom(12)).rstrip(b"=").decode()
query = urllib.parse.urlencode({
    "response_type": "code", "client_id": client_id, "redirect_uri": redirect_uri,
    "scope": "openid urn:ietf:params:oauth:scope:mail", "state": state,
    "code_challenge": challenge, "code_challenge_method": "S256",
})
out = {}

login = {"type": "authCode", "accountName": user, "accountSecret": password, "query": query}
status, res = post("/api/auth", login)
out["first"] = res.get("type") if isinstance(res, dict) else (status, res)
if totp_secret:
    login["mfaToken"] = totp(totp_secret)
    status, res = post("/api/auth", login)
if isinstance(res, dict) and res.get("type") == "consentRequired":
    out["consent"] = True
    status, res = post("/api/auth", {"type": "authConsent", "token": res["token"], "query": query, "consent": True})
out["login"] = res.get("type") if isinstance(res, dict) else (status, res)
location = res.get("location") if isinstance(res, dict) else None
if location:
    params = urllib.parse.parse_qs(urllib.parse.urlsplit(location).query)
    out["redirect"] = location.split("?")[0]
    out["state_ok"] = params.get("state") == [state]
    status, tok = post("/auth/token", {
        "grant_type": "authorization_code", "code": params["code"][0], "client_id": client_id,
        "redirect_uri": redirect_uri, "code_verifier": verifier}, form=True)
    out["token_status"] = status
    access = tok.get("access_token") if isinstance(tok, dict) else None
    out["refresh"] = bool(isinstance(tok, dict) and tok.get("refresh_token"))
    if access:
        req = urllib.request.Request(base + "/jmap/session")
        req.add_header("Authorization", "Bearer " + access)
        with urllib.request.urlopen(req, timeout=30, context=ctx) as r:
            out["username"] = json.loads(r.read()).get("username")
        # A wrong verifier must not get a token (PKCE).
        status, _ = post("/auth/token", {
            "grant_type": "authorization_code", "code": params["code"][0], "client_id": client_id,
            "redirect_uri": redirect_uri, "code_verifier": verifier + "x"}, form=True)
        out["reuse_status"] = status
        refresh = tok.get("refresh_token")
        if os.environ.get("SIGNIN_ACCESS"):
            # Hand the access token on (for the next step of a test) instead of
            # refreshing and revoking.
            out["access"] = access
        elif refresh:
            # As the webmail does: refresh with client_id (1.x requires it),
            # then revoke at logout; the revoked token must not refresh again.
            status, tok2 = post("/auth/token", {
                "grant_type": "refresh_token", "refresh_token": refresh, "client_id": client_id}, form=True)
            out["refresh_status"] = status
            out["refresh_access"] = bool(isinstance(tok2, dict) and tok2.get("access_token"))
            if isinstance(tok2, dict) and tok2.get("refresh_token"):
                refresh = tok2["refresh_token"]
            status, _ = post("/auth/revoke", {"token": refresh, "client_id": client_id}, form=True)
            out["revoke_status"] = status
            status, _ = post("/auth/token", {
                "grant_type": "refresh_token", "refresh_token": refresh, "client_id": client_id}, form=True)
            out["after_revoke_status"] = status
print(json.dumps(out))
