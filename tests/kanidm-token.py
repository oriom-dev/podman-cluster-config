"""Print an OAuth2 access token from Kanidm for a public client (authorization code
with PKCE), signing in with a password through Kanidm's JSON API, as
kanidm-oauth2-flow.py does (that script checks the flow; this one only fetches a token
for other tests).

usage: kanidm-token.py <base-url> <client-id> <redirect-uri> <username> [scope ...]
The password is read from the KANIDM_PASSWORD environment variable. Prints the access
token on stdout, the token response's other fields on stderr.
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
scopes = sys.argv[5:] or ["openid", "email", "profile"]
password = os.environ["KANIDM_PASSWORD"]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


opener = urllib.request.build_opener(
    urllib.request.HTTPSHandler(context=ssl.create_default_context()), NoRedirect()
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
    return resp.status, resp.headers, resp.read()


status, headers, body = request(
    "POST", "/v1/auth",
    {"step": {"init2": {"username": username, "issue": "token", "privileged": False}}},
)
assert status == 200, (status, body)
session = {"X-KANIDM-AUTH-SESSION-ID": headers.get("X-KANIDM-AUTH-SESSION-ID")}
status, _, body = request("POST", "/v1/auth", {"step": {"begin": "password"}}, session)
assert status == 200, (status, body)
status, _, body = request("POST", "/v1/auth", {"step": {"cred": {"password": password}}}, session)
assert status == 200, (status, body)
state = json.loads(body)["state"]
assert "success" in state, state
bearer = {"Authorization": "Bearer " + state["success"]}

verifier = secrets.token_urlsafe(48)
challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
query = {
    "response_type": "code",
    "client_id": client_id,
    "redirect_uri": redirect_uri,
    "scope": " ".join(scopes),
    "state": secrets.token_urlsafe(16),
    "code_challenge": challenge,
    "code_challenge_method": "S256",
}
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
code = urllib.parse.parse_qs(urllib.parse.urlparse(headers.get("Location")).query)["code"][0]

status, _, body = request("POST", "/oauth2/token", {
    "grant_type": "authorization_code",
    "code": code,
    "redirect_uri": redirect_uri,
    "client_id": client_id,
    "code_verifier": verifier,
}, form=True)
assert status == 200, (status, body)
tokens = json.loads(body)
payload = tokens["access_token"].split(".")[1] if tokens["access_token"].count(".") == 2 else ""
claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4))) if payload else {}
print(json.dumps({"scope": tokens.get("scope"), "claims": claims}), file=sys.stderr)
print(tokens["access_token"])
