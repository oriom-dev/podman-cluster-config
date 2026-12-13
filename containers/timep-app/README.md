# timep-app

The web app of [timep](https://gitlab.com/oriom/timep) (`crates/timep-app`, upstream
`docs/design-app.md` §9): passkey login by invitation, route search and the delay
statistics the collector (`containers/timep-ingest`) sends it.

| | |
|---|---|
| Host | `kagoya-vps` |
| Source | flake input `timep`, pinned to a reviewed commit in `flake.nix` (now fe69205; the collector uses the same input; private repository, fetched over SSH with the operator key) |
| Image | built by Nix (`package.nix`: `buildNpmPackage` for the Svelte UI, `buildRustPackage` with the UI embedded, `dockerTools.buildLayeredImage`), loaded by `imageFile`; no `podman build` on the node |
| Public port | container 8080 (plain HTTP) -> `127.0.0.1:3030` only. Caddy serves `timep.oriom.dev` only with `services.timep-app.public = true` (default off) |
| Internal port | container 8081 (`POST /internal/ingest`, HMAC), not published. Reachable only on the `timep` Podman network (10.89.200.0/24), where the collector also runs. Caddy never proxies it and answers 404 for `/internal/*` |
| Name resolution | both containers use `--dns-search=dns.podman`, so `timep-app` resolves only inside the network |
| TIMEP_TRUSTED_PROXIES | `10.89.200.1`, the network gateway: rootful netavark masquerades loopback port forwards to it, so Caddy's connections come from there (checked in `tests/timep-app.nix` with `ss` in the container's namespace) |
| Data | `/var/lib/timep` (65532, 0750): `timep.db` (WAL), `network/` (route index), `backup/`, `timetable/` (root, 0755, put there by a person; design §9.7) |
| Backup | `timep-backup.timer` 2:30 JST: `timep-app backup` (VACUUM INTO) into `backup/`, the two newest kept; the restic `daily` job stores `/var/lib/timep/backup` |
| build-network | `timep-build-network.timer` 4:30 JST: same image, `--network=none`, `--memory=256m --cpus=1 --pids-limit=64`, read-only mounts of `/var/lib/timep-ingest` and `timetable/`. Exit 1 = the new index was not switched in (or nothing to read); a person looks |
| Limits | app `--memory=512m --cpus=1 --pids-limit=256`; build-network `--memory=256m` (measured peak 73 MB nationwide; raise when data is added) |
| Hardening | uid 65532, `--read-only` (writable: `/var/lib/timep`, `/tmp` tmpfs 64 MB), `--cap-drop=ALL`, `no-new-privileges`, journald logs |
| Health | `timep-app health` (exec form; GET /health, which touches the DB; start period 60 s, every 30 s, 3 retries) |

## Secret (owner)

Only `internal-key` (HMAC key of the internal port, 32+ characters, e.g.
`openssl rand -base64 48`). The same file is mounted read-only into the app and the
collector at `/run/secrets/timep-app/internal-key` (inside the containers `/run/secrets/timep/internal-key`) (owner 65532, 0400). Without it both
start: the app answers 503 on 8081 and the collector keeps statistics in its outbox.

1. `nix develop -c sops --config .sops.yaml containers/timep-app/secrets.yaml` and add
   `internal-key: <value>` (`.sops.yaml` already has the rule).
2. In `hosts/kagoya_vps/default.nix`: `services.timep-app.secrets = [ "internal-key" ];`
3. Commit both and deploy. The collector then gets `TIMEP_INGEST_URL` and sends its
   outbox to the app; a changed value restarts both containers.

## Publishing

1. On the VPS, check that `TIMEP_TRUSTED_PROXIES` (10.89.200.1) is the address host
   connections to 127.0.0.1:3030 come from. Open a connection and read its peer inside
   the app's network namespace; every peer must be `10.89.200.1`:

   ```sh
   (exec 3<>/dev/tcp/127.0.0.1/3030; sleep 10) &
   sleep 1
   sudo nsenter -t "$(sudo podman inspect timep-app --format '{{.State.Pid}}')" -n \
     ss -tnH state established '( sport = :8080 )'
   # 0  0  10.89.200.x:8080  10.89.200.1:NNNNN
   ```

   Anything else (e.g. 127.0.0.1 or the container's own address): do not publish; set
   `services.timep-app.trustedProxies` to the address seen and deploy again.
2. After the owner's OK: a DNS-only CNAME `timep.oriom.dev` -> `oriom.dev` (it then
   follows oriom.dev's A and AAAA). Check both before deploying:
   `dig +short A timep.oriom.dev` and `dig +short AAAA timep.oriom.dev`.
3. `services.timep-app.public = true;` and deploy. Caddy gets the certificate by ACME.
   Run step 1 once more with a request through Caddy
   (`curl -s https://timep.oriom.dev/health`) and the same `ss`.

## First administrator

Run on the VPS by the owner (the code is shown only once; do not paste it into chats or
tickets):

```sh
sudo podman exec timep-app "$(sudo podman inspect timep-app --format '{{index .Config.Entrypoint 0}}')" \
  admin invite --role admin --note owner
```

Open the link, enter a display name and register a passkey. It expires in 72 h; list
with `admin invites`, revoke with `admin revoke-invite <id>`.

## Check

```sh
systemctl status podman-timep-app podman-timep-network
podman inspect timep-app --format '{{.State.Health.Status}}'
curl -s -H 'Host: timep.oriom.dev' http://127.0.0.1:3030/health
systemctl list-timers timep-build-network timep-backup
journalctl -u timep-build-network -o cat | tail
podman stats --no-stream timep-app timep-ingest
```

## Roll back

- App only: `services.timep-app.enable = false;` and deploy. The collector leaves the
  `timep` network and goes back to its previous settings; `/var/lib/timep` and its
  backups stay.
- Whole system: `./bin/vps-rollback.sh`, or revert the commit and deploy.
- Once the app has run timep 8827413 or later (migration 0003, text invite ids), do not
  go back to an older image with the same database: invites break (the old binary fails
  with `Invalid column type Text`, and invites it creates have a NULL id). Go back only
  together with a copy of `timep.db` taken before the upgrade.
- Restore the database: stop `podman-timep-app`, `sudo restic-daily restore latest --include /var/lib/timep/backup --target /tmp/restore`, copy the newest `timep-<date>.db` to `/var/lib/timep/timep.db` (owner 65532, remove `timep.db-wal` and `-shm`), start it.
