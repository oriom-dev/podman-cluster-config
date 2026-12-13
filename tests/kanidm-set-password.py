"""Set a Kanidm person's password from a credential reset token, through Kanidm's
JSON API (the steps of the reset page: exchange the intent, set the password,
commit), so tests can sign a person in with kanidm-token.py.

usage: kanidm-set-password.py <base-url> <reset-token>
The password is read from the KANIDM_PERSON_PASSWORD environment variable.
"""

import json
import os
import ssl
import sys
import urllib.request

base, reset_token = sys.argv[1:3]
password = os.environ["KANIDM_PERSON_PASSWORD"]
ctx = ssl.create_default_context()


def post(path, body):
    req = urllib.request.Request(base + path, data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, context=ctx) as resp:
        return json.loads(resp.read() or b"null")


session, _status = post("/v1/credential/_exchange_intent", reset_token)
status = post("/v1/credential/_update", [{"password": password}, session])
assert not status.get("warnings") or status.get("can_commit"), status
post("/v1/credential/_commit", session)
print("password set")
