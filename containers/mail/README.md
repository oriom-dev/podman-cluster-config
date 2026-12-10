# mail

Mail for `oriom.dev`: [Stalwart](https://stalw.art) 0.15 (nixpkgs `services.stalwart`,
AGPL build) running natively on `kagoya-vps` (`services.oriom-mail`). Design:
`reports/mail-server-design-2026-12-11.md` of the cluster manager.

Stage 1.5 (now): MX stays at Cloudflare. The Email Worker forwards every message to
Gmail and to a secret address at `in.oriom.dev`, whose MX is this server. Stage 2
(later): MX of `oriom.dev` points here, `directInbound = true`.

| | |
|---|---|
| Host | `kagoya-vps`, systemd unit `stalwart` (no container) |
| Public ports | 25/tcp SMTP (stage 1.5: only the secret `in.oriom.dev` address is accepted, everything else is refused at RCPT TO), 465/tcp submission with implicit TLS (authentication required). Nothing else is opened |
| HTTP | `127.0.0.1:8180` only (JMAP, management API, webadmin). Caddy publishes `https://mail.oriom.dev` with `/.well-known/jmap` and `/jmap/*` only; every other path is 404. Webadmin and management: `ssh -L 8180:127.0.0.1:8180 operator@<vps>` |
| TLS | one certificate for `mail.oriom.dev` from `security.acme` (HTTP-01, challenge served by Caddy); Stalwart reads it through systemd credentials and is restarted on renewal |
| Data | `/var/lib/stalwart` (RocksDB, `stateVersion` 26.05) |
| Outbound | MX delivery over IPv4 only; at most 20 messages per recipient domain per hour and 200 per sender domain per day; DKIM (RSA and Ed25519) for `oriom.dev` senders |
| Sieve | `sieve/oriom-ingest.sieve` (SMTP stage, mail from outside): sets `X-Oriom-Original-To` and `X-Oriom-Category`, removes forged copies. `sieve/oriom-categories.sieve` (global, included by the account's script): spam to Junk; registered category (`Categories/<category>` exists) to Inbox and that mailbox (the same message in both); everything else to `未登録` |
| Categories | the local part up to the first `+` or `.` (`shop.amazon@` and `shop+x@` are `shop`). Addresses with other separators get no category and land in `未登録` |
| Limits | `MemoryHigh=384M`, `MemoryMax=512M` |
| Backup | `stalwart-export.service`, started by the restic `daily` job before its snapshot: stops Stalwart (RocksDB lock), `stalwart --export` into `/var/lib/stalwart-export/data`, starts it again (about a minute of downtime; senders retry). The job stores `/var/lib/stalwart-export` |
| Health | `systemctl is-active stalwart`, `curl -s https://mail.oriom.dev/.well-known/jmap` (401 without login = up) |

## DNS (owner, Cloudflare, DNS only / not proxied)

Before the first deploy (the ACME order fails without it, and Stalwart starts with a
self-signed placeholder until it succeeds):

| Name | Type | Value |
|---|---|---|
| `mail.oriom.dev` | A | VPS IPv4 (no AAAA) |
| PTR of the VPS IPv4 | — | `mail.oriom.dev` (already set) |

Stage 1.5, after the deploy:

| Name | Type | Value |
|---|---|---|
| `in.oriom.dev` | MX 10 | `mail.oriom.dev` |
| `mail.oriom.dev` | TXT | `v=spf1 a -all` (SPF of the HELO name) |
| `oriom.dev` | TXT | the existing SPF with the VPS added: `v=spf1 ip4:<VPS IPv4> include:_spf.mx.cloudflare.net ~all` (one SPF record only; keep what is there now) |
| `s2026r._domainkey.oriom.dev` | TXT | `v=DKIM1; k=rsa; p=<RSA public key>` |
| `s2026e._domainkey.oriom.dev` | TXT | `v=DKIM1; k=ed25519; p=<Ed25519 public key>` |
| `_dmarc.oriom.dev` | TXT | `v=DMARC1; p=none; rua=mailto:postmaster@oriom.dev` (raise to `quarantine` after a few weeks of clean reports) |

Stage 2: `oriom.dev` MX 10 `mail.oriom.dev` (remove Cloudflare's MX records and Email
Routing), SPF without the Cloudflare include.

Public keys: `openssl pkey -in rsa.pem -pubout -outform DER | base64 -w0` (RSA);
`openssl pkey -in ed.pem -pubout -outform DER | tail -c 32 | base64` (Ed25519, the raw
32 bytes).

## Secrets (owner)

`containers/mail/secrets.yaml` (sops; `.sops.yaml` already has the rule). Nobody else
creates or reads it. Names and formats:

| Name | Content |
|---|---|
| `mail-admin-secret` | password of the `admin` fallback account (webadmin and management API). A crypt hash (`mkpasswd -m sha-512`) is accepted as well |
| `mail-dkim-rsa` | PEM from `openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048` |
| `mail-dkim-ed25519` | PEM from `openssl genpkey -algorithm ed25519` |

1. Create the file once: `nix develop -c sops --config .sops.yaml containers/mail/secrets.yaml`
   (`./bin/secret-edit.sh mail` edits it afterwards). PEM keys as YAML block scalars:

   ```yaml
   mail-admin-secret: <password>
   mail-dkim-rsa: |
     -----BEGIN PRIVATE KEY-----
     ...
     -----END PRIVATE KEY-----
   mail-dkim-ed25519: |
     -----BEGIN PRIVATE KEY-----
     ...
   ```

2. In `hosts/kagoya_vps/default.nix`:
   `services.oriom-mail.secrets = [ "mail-admin-secret" "mail-dkim-rsa" "mail-dkim-ed25519" ];`
   (list only names that exist in the file; a key that is not listed is not used, and
   without a DKIM key nothing is signed).
3. Commit both and deploy. A changed value restarts Stalwart.
4. Delete the local PEM files after publishing the public keys.

The secret `in.oriom.dev` address is not a sops secret: it lives only in Stalwart's
database and in the Cloudflare Worker's settings. Pick 20 or more random characters
(`openssl rand -hex 12`) and never commit it.

## Setup after the first deploy (owner)

Over `ssh -L 8180:127.0.0.1:8180 operator@<vps>`, webadmin at
`http://127.0.0.1:8180/login` as `admin`:

1. Domains: `oriom.dev` and `in.oriom.dev`.
2. Account (Individual): the owner's login, with e-mail addresses `<name>@oriom.dev` and
   `<secret>@in.oriom.dev`, role `user`, a strong password (it is also the password for
   465 and JMAP).
3. Sieve: as that account, make this the active script (JMAP `SieveScript/set` with
   `onSuccessActivateScript`; `mailtest activate-sieve` in `tests/mail.nix` shows the
   calls):

   ```sieve
   require ["include"];
   include :global "oriom-categories";
   ```

4. Categories: create a mailbox `Categories/<category>` for each registered category
   (for example `Categories/shop`). Until then the mail stays in `未登録` with the
   keyword `$cat_<category>`, so it can be moved later.
5. Cloudflare: add `<secret>@in.oriom.dev` as an Email Routing destination (the
   confirmation mail arrives in `未登録`), then deploy the Worker (design doc,
   appendix) that forwards to Gmail and to that address with `X-Oriom-Envelope-To`.
6. Gmail "Send mail as" `<name>@oriom.dev`: SMTP `mail.oriom.dev`, port 465, SSL, the
   account's login and password.

## Check

```sh
systemctl status stalwart acme-mail.oriom.dev
ss -tlnp | grep -E ':(25|465|8180) '        # 8180 on 127.0.0.1 only
journalctl -u stalwart -o cat | grep -iE 'error|warn' | tail
curl -s -o /dev/null -w '%{http_code}\n' https://mail.oriom.dev/.well-known/jmap   # 307/401
curl -s -o /dev/null -w '%{http_code}\n' https://mail.oriom.dev/login               # 404
openssl s_client -connect mail.oriom.dev:465 -quiet </dev/null 2>&1 | head -3
```

From outside: a message to `anything@in.oriom.dev` or `x@oriom.dev` on port 25 is
refused at RCPT TO; a test through the Worker lands in Inbox + `Categories/<category>`
or in `未登録`. Send one message to a Gmail address and check `dkim=pass` and
`spf=pass` in its headers (or use mail-tester.com).

"X-Forwarded-For header is missing" in the journal comes from direct requests to
127.0.0.1:8180 (SSH tunnel, health checks) and can be ignored.

## Roll back

- Mail only: `services.oriom-mail.enable = false;` and deploy. Ports 25 and 465 close,
  the Caddy site goes away, `/var/lib/stalwart` stays. Remove the `in.oriom.dev` MX (or
  the Worker's second destination) so the Worker's copy is not retried; Gmail still
  gets everything.
- Whole system: `./bin/vps-rollback.sh`, or revert the commit and deploy.
- Restore data: `sudo restic-daily restore latest --include /var/lib/stalwart-export --target /tmp/restore`,
  stop `stalwart`, move `/var/lib/stalwart/db` aside, then as the `stalwart` user
  `stalwart --config=<the unit's config> --import /tmp/restore/var/lib/stalwart-export/data`
  and start it.

## Stage 2

1. `services.oriom-mail.directInbound = true;` and deploy (oriom.dev mail accepted on
   25 with catch-all, delivered locally).
2. Webadmin: add an alias `@oriom.dev` to the owner's account (catch-all).
3. DNS: MX of `oriom.dev` to `mail.oriom.dev`, then disable Cloudflare Email Routing.
   The category rules keep working: the ingest script then reads the envelope
   recipient instead of `X-Oriom-Envelope-To`.
