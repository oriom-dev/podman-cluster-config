# mail

Mail for `oriom.dev`: [Stalwart](https://stalw.art) 0.15 (nixpkgs `services.stalwart`,
AGPL build) running natively on `kagoya-vps` (`services.oriom-mail`). Design:
`reports/mail-server-design-2026-12-11.md` of the cluster manager.

Stage 2 (`directInbound = true`): the MX of `oriom.dev` points to `mail.oriom.dev`, and
this server receives `oriom.dev` directly, with a catch-all. The earlier stage 1.5 path
(Cloudflare Email Worker → a secret address at `in.oriom.dev`) has been removed.

| | |
|---|---|
| Host | `kagoya-vps`, systemd unit `stalwart` (no container) |
| Package | nixpkgs `stalwart` 0.15.5 with `patches/auth-cache-expiry.patch`, built from source (no binary cache). 0.15.5 trusted a cached HTTP login (OAuth token or Basic) without a check once the cache entry had expired, so an access token kept working after its expiry; the patch is upstream's 0.16.0 fix (`expires > now`). The VM test checks that an expired token gets 401 |
| Public ports | 25/tcp SMTP: any `oriom.dev` address from anyone (catch-all through the `@oriom.dev` alias, delivered locally); other domains are refused at RCPT TO (no relay). 465/tcp submission with implicit TLS (authentication required; MAIL FROM and the From header must be one address of the account, and the same. With the catch-all alias every `oriom.dev` address is the account's, so it can send as any of them; other domains are refused). 993/tcp IMAP with implicit TLS 1.3 only (`imap.enable`; no 143, no STARTTLS). IPv4 and IPv6 (dual-stack sockets). Nothing else is opened. Per client address (IPv4, IPv6 /64) the firewall allows 20 concurrent connections and 60 new ones a minute (burst 120) on these ports (`connectionLimits`) |
| Logins | no ban for failed logins (`server.auto-ban.auth.rate = false`). Accounts have TOTP, so the password alone does not work for IMAP/SMTP: mail clients use app passwords. Failed logins are logged ("Authentication failed", client address and login). See "Mail clients" |
| HTTP | `127.0.0.1:8180` only (JMAP, management API, webadmin). Caddy publishes `https://mail.oriom.dev` with `/.well-known/jmap` and `/jmap/*` only, plus the webmail with `webmail.enable` (below); every other path is 404. Webadmin and management: `ssh -L 8180:127.0.0.1:8180 oriom.dev`, or on the tailnet (`adminTailnet`, below) |
| TLS | one certificate for `mail.oriom.dev` from `security.acme` (HTTP-01, challenge served by Caddy); Stalwart reads it through systemd credentials and is restarted on renewal |
| Data | `/var/lib/stalwart` (RocksDB, `stateVersion` 26.05) |
| Outbound | MX delivery from the fixed addresses `133.18.180.180` and (with `outboundIPv6 = true`) `2406:8c00:0:3462:133:18:180:180`, HELO `mail.oriom.dev`. With 1.x, domains whose MX is Google's (`google.com`, `googlemail.com`: Gmail and Google Workspace) get IPv4 only (`googleIPv4Only`, below). At most 20 messages per recipient domain per hour and 200 per sender domain per day (mail leaving the server only; excess waits in the queue); DKIM (RSA and Ed25519) for authenticated `oriom.dev` senders, DSNs and Sieve redirects (the Gmail copy) |
| Reports | none sent: no DMARC/TLS aggregate reports and no DKIM/SPF/DMARC failure reports (`report.*.send` off). Received reports to `postmaster@oriom.dev` are parsed and kept (see Reports below) |
| Inbound defences | See "Spam and refusals" below: spam is tagged and filed in Junk, never refused or dropped; only relay, unknown domains, protocol errors, the 25 MiB size limit and rate limits are refused at SMTP (4xx/5xx), each logged with its reason. No backscatter: nothing is accepted and bounced later |
| Sieve | `sieve/oriom-submit.sieve` (SMTP stage, authenticated submissions): refuses a From header other than the envelope sender. `sieve/oriom-ingest.sieve` (SMTP stage, mail from outside): removes `X-Oriom-*` headers sent by others, then sets `X-Oriom-Original-To` (the envelope recipient) and `X-Oriom-Category`. `sieve/oriom-categories.sieve` (global, included by the account's script): spam to Junk; registered category (`Categories/<category>` exists) to Inbox and that mailbox (the same message in both); unregistered category to `Unregistered/<category>`; no category to `Unregistered`. Mailbox names are English only. `sieve/gmail-copy.sieve`: the Gmail copy, inserted when `gmailCopy.enable` is set |
| Categories | the local part up to the first `+` or `.` (`shop.amazon@` and `shop+x@` are `shop`). Addresses with other separators get no category and land in `Unregistered`. A message with several `oriom.dev` envelope recipients is stored once, with no address and no category (`Unregistered`) |
| Limits | `MemoryHigh=384M`, `MemoryMax=512M` |
| Backup | `stalwart-export.service`, started by the restic `daily` job before its snapshot: stops Stalwart (RocksDB lock), `stalwart --export` into `/var/lib/stalwart-export/new`, starts it again (about a minute of downtime; senders retry), and replaces `data/` only with a complete dump. The job stores `/var/lib/stalwart-export`. A failed export does not stop the other backups: the job prints a warning, the unit stays failed (`systemctl --failed`) and the previous dump is stored again |
| Health | `systemctl is-active stalwart`, `curl -s https://mail.oriom.dev/.well-known/jmap` (401 without login = up) |

## DNS (owner, Cloudflare, DNS only / not proxied)

| Name | Type | Value |
|---|---|---|
| `mail.oriom.dev` | A | `133.18.180.180` |
| `mail.oriom.dev` | AAAA | `2406:8c00:0:3462:133:18:180:180` |
| PTR of `133.18.180.180` | — | `mail.oriom.dev` (already set) |
| PTR of `2406:8c00:0:3462:133:18:180:180` | — | `mail.oriom.dev` (KAGOYA control panel; set 2026-12-11). Keep `services.oriom-mail.outboundIPv6 = false` until this PTR and the SPF below are in place (receiving over IPv6 works without them), then set it to `true` and deploy |
| `mail.oriom.dev` | TXT | `v=spf1 a -all` (SPF of the HELO name; `a` covers the A and AAAA records) |
| `oriom.dev` | TXT | `v=spf1 a:mail.oriom.dev ~all` (one SPF record only; by name, not IP, so an address change needs no SPF edit). While the MX is still at Cloudflare: `v=spf1 a:mail.oriom.dev include:_spf.mx.cloudflare.net ~all` |
| `s2026r._domainkey.oriom.dev` | TXT | `v=DKIM1; k=rsa; p=<RSA public key>` |
| `s2026e._domainkey.oriom.dev` | TXT | `v=DKIM1; k=ed25519; p=<Ed25519 public key>` |
| `_dmarc.oriom.dev` | TXT | `v=DMARC1; p=none; rua=mailto:postmaster@oriom.dev` (raise to `quarantine` after a few weeks of clean reports) |
| `oriom.dev` | MX 10 | `mail.oriom.dev` (the switch to stage 2; see below) |

No longer needed: the `in.oriom.dev` MX and TXT records of stage 1.5 (delete them if
they were added).

The addresses are defined once, in `hosts/kagoya_vps/default.nix` (`publicIPv4`,
`publicIPv6`), and used there for the interface, the IPv6 source route and
`services.oriom-mail.sourceAddresses`. Only the static IPv6 address is routed by the
provider (checked 2026-12-11: SLAAC and temporary addresses get no replies), so
Stalwart sends from it explicitly.

Public keys: `openssl pkey -in rsa.pem -pubout -outform DER | base64 -w0` (RSA);
`openssl pkey -in ed.pem -pubout -outform DER | tail -c 32 | base64` (Ed25519, the raw
32 bytes).

## Secrets (owner)

`containers/mail/secrets.yaml` (sops; `.sops.yaml` already has the rule). Nobody else
creates or reads it. Names and formats:

| Name | Content |
|---|---|
| `fallback-admin-hash` | SHA-512 crypt hash (`$6$...`) of the password of the `admin` fallback account (webadmin and management API): `nix shell nixpkgs#mkpasswd -c mkpasswd -m sha-512` (or `openssl passwd -6`). Do not store the plain password; the VM test uses a hash the same way |
| `dkim-rsa` | PEM from `openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048` |
| `dkim-ed25519` | PEM from `openssl genpkey -algorithm ed25519` |
| `copy-to` | optional: the Gmail address for the Gmail copy (one address, nothing else) |
| `tailscale-authkey` | only with `adminTailnet.enable`: the auth key, `tskey-auth-...` or `TS_AUTHKEY=tskey-auth-...` (see "Webadmin on the tailnet"); the service writes `/run/mail-admin-ts/env` from it. Not listed in `services.oriom-mail.secrets` |

1. Edit with `./bin/secret-edit.sh mail` (first time:
   `nix develop -c sops --config .sops.yaml containers/mail/secrets.yaml`). PEM keys as
   YAML block scalars:

   ```yaml
   fallback-admin-hash: '$6$...'   # quoted: the hash contains $ and /
   dkim-rsa: |
     -----BEGIN PRIVATE KEY-----
     ...
     -----END PRIVATE KEY-----
   dkim-ed25519: |
     -----BEGIN PRIVATE KEY-----
     ...
   copy-to: someone@gmail.com
   ```

2. List the names in `services.oriom-mail.secrets` in `hosts/kagoya_vps/default.nix`
   (only names that exist in the file; a key that is not listed is not used, and
   without a DKIM key nothing is signed).
3. Commit both and deploy. A changed value restarts Stalwart.
4. Delete the local PEM files after publishing the public keys.

## Gmail copy (optional, while moving)

Every received message that is not spam is also redirected to the `copy-to`
address, as insurance during the move. Off by default.

- On: add `copy-to` to `secrets.yaml` (above), add `"copy-to"` to
  `services.oriom-mail.secrets`, set `services.oriom-mail.gmailCopy.enable = true;`,
  commit and deploy. The address is read by Stalwart at start from the sops secret; it
  is not in the repository or the Nix store.
- Off: `gmailCopy.enable = false;` and deploy (the secret may stay).
- How it is sent: Stalwart 0.15.5 has **no SRS** (sender rewriting). A Sieve redirect
  is sent with the account's own address (`<name>@oriom.dev`) as the envelope sender
  and signed with the `oriom.dev` DKIM keys, so SPF passes at Gmail and a bounce goes
  to the account, never to the original sender. The From header stays the original
  sender's, so Gmail's DMARC check for that domain depends on the original DKIM
  signature surviving: mail from a `p=reject` domain without a valid DKIM signature
  may be refused or put in spam by Gmail (the original stays here).
- The copies count towards the outbound limits (20/h to gmail.com, 200/day from
  oriom.dev): beyond that they wait in the queue and arrive late, not lost.
- Mail that Stalwart scores as spam (Junk) is not copied. Mail refused at SMTP never
  arrives anywhere.

## Setup (owner, webadmin)

Over `ssh -L 8180:127.0.0.1:8180 oriom.dev`, webadmin at
`http://127.0.0.1:8180/login` as `admin`:

1. Domains: `oriom.dev`. (Until it exists, port 25 refuses `oriom.dev` with
   "550 5.1.2 Relay not allowed": nothing is accepted and nothing bounces.)
2. Account (Individual): the owner's login, with the e-mail address `<name>@oriom.dev`
   (the first address is the account's own: it is the envelope sender of the Gmail copy
   and the address Gmail "Send mail as" uses), role `user`, a strong password (it is
   also the password for 465 and JMAP).
3. Catch-all: add the address `@oriom.dev` to that account (an alias with an empty
   local part). Every `oriom.dev` address without an account of its own then lands in
   this account.
4. Sieve and categories, from the repository (WSL), as that account:

   ```sh
   ./bin/mail-setup.sh <login> shop bank ...   # categories: lower-case letters and digits
   ```

   It opens an SSH tunnel (`--ssh operator@mail.oriom.dev` is the default), asks the
   account's password on the terminal (not stored, not on the command line), makes
   this the active Sieve script (named `oriom`; another active script becomes
   inactive) and creates `Categories/<category>` for each name given. Run it again
   with new names to add categories; existing ones are left alone.

   ```sieve
   require ["include"];
   include :global "oriom-categories";
   ```

5. Until a category has its mailbox, its mail goes to `Unregistered/<category>`
   with the keyword `$cat_<category>`, so it can be moved later. The script also
   moves an old `未登録` mailbox (from before the names became English) to
   `Unregistered`: renamed when `Unregistered` does not exist yet, otherwise its
   messages move into it (keywords kept) and the empty `未登録` is removed. Until the
   Sieve script is active, Stalwart files mail by itself: spam to Junk, the rest to
   Inbox.
6. Gmail "Send mail as" `<name>@oriom.dev`: SMTP `mail.oriom.dev`, port 465, SSL, the
   account's login and an **app password** created for Gmail (account settings, App
   Passwords), not the account's own password. Revoke it there if Gmail's access is
   ever in doubt.
7. Regular administrator, then turn the fallback admin off:
   - Webadmin, Accounts: create an account (for example `ops`) with role `admin` and a
     strong password; log out and log in as it to check it works.
   - `services.oriom-mail.fallbackAdmin = false;` in `hosts/kagoya_vps/default.nix` and
     deploy. `admin` with `fallback-admin-hash` no longer logs in; the secret may stay in
     the file (or be removed from `services.oriom-mail.secrets`).
   - To recover without a working administrator, set it back to `true` and deploy.

## Webadmin on the tailnet (owner)

`services.oriom-mail.adminTailnet.enable = true;` puts the webadmin and the management
API on the operator's Tailscale tailnet as the Tailscale Service `svc:mail-admin`:
**https://mail-admin.tailc8f497.ts.net/login**. Not on the Internet; JMAP stays at
`https://mail.oriom.dev` through Caddy, and `ssh -L` (Setup above) keeps working as the
fallback.

How it works, as for `cluster-dashboard`: a container `mail-admin-ts` runs tailscaled in
userspace mode, tagged `tag:svc`, and serves HTTPS with the Service's Tailscale
certificate. It proxies to a second Stalwart HTTP listener, `127.0.0.1:8181`, and to
nothing else. The container uses the host network (Stalwart is native, so its
listener is on the host's loopback); in userspace mode tailscaled adds no interface,
route or firewall rule, and picks a random WireGuard port (`--port=0`). URLs Stalwart writes into responses
(login/OAuth, JMAP session) use the tailnet name on that listener and
`https://mail.oriom.dev` on 8180. The host's own tailscaled (Headscale) and its ACL are
not involved. About 25–40 MB of memory (dashboard-ts uses about 26 MB; limit
192 MB).

1. Tailscale admin console, Access controls (policy file). The same entries as
   `svc:dashboard`; `tag:svc` already exists. Who may reach it is decided by the
   grant: the narrowest sensible source is the owner's own devices (for example
   `tag:host`, or the owner's login instead of a tag):

   ```json
   "grants": [
     {"src": ["tag:host", "tag:mobile"], "dst": ["svc:mail-admin"], "ip": ["tcp:443"]}
   ],
   "autoApprovers": {
     "services": {"svc:mail-admin": ["tag:svc"]}
   }
   ```

2. Services page: define `svc:mail-admin` with port `tcp:443`. HTTPS certificates must
   be enabled for the tailnet (already on for the dashboard; the name
   `mail-admin.tailc8f497.ts.net` appears in public certificate transparency logs).
3. Keys page: generate an auth key with tag `tag:svc`, not reusable, pre-approved,
   short expiry (it is used once; the state in `/var/lib/mail-admin-ts` keeps the
   node logged in). Interactive login does not work for this container.
4. `./bin/secret-edit.sh mail`, add one line (the whole value on it, no quotes needed):

   ```yaml
   tailscale-authkey: tskey-auth-...
   ```

   (`TS_AUTHKEY=tskey-auth-...` works too.)

5. `services.oriom-mail.adminTailnet.enable = true;` in `hosts/kagoya_vps/default.nix`,
   commit both and deploy. Check: `systemctl status podman-mail-admin-ts`, the device
   `kytos-mail-admin` in the admin console hosting `svc:mail-admin`, and the URL above from a
   device the grant allows (others get no connection). Log in with the Stalwart
   administrator account, as over `ssh -L`.

Off: `adminTailnet.enable = false;` and deploy (remove the device in the admin console
and `/var/lib/mail-admin-ts` if it is not coming back).

## Switch the MX (owner)

After the setup above, and after SPF and DKIM are published:

1. Optional: turn the Gmail copy on (above) and deploy.
2. Check from outside that the server takes mail (see Check).
3. Cloudflare DNS: replace the MX records of `oriom.dev` with `MX 10 mail.oriom.dev`,
   and set the SPF of `oriom.dev` to `v=spf1 a:mail.oriom.dev ~all` (without
   `include:_spf.mx.cloudflare.net`).
4. Cloudflare Email Routing: disable it for `oriom.dev` (it otherwise puts its MX
   records back). Delete the `in.oriom.dev` MX and TXT if they exist.
5. Watch `journalctl -u stalwart -f` and the mailbox for a day. Senders that cached the
   old MX keep using Cloudflare until the TTL runs out.

## Check

```sh
systemctl status stalwart acme-mail.oriom.dev
ss -tlnp | grep -E ':(25|465|8180) '        # 8180 on 127.0.0.1 only
journalctl -u stalwart -o cat | grep -iE 'error|warn' | tail
curl -s -o /dev/null -w '%{http_code}\n' https://mail.oriom.dev/.well-known/jmap   # 307/401
curl -s -o /dev/null -w '%{http_code}\n' https://mail.oriom.dev/login               # 404
openssl s_client -connect mail.oriom.dev:465 -quiet </dev/null 2>&1 | head -3
```

From outside (a host whose provider allows outgoing port 25): `swaks --to
test.x@oriom.dev --server mail.oriom.dev` is accepted once the domain and the catch-all
exist and lands in `Unregistered/test` (or `Categories/test`); `--to x@example.net` is refused with
"550 5.1.2 Relay not allowed". Send one message to a Gmail address and check
`dkim=pass` and `spf=pass` in its headers (or use mail-tester.com).

"X-Forwarded-For header is missing" in the journal comes from direct requests to
127.0.0.1:8180 (SSH tunnel, health checks) and can be ignored. Requests over the
tailnet (8181) carry it: tailscaled sets X-Forwarded-For to the client's tailnet
address (and drops one the client sent), so Stalwart logs and rate-limits by that
address.

## Roll back

- MX only (mail goes back to Cloudflare → Gmail): in Cloudflare, enable Email Routing
  for `oriom.dev` again (it restores its MX records and the routing rules; check the
  catch-all rule forwards to Gmail), remove `MX 10 mail.oriom.dev`, and put
  `include:_spf.mx.cloudflare.net` back into the SPF. Mail already delivered here stays
  here (JMAP, or export).
- Mail server off: `services.oriom-mail.enable = false;` and deploy (do the MX roll back
  first). Ports 25 and 465 close, the Caddy site goes away, `/var/lib/stalwart` stays.
- Whole system: `./bin/vps-rollback.sh`, or revert the commit and deploy.
- Restore data: `sudo restic-daily restore latest --include /var/lib/stalwart-export --target /tmp/restore`,
  stop `stalwart`, move `/var/lib/stalwart/db` aside, then as the `stalwart` user
  `stalwart --config=<the unit's config> --import /tmp/restore/var/lib/stalwart-export/data`
  and start it.

## Spam and refusals

Spam is not refused, so the owner can see what arrives without a filter:

- Stalwart's spam filter (its rules and DNSBLs, downloaded at start) only scores and
  tags (`X-Spam-Status`, `X-Spam-Result` headers). From score 5 the category script
  files the message in **Junk** (`Junk Mail`); nothing is refused for its score
  (`spam-filter.score.reject` and `.discard` are unset) and nothing is dropped.
- SPF, DKIM, DMARC and reverse DNS are checked in Stalwart's "relaxed" mode: results go
  into `Authentication-Results` and the spam score; a failed DMARC `p=reject` is not
  refused at SMTP (it usually ends in Junk).
- Junk (and Trash) is emptied automatically after `junkRetention` (default 30 days,
  `email.auto-expunge`). Size estimate: a new catch-all domain typically gets from a
  few to a few hundred spam messages a day, mostly 5–50 KB; 30 days at 200 a day of
  30 KB is about 180 MB. Check with `du -sh /var/lib/stalwart` and `df -h /` and
  shorten `junkRetention` if it grows.
- Refused at SMTP, with a reply code the sender's server turns into its own bounce:
  - other domains (relay) and domains not in Stalwart: `550 5.1.2 Relay not allowed`
  - over 25 MiB: `552` at MAIL FROM (SIZE) or DATA
  - protocol errors (bad commands, too many errors) and TLS failures
  - rate limits: 5 connections/s per IP, 25/h per sender domain and recipient: `4xx`
    (the sender retries)
  - greylisting, only if turned on (`greylist`): `4xx` first, accepted on retry
- Counting the refusals and their reasons: each refusal is one journal entry whose
  message is the reason (for example `Relay not allowed`), with the recipient (`TO`)
  and a session id (`SPANID`); the other entries of that session show the client's
  EHLO name and reverse DNS (`IPREV check ...`).

  ```sh
  # refusals and other events of the last day, by reason
  journalctl -u stalwart --since -1d -o cat | sort | uniq -c | sort -rn | head -30
  # recipients refused as relay
  journalctl -u stalwart --since -1d -o json | jq -r 'select(.MESSAGE=="Relay not allowed") | .TO' | sort | uniq -c
  # everything about one session
  journalctl -u stalwart -o json | jq -c 'select(.SPANID=="<id>") | del(.["__CURSOR"])'
  ```

## Reports (DMARC, TLS-RPT, ARF)

Aggregate reports for `oriom.dev` come to `postmaster@oriom.dev` (the `rua` of the
DMARC record; the catch-all delivers it). Stalwart 0.15.5 parses DMARC aggregate,
TLS-RPT and ARF (abuse/failure) reports sent to that address (`report.analysis`) and
keeps them for `reportAnalysis.retention` (default 30 days).

- Webadmin: **Reports** in the menu, the incoming reports (DMARC, TLS, ARF). The
  same data from the management API: `curl -u <admin> http://127.0.0.1:8180/api/reports/dmarc`
  (also `/api/reports/tls`, `/api/reports/arf`; one report: `/api/reports/dmarc/<id>`).
- `reportAnalysis.keepMessages` (default `true`): the report mail is also delivered
  to the mailbox as usual (it lands in `Unregistered/postmaster`, or in `Categories/postmaster` if that
  exists). `false`: parsed and stored only.

## Webmail

`webmail.enable` serves the static webmail (gitlab.com/oriom/webmail, pinned in
`flake.nix` like timep) at `https://mail.oriom.dev/`. What Caddy then publishes:

| Path | Methods | To |
|---|---|---|
| `/`, `/<locale>/...`, `/_next/static/*`, `/config.json` | GET | the static files (`config.json` from `webmail.settings`) |
| `/.well-known/jmap`, `/jmap`, `/jmap/*` | any | Stalwart (as before) |
| `/api/oauth` | POST | 0.15 only: password (+TOTP as `password$123456`) -> one-time code |
| `/auth/token` | POST | Stalwart: code or refresh token -> access token |
| `/login`, `/api/auth/client`, `/ui-<12 hex>.css`, `/ui-<12 hex>.js` | GET | 1.x only: Stalwart's sign-in page and what it loads |
| `/api/auth`, `/auth/revoke` | POST | 1.x only: the sign-in page's form; logout |
| other `/api/*`, `/auth/*`, any other method on the paths above | | 404 |

`webmail.settings.signIn` follows `version`: `"password"` (0.15, the webmail's own
form) or `"authorize"` (1.x: the webmail sends the browser to `/login`, code flow with
PKCE, back to `https://mail.oriom.dev/`). It needs a webmail build that knows
`signIn` (webmail branch `feat/stalwart-1x-signin`); an older build ignores it and
keeps the password form, which 1.x does not answer. With `version = "1"`, `v1.nix`
creates the OAuth client `webmail.settings.oauthClientId` (redirect URI
`https://mail.oriom.dev/`, scopes mail, contacts, calendars).

Headers: the CSP of the webmail README, HSTS, `nosniff`, `Referrer-Policy: no-referrer`,
COOP and CORP `same-origin`, a `Permissions-Policy`, no `Server`; `/_next/static/*` is
cached for a year, everything else `no-cache`; `/jmap/download/*` gets
`Content-Security-Policy: sandbox; default-src 'none'` (Stalwart's own
`Content-Disposition: attachment` stays); the 404 page gets the same CSP header as
the site. Sign-in goes through Stalwart's normal password check (client address from
Caddy's `X-Forwarded-For`); failures are logged, not banned (see "Mail clients"). The
security panel reads only the `Authentication-Results` header Stalwart wrote
(`authServId` in `config.json` = `mail.oriom.dev`) and shows its MAIL FROM SPF check.

Tokens. Access tokens live 1h, refresh tokens 1 day (`oauth.expiry`, Stalwart's
default is 30 days); a refresh token renews while the webmail tab is open and dies
after a day without use. Logging out only forgets the tokens in the browser:
Stalwart 0.15.5 cannot revoke a single token. If a token may have leaked (a
lost device, a suspected XSS), change the account password: refresh tokens are
bound to the password hash, so all of them stop working at once. Access tokens
are not, and stay valid for at most another hour.

- Own account: sign in to the webadmin (on the tailnet) as that account and use its
  self-service password change (it asks for the current password and keeps the TOTP
  and app passwords).
- As admin, for another account: webadmin → the account under Directory → set a new
  password. Do not replace the whole `secrets` list through the management API:
  that also drops the TOTP and app passwords.
- Check: an old refresh token at `POST /auth/token` now gets `invalid_grant`.

Roll back: set `webmail.enable = false` (the site goes back to JMAP only).

## Mail clients (IMAP, Thunderbird)

IMAP is on 993 only, with implicit TLS 1.3 (`imap.enable`). There is no 143 and no
STARTTLS.

Thunderbird (and other clients), per device:

| | |
|---|---|
| Incoming | IMAP, `mail.oriom.dev`, port 993, SSL/TLS, normal password |
| Outgoing | SMTP, `mail.oriom.dev`, port 465, SSL/TLS, normal password |
| User name | the account's login name (not the address) |
| Password | an **app password** made for this device (webadmin on the tailnet → the account's self-service → App passwords). Delete it there when the device is lost |

Logins:

- TOTP on the account (self-service → Two-factor authentication) is what keeps the
  account password off IMAP and SMTP: with TOTP set, the password works there only as
  `password$123456`, which no client can store, while app passwords need no code.
  The webmail signs in with password and code.
- No ban for failed logins (owner's decision, 2026-12-11). Stalwart's ban counted per
  IP and per login name: an attacker who changes IP keeps going, and the owner could
  be locked out. Guessing a long random app password is hopeless, and the account
  password alone is useless without the TOTP code.
- Bans that stay (Stalwart's defaults): `scan` (HTTP requests for scanner paths such
  as `*.php`), `abuse` (35 refused RCPT TO a day) and `loiter` (150 SMTP sessions a
  day that end without mail). Mail clients do not trigger them. A banned address is
  listed under `server.blocked-ip` in the webadmin (Settings) and can be removed there.
- Floods: the firewall limits per address (`connectionLimits`: 20 concurrent, 60 new a
  minute, burst 120; over the limit new connections are reset or dropped) and
  `max-connections` per listener (25: 512, 465: 128, 993: 256).
- Failed logins: `journalctl -u stalwart -o cat --grep 'Authentication failed'`
  (with `-o verbose`: `REMOTEIP` and `ACCOUNTNAME`). Many failures for the owner's
  login from many addresses mean the password should be changed.

Check from outside:

```sh
openssl s_client -connect mail.oriom.dev:993 -tls1_3 </dev/null 2>&1 | grep -E 'Protocol|OK'  # TLSv1.3, * OK
openssl s_client -connect mail.oriom.dev:993 -tls1_2 </dev/null 2>&1 | grep -i alert          # refused
nc -z -w 3 mail.oriom.dev 143 || echo closed
```

Roll back: `imap.enable = false` (993 closes, the firewall rule goes away).

## Import from Gmail (owner, once)

Before the MX moved here, Cloudflare Email Routing forwarded oriom.dev mail to Gmail.
`oriom-gmail-import` (`lib/mail/gmail-import.py`, installed with `gmailImport.enable`)
copies those messages, and only those, into the Stalwart account, filed as Stalwart
files received mail: Gmail's Spam to Junk, a registered category to
`Categories/<cat>`, an unregistered one to `Unregistered/<cat>`, no category to
`Unregistered`. Each message keeps its Gmail date and read/starred state and gets the
keyword `$oriom_gmail_import` (and `$cat_<cat>`; `$oriom_guess` when the address came
from To/Cc). Registered categories do not also go to Inbox (`--inbox` changes that).

Selected: All Mail and Spam, every date before `--until` (default 2026-12-12), whose
first hop is Cloudflare. Skipped: the Gmail copies Stalwart sent (`X-Oriom-*` headers,
a hop through mail.oriom.dev), mail sent to the Gmail address itself, and messages
whose Message-ID is already in the account. The original address comes from
Cloudflare's `X-Forwarded-For`, else the Cloudflare hop's `for <...>`, else To/Cc.
Gmail is only read (nothing is marked read, moved or deleted). The output has counts
only.

1. Gmail: Google account → Security → 2-Step Verification → App passwords → create one
   ("oriom import"). IMAP is always on in Gmail.
2. On the VPS, as the operator. The script asks for the Gmail app password, then the
   Stalwart account's app password (create one in the self-service for this; TOTP
   blocks the plain password). Both are typed at the prompt, without echo: they are
   not in arguments, the environment, files or the shell history.

   ```sh
   ssh oriom.dev
   oriom-gmail-import --account <login> --gmail <address>@gmail.com --dry-run
   ```

   The dry run prints counts: `scanned`, `cloudflare` (selected), `copy` and `direct`
   (skipped), `duplicate` (already here), `would_import`, `guessed`, and
   `by_mailbox`. If `cloudflare` is 0, the first hop's name differs: try
   `--relay 'cloudflare|<name>'`.
3. The import: the same command without `--dry-run`. It can be run again; messages
   already imported are skipped by Message-ID. Gmail allows about 2.5 GB of IMAP
   downloads a day; a stopped run continues where it stopped when run again.
4. Afterwards: delete the Stalwart app password, and revoke the Gmail app password
   (Google account → App passwords).

Undo (deletes every message with `$oriom_gmail_import`, nothing else):

```sh
oriom-gmail-import --account <login> --undo          # count only
oriom-gmail-import --account <login> --undo --yes    # delete
```

## Options

| Option | Default | |
|---|---|---|
| `directInbound` | `false` | stage 2 (on for `kagoya-vps`). Off: `oriom.dev` is refused on 25 unless authenticated, and mail to it goes to its MX |
| `gmailCopy.enable` | `false` | the Gmail copy (above) |
| `junkRetention` | `"30d"` | Junk and Trash are emptied after this |
| `reportAnalysis.keepMessages` | `true` | report mails to postmaster@ also stay in the mailbox |
| `reportAnalysis.retention` | `"30d"` | how long parsed reports are kept |
| `greylist` | `null` (off) | e.g. `"30d"`: the first message of each sender/recipient pair gets a 4xx and is accepted when the sender retries. Off because it delays one-time codes and first mails by the sender's retry interval (often 5–30 minutes); turn on if spam gets through the filter |
| `outboundIPv6` | `false` | deliver over IPv6 too (after the IPv6 PTR and the SPF) |
| `googleIPv4Only` | `true` | 1.x with `outboundIPv6`: Google's MX over IPv4 only, other domains IPv6 first. The route rule looks up the recipient domain's MX; each outgoing connection is logged ("Connecting to remote server" with `DOMAIN`, `HOSTNAME`, `LOCALIP`, `REMOTEIP`). `false` and deploy: IPv6 first for every domain again |
| `fallbackAdmin` | `true` | the `admin` fallback account |
| `adminTailnet.enable` | `false` | webadmin and management API at `https://mail-admin.<tailnet>.ts.net` (above); needs `tailscale-authkey` |
| `webmail.enable` | `false` | the webmail at `https://mail.oriom.dev/` (below); `webmail.package` from the `webmail` flake input |
| `imap.enable` | `false` | IMAP on 993, implicit TLS 1.3 only, public (on for `kagoya-vps`) |
| `connectionLimits.enable` | `true` | firewall limits per client address on 25, 465 (and 993): `perAddress` 20 concurrent, `newPerMinute` 60, `burst` 120 |
| `gmailImport.enable` | `false` | installs `oriom-gmail-import` (above) |

## Still to do after the deploy

- Restore drill: export → `--import` into a scratch directory once by hand, then add
  it to `backup-restore-drill`.
- Monitoring: alert on failed `stalwart`, `stalwart-export` and
  `acme-mail.oriom.dev` units and on a growing queue (cluster-dashboard).
- Memory: measure `systemctl show stalwart -p MemoryCurrent,MemoryPeak` for a week;
  shrink Stalwart's caches (`cache.*`) if it gets close to `MemoryHigh`.
- Spam filter: send GTUBE from outside once and check it lands in Junk (the VM test
  cannot: no spam rules offline). Check `dkim=pass` on a message to Gmail.
- Inbound: count refusals (above) and the size of Junk for the first weeks; decide on
  greylisting and `junkRetention` from those counts.
- Webadmin: confirm the menu name of the incoming reports after the first real DMARC
  report (the webadmin is downloaded at start; the VM test checks the API only).

## Stalwart 1.x (`version = "1"`, not on production yet)

`kagoya-vps` stays on 0.15 (`version = "0.15"`, the default). `version = "1"` runs
Stalwart 1.x (nixpkgs `stalwart_1`) from `v1.nix`, our own module until the nixpkgs
module for 1.x is merged; then `v1.nix` moves to it. Plan:
`reports/stalwart-1x-migration-2026-12-12.md` of the cluster manager.

How it is configured: 1.x keeps its settings in the database, not in a file.
`config.json` names only the store (RocksDB in `/var/lib/stalwart-v1`, a new directory:
`/var/lib/stalwart` of 0.15 is not touched). Everything else is a plan
(`services.oriom-mail.v1.plan`, NDJSON, built from the options). Every start of
`stalwart.service` first runs Stalwart in recovery mode on `127.0.0.1:18181` only (no
mail ports; Caddy does not reach it), with an administrator whose password is made for
that run, applies the plan with `stalwart-cli apply`, stops it, and only then starts
Stalwart normally: no public port opens before the plan is in. A change of the plan
restarts `stalwart.service` (a few seconds without SMTP and IMAP; senders retry). The
same listeners, limits, DKIM, routes, throttles, spam settings and Sieve scripts as
0.15; settings made by hand in the webadmin that the plan also sets are overwritten at
the next start.

Web interface on the tailnet (`adminTailnet`, `https://mail-admin.<tailnet>/admin` and
`/account`, e.g. for app passwords): it signs in with the registered client
`oriom-mail-webui` (redirects back to the tailnet host only), which Stalwart writes into
its `index.html` (`Application.oauthClientId`). Without it the interface uses a URL on
its own host as client_id (a client metadata document); Stalwart trusts those only on
its public URL, so on the tailnet host it ended in "Client metadata documents are
disabled". Metadata documents stay disabled (Stalwart's default): no client from
another site. Sign-in stays on the tailnet host (`/login`, `/auth/token`: the
interface's discovery gives relative endpoints).

| Secret / option | |
|---|---|
| `admin-password-hash` (secret, new) | a hash of the password of the recovery administrator `admin` (`STALWART_RECOVERY_ADMIN=admin:<hash>`; Stalwart verifies against it, `crates/common/src/auth/authentication.rs`, `authenticate_basic`). argon2id (`$argon2id$…`) or sha512-crypt (`$6$…`); `stalwart.service` refuses to start with anything else, since Stalwart would compare a plain value as it is. Nothing on the host signs in with it. Required for `version = "1"`; `fallback-admin-hash` is not used. It bypasses TOTP, so the password is long and random (below) |
| `version` | `"0.15"` (default) or `"1"` |
| `v1.catchAllAddress` | the catch-all of `oriom.dev` (1.x has no `@oriom.dev` alias): the owner's account address, e.g. `"owner@oriom.dev"` |
| `v1.oidc.enable`, `issuerUrl`, `audiences` | Kanidm as the directory (below). Off: accounts in Stalwart's own directory, as 0.15 |
| `v1.maxAppPasswords` | `10` |
| `v1.refreshTokenExpiry` | `"1d"` |

Making the hash (owner; the password is typed twice at a prompt, never in argv or the
shell history; only the hash is printed):

```sh
nix shell nixpkgs#libargon2 nixpkgs#openssl -c bash -c '
  IFS= read -rsp "password: " p; echo >&2
  IFS= read -rsp "again: " q; echo >&2
  [ -n "$p" ] && [ "$p" = "$q" ] || { echo "no match" >&2; exit 1; }
  printf %s "$p" | argon2 "$(openssl rand -base64 16)" -id -t 3 -m 16 -p 1 -e'
```

A password to type there: e.g. `openssl rand -base64 24`, kept in a password manager.
Then `./bin/secret-edit.sh mail` and add the line `admin-password-hash: '<hash>'`
(single quotes: the hash has `$`).

### Kanidm as the directory (owner)

With `v1.oidc.enable`, logins with a Kanidm access token (Bearer) open JMAP; the
Kanidm password itself never works for Basic, IMAP or SMTP. Mail clients use app
passwords made in the 1.x account (JMAP `x:AppPassword` or the webui). The recovery
administrator stays the way in when Kanidm is down.

1. In Kanidm: a confidential client `oriom-mail` (`kanidm system oauth2 create`, not
   `create-public`: the gateway keeps its secret), the redirect URL
   `https://mail.oriom.dev/session/callback`, a scope map for the mail group with
   `openid email profile urn:ietf:params:oauth:scope:mail
   urn:ietf:params:oauth:scope:contacts urn:ietf:params:oauth:scope:calendars`, and
   `prefer-short-username oriom-mail` (the login becomes `<name>@oriom.dev`, which
   must be the existing account's name, or Stalwart makes a new account at the first
   sign-in). PKCE stays required (Kanidm's default). The secret
   (`show-basic-secret`) goes into secrets.yaml as `client-secret`.
   A token without Stalwart's scopes (`unscopedTokens = "interoperable"`, default)
   reads and sends mail but cannot manage the account; the gateway asks for mail,
   contacts and calendars only, so the page's token cannot make app passwords
   (`urn:stalwart:oauth:scope:security` would allow it; `tests/mail-oidc.nix` shows
   how, with the app password's permissions limited to the token's).
2. Set `v1.oidc.enable`, `v1.oidc.issuerUrl =
   "https://auth.oriom.dev/oauth2/openid/oriom-mail"`, `audiences = [ "oriom-mail" ]`
   and `session.enable` (with `"client-secret"` in `secrets`). Kanidm has
   one issuer per client and Stalwart takes one, so the gateway signs in with this
   same client.
3. Stalwart reads the provider's metadata only when it starts or reloads (30 seconds of
   retries). If the client did not exist or Kanidm was down then, Bearer logins get
   HTTP 500 ("Store not configured") until `systemctl restart stalwart`.

#### Sign-in with Kanidm (stages 5 and 6)

With `session.enable` the webmail signs in on Kanidm's own pages: the gateway
`oriom-mail-session` (session.nix, session-gateway.py; 127.0.0.1:8190) owns
`https://mail.oriom.dev/session/*`, and Caddy no longer publishes Stalwart's own
sign-in (`/login`, `/api/auth`, `/auth/token`, `/auth/revoke`). The gateway is the
confidential client (secret, PKCE S256, nonce; the state is bound to the browser by a
10-minute `__Host-` cookie and used once), keeps the refresh token, and gives the page
short access tokens (`POST /session/token`, only with the page's Origin and
`X-Oriom-Session: 1`). The session cookie is `__Host-oriom-mail-session`, HttpOnly,
Secure, SameSite=Lax, Path=/, 30 days at most, ended after 14 days without use. Its
database (`/var/lib/private/oriom-mail-session`) keeps the SHA-256 of the cookie and
the tokens encrypted with a key derived from the cookie, so a copy of it opens no
session. Logout revokes the refresh token at Kanidm.

Kanidm also ends the session: a refresh needs the Kanidm login session that started
it (the account policy's `auth-expiry`), and Kanidm's own refresh token lasts 16 hours
without use unless `kanidm system oauth2 set-refresh-token-expiry` changes it.

What stops working with the OIDC directory: the account password for Basic (IMAP,
SMTP, CalDAV/CardDAV, JMAP), Stalwart's own sign-in page for the account (also the
tailnet `/account`: it sends the account to Kanidm with a client Kanidm does not
have), and Stalwart's passkeys ("not available for accounts in an external
directory"; passkeys belong in Kanidm). What keeps working: app passwords made
before, the recovery administrator (also `<account>%admin`), mail delivery.

### Moving 0.15 → 1.x (path B: a new 1.x, mail copied with vandelay)

What is lost: app passwords (made again in 1.x), IMAP UIDs (mail clients download
everything again), the queue (let it empty first). What is copied: the password (its
hash), the TOTP secret, the addresses (as aliases), mailboxes, messages, keywords
(`$seen`, `$flagged`, `$cat_*`), identities and Sieve scripts.

`migration.enable = true` installs `oriom-mail-migrate` (and `stalwart-vandelay`,
`stalwart-cli`). It never writes to the running 0.15: it reads the export dump
(`/var/lib/stalwart-export/data`) into a throwaway 0.15 on `127.0.0.1:18180` (its own
directory under `/var/lib/oriom-mail-migrate/scratch`, a random master password,
removed when it ends), and keeps one archive per account in
`/var/lib/oriom-mail-migrate/archive/<name>.sqlite` (root only).

`accounts`, `export` and `check` put 1.x in maintenance while they run: they write a
one-time password to `/run/credstore/oriom-mail-maintenance` (root only) and restart
`stalwart.service`, which then runs in recovery mode on `127.0.0.1:18181` only (no
SMTP, IMAP or Caddy) with that password for `admin`; at the end the file is removed
and Stalwart restarts normally. Senders retry meanwhile.

| Command (as root) | |
|---|---|
| `oriom-mail-migrate archive [DUMP]` | archive every account of the dump; prints the time per account and `vandelay inspect` |
| `oriom-mail-migrate inspect` | counts in the archives |
| `oriom-mail-migrate accounts [DUMP]` | 1.x: create each account that is missing, with its aliases, password hash and TOTP (in maintenance, as the one-time administrator) |
| `oriom-mail-migrate export` | 1.x: copy the archives in (`--update-keywords`: a second run adds only what is new) |
| `oriom-mail-migrate check` | counts in the archives and in 1.x |

The 0.15 account `admin` (management only, no mail) is not moved: 1.x's recovery
administrator has that name. `MIGRATE_SKIP="<names>"` sets the list (empty: move all).

0.15 and 1.x cannot both listen on 25, so the mail is copied after the switch, from
the export taken at the switch:

1. Wait for an empty queue. `systemctl start stalwart-export` (0.15 stops for about a
   second), then deploy `version = "1"` at once. 1.x receives from then on; senders
   retry during the deploy.
2. `oriom-mail-migrate archive`, `accounts`, `export`, `check`. 1.x has no separate
   primary address: the account address is `<name>@oriom.dev`. So the 1.x account is
   named after the 0.15 primary address (the first one), and the 0.15 name becomes an
   alias. Aliases: also every address that the account's 0.15 addresses and sending
   identities use (on 0.15 the catch-all made them the account's; 1.x refuses to copy
   an identity whose address the account does not have).
3. Make app passwords again; re-add the accounts in mail clients.
4. A month later: delete `/var/lib/oriom-mail-migrate` and `/var/lib/stalwart`.

Rollback: set `version = "0.15"` and deploy; `/var/lib/stalwart` is as it was at the
switch. Mail received by 1.x meanwhile is copied back the same way (import from 1.x,
export into 0.15); `tests/mail-migrate.nix` checks both directions.

#### Primary address (owner)

The switch of 2026-12-12 named the 1.x account after the 0.15 account name `oriom`,
so `oriom@oriom.dev` became the account address and the primary address `me@oriom.dev`
an alias. The owner's decision (2026-12-13): the account and the Kanidm person become
`me`, and `oriom@oriom.dev` goes away. The catch-all is already `me@oriom.dev`.

How Stalwart finds the account: a Kanidm token's `preferred_username` (the person's
name; `prefer-short-username`) plus `@oriom.dev`, looked up as an address, the
account's name or one of its aliases. Not the token's `sub`. An address that matches
no account makes a new, empty account at the sign-in. Hence the order: Kanidm
first (while `me` is an alias, the login `me@oriom.dev` is the same account), then
Stalwart. `tests/mail-oidc.nix` checks both steps and the rollback.

1. Kanidm (on the VPS, or wherever the owner runs the kanidm CLI):

   ```sh
   kanidm login -D idm_admin
   kanidm person update oriom --newname me --mail me@oriom.dev
   kanidm person get me        # name: me, spn: me@auth.oriom.dev, mail: me@oriom.dev
   ```

   From now on the sign-in name on auth.oriom.dev is `me`. Passkeys, TOTP, the
   password and group memberships stay (they belong to the person's UUID). Mail keeps
   working, through the alias `me`.

2. Wait 15 minutes (Kanidm access tokens last 15 minutes): a token issued before
   step 1 still says `oriom`, and after step 3 it could make a new account `oriom`
   (in the test it still reached `me`, likely through Stalwart's directory cache; not
   something to rely on).
   Or sign out of the webmail before step 1 and sign in again after it.

3. Stalwart, with the recovery administrator (`ssh oriom.dev`):

   ```sh
   export STALWART_URL=http://127.0.0.1:8180 STALWART_USER=admin
   read -rsp 'admin password: ' STALWART_PASSWORD; echo; export STALWART_PASSWORD
   stalwart-cli query Account --json            # the id of the account oriom
   stalwart-cli get Account <id> --json         # aliases: only me
   stalwart-cli update Account <id> --json '{"name":"me","aliases":{}}'
   stalwart-cli query Account --json            # one account, me; no oriom
   unset STALWART_PASSWORD
   ```

   If `get` shows other aliases besides `me`, list them in `aliases` (the update
   replaces the list). Mail to `oriom@oriom.dev` then goes to the catch-all, that is
   still to `me@oriom.dev`; only the address is no longer the account's.

What changes for the owner:

- Kanidm: sign in as `me` (the passkey prompt may still show the old name until the
  browser or authenticator refreshes it).
- Webmail: sign in again if it asks; the account reads `me@oriom.dev`. The session
  gateway keys sessions by the token's `sub`, so sessions stay.
- IMAP and SMTP (mail clients): the login name becomes `me@oriom.dev`; the app passwords
  stay valid. Change the user name in each mail client.
- Sending from `oriom@oriom.dev` is refused (not an address of the account); identities
  with that address in the webmail no longer work.

Rollback, in reverse order (Stalwart first, so both names resolve meanwhile):

```sh
stalwart-cli update Account <id> --json \
  '{"name":"oriom","aliases":{"0":{"name":"me","domainId":"<domainId>","enable":true}}}'
kanidm person update me --newname oriom --mail oriom@oriom.dev
```

If an account `oriom` was made by mistake (a sign-in with an old token after step 3),
`stalwart-cli query Account --json` lists it; it is empty, and the owner can delete it
with `stalwart-cli delete Account <its id>`.

### Differences found

- The catch-all and sub-addresses rewrite the envelope recipient to the account address
  before DATA. The category comes from the `X-Original-To` header that Stalwart adds at
  delivery (`sieve/v1/`): the ingest script removes copies sent by others; the
  account's script reads the first one. Two `oriom.dev` recipients in one message: the
  first one's category (0.15: none).
- `include :global` works in 1.x (the global script is a `SieveUserScript`).
- Submission (465) and IMAP: authentication is required by default on ports other
  than 25.
- A certificate renewal restarts Stalwart as before (systemd credentials); the plan
  updates the `Certificate` object from the files on every start.
- 1.x adds the keywords `$hasattachment` / `$hasnoattachment` itself; otherwise the
  copied keywords are the same.
- Behind Caddy, a request whose `X-Forwarded-For` is a loopback address (a client on
  the VPS itself through `127.0.0.1`) gets HTTP 400 ("Invalid forwarding header").
  Clients from outside are not affected; checks on the VPS use its public address.
- The default listeners of 1.x (8080, 443, 4190, POP3) are not opened: the plan
  replaces them.

Rehearsal (2026-12-13, the production export of 2026-12-12, offline in WSL): export
about 1.3 s of downtime on the VPS; the dump loaded into a local 0.15 in 1.5 s; 1.x
first start with its plan 6–8 s; vandelay 1.6–2.6 s per account to read and 0.2–1.4 s
to write, at most 21 MB RSS; a second run (catch-up) under 0.5 s. The same number of
messages, mailboxes and mailbox entries on both sides. Stalwart peak RSS 109 MB (0.15)
and 158 MB (1.x).

Tests: `nix build .#vmTests.mail1 -L` (with the webmail's sign-in through Caddy:
`/login`, PKCE, refresh, revoke), `.#vmTests.mail-oidc`, `.#vmTests.mail-migrate`
(`oriom-mail-migrate` from a dump to a new 1.x, password and TOTP included).
