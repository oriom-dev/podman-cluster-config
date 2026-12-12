"""Authorization code flow with PKCE against Kanidm, as a public OAuth2 client would.

The browser part (login, consent) is done through Kanidm's JSON API with the same
requests its web UI makes: /v1/auth for a session token, then /oauth2/authorise and
/oauth2/authorise/permit with that token. Everything goes through Caddy
(https://auth.oriom.dev), and TLS is verified against the system trust store.

usage: kanidm-oauth2-flow.py <base-url> <client-id> <redirect-uri> <username>
The password is read from the KANIDM_PASSWORD environment variable.
"""

import base64
import hashlib
import json
import os
import secrets
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request

base, client_id, redirect_uri, username = sys.argv[1:5]
password = os.environ["KANIDM_PASSWORD"]
ctx = ssl.create_default_context()


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


opener = urllib.request.build_opener(
    urllib.request.HTTPSHandler(context=ctx), NoRedirect()
)


def request(method, path, body=None, headers=None, form=False):
    headers = dict(headers or {})
    data = None
    if body is not None:
        if form:
            data = urllib.parse.urlencode(body).encode()
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        else:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
    req = urllib.request.Request(base + path, data=data, headers=headers, method=method)
    try:
        resp = opener.open(req)
    except urllib.error.HTTPError as e:
        resp = e
    # resp.headers looks names up case-insensitively (Caddy rewrites their case).
    return resp.status, resp.headers, resp.read()


# 1. Sign in (password) for a session token.
status, headers, body = request(
    "POST", "/v1/auth",
    {"step": {"init2": {"username": username, "issue": "token", "privileged": False}}},
)
assert status == 200, (status, body)
session_id = headers.get("X-KANIDM-AUTH-SESSION-ID")
assert session_id, dict(headers)
session = {"X-KANIDM-AUTH-SESSION-ID": session_id}
status, _, body = request("POST", "/v1/auth", {"step": {"begin": "password"}}, session)
assert status == 200, (status, body)
status, _, body = request("POST", "/v1/auth", {"step": {"cred": {"password": password}}}, session)
assert status == 200, (status, body)
state = json.loads(body)["state"]
assert "success" in state, state
bearer = {"Authorization": "Bearer " + state["success"]}
print("signed in as", username)

# 2. Authorization request with PKCE (S256).
verifier = secrets.token_urlsafe(48)
challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
oauth_state = secrets.token_urlsafe(16)
query = {
    "response_type": "code",
    "client_id": client_id,
    "redirect_uri": redirect_uri,
    "scope": "openid email profile",
    "state": oauth_state,
    "code_challenge": challenge,
    "code_challenge_method": "S256",
}

# A public client without PKCE is refused.
no_pkce = {k: v for k, v in query.items() if not k.startswith("code_challenge")}
status, _, body = request("GET", "/oauth2/authorise?" + urllib.parse.urlencode(no_pkce), headers=bearer)
assert status >= 400, ("authorise without PKCE was accepted", status, body)
print("authorise without PKCE refused:", status)

status, _, body = request("GET", "/oauth2/authorise?" + urllib.parse.urlencode(query), headers=bearer)
assert status == 200, (status, body)
consent = json.loads(body)
assert "ConsentRequested" in consent, consent
consent_token = consent["ConsentRequested"]["consent_token"]

# 3. Consent: a redirect to the client with the code and the state.
status, headers, body = request(
    "GET", "/oauth2/authorise/permit?" + urllib.parse.urlencode({"token": consent_token}),
    headers=bearer,
)
assert status == 302, (status, body)
location = headers.get("Location")
assert location.startswith(redirect_uri), location
params = urllib.parse.parse_qs(urllib.parse.urlparse(location).query)
assert params["state"] == [oauth_state], params
code = params["code"][0]
print("authorization code received")

# 4. Code exchange: a wrong verifier is refused, the right one gives tokens.
token_req = {
    "grant_type": "authorization_code",
    "code": code,
    "redirect_uri": redirect_uri,
    "client_id": client_id,
}
status, _, body = request("POST", "/oauth2/token", dict(token_req, code_verifier=verifier + "x"), form=True)
assert status == 400, ("wrong code_verifier was accepted", status, body)
print("wrong code_verifier refused:", status)

# The failed attempt does not consume a code in Kanidm, but ask for a fresh one anyway
# so the exchange below is independent of that behaviour.
# Consent was given above, so this time Kanidm redirects straight away (302).
status, headers, body = request("GET", "/oauth2/authorise?" + urllib.parse.urlencode(query), headers=bearer)
if status == 200:
    reply = json.loads(body)
    assert "ConsentRequested" in reply, reply
    status, headers, body = request(
        "GET", "/oauth2/authorise/permit?"
        + urllib.parse.urlencode({"token": reply["ConsentRequested"]["consent_token"]}),
        headers=bearer,
    )
assert status == 302, (status, body)
location = headers.get("Location")
code = urllib.parse.parse_qs(urllib.parse.urlparse(location).query)["code"][0]

status, _, body = request("POST", "/oauth2/token", dict(token_req, code=code, code_verifier=verifier), form=True)
assert status == 200, (status, body)
tokens = json.loads(body)
assert tokens["token_type"].lower() == "bearer", tokens
assert "id_token" in tokens and "access_token" in tokens, tokens.keys()

# The ID token is for this client and from the client's issuer.
payload = tokens["id_token"].split(".")[1]
claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
assert claims["iss"] == f"{base}/oauth2/openid/{client_id}", claims
assert claims["aud"] == client_id or client_id in claims["aud"], claims
print("tokens received; id_token sub:", claims["sub"])

# 5. The access token works at the userinfo endpoint.
status, _, body = request(
    "GET", f"/oauth2/openid/{client_id}/userinfo",
    headers={"Authorization": "Bearer " + tokens["access_token"]},
)
assert status == 200, (status, body)
userinfo = json.loads(body)
assert userinfo["sub"] == claims["sub"], userinfo
print("userinfo ok:", userinfo.get("preferred_username"))
print("OAUTH2-PKCE-FLOW-OK")
