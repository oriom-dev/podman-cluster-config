# timep-ingest (timep-collector)

The data collector of [timep](https://gitlab.com/oriom/timep) (`crates/timep-collector`,
upstream `docs/deploy-cluster.md`). It polls bus GTFS-RT feeds, JR East train positions
and the JMA AMeDAS every 30 s to 10 min, stores the raw data under
`/var/lib/timep-ingest`, and pushes statistics to the timep Worker on Cloudflare
(`https://timep.oriom.dev`, mTLS + HMAC).

| | |
|---|---|
| Host | `kagoya-vps` |
| Source | flake input `timep`, pinned to a reviewed commit in `flake.nix` (now fe69205, shared with containers/timep-app; private repository, fetched over SSH) |
| Image | built by Nix (`package.nix`: `buildRustPackage` + `dockerTools.buildLayeredImage`), loaded by `imageFile`; no `podman build` on the node |
| Listening ports | none; nothing published, no Caddy site |
| Network | with timep-app enabled: the `timep` Podman network (`--dns-search=dns.podman`); once `internal-key` is listed in `services.timep-app.secrets` it sends to `http://timep-app:8081/internal/ingest` and `TIMEP_WORKER_URL` is dropped (see containers/timep-app) |
| Outbound | HTTPS to the 17 hosts in upstream docs §3 (58eff60 added `ckan.odpt.org`, the ODPT static-GTFS catalog, daily at 4:00 with 10 s between requests). No egress filtering on the host, so nothing to change here |
| Data | `/var/lib/timep-ingest` -> `/data` (65532:65532, 0750), kept forever, in the restic `daily` job |
| Limits | `--memory=640m --cpus=1 --pids-limit=64` (measured: ~30–70 MB) |
| Hardening | uid 65532, `--read-only` (writable: `/data`, `/tmp` tmpfs 16 MB), `--cap-drop=ALL`, `no-new-privileges` |
| Stop | `--stop-timeout=30`: the collector sees SIGTERM only between HTTP requests (timeouts up to 120 s), so a slow request can delay it; a SIGKILL after that loses at most the current minute |
| Health | `timep-collector health` (exec form; start period 3 min, every 60 s, 3 retries). Unhealthy does **not** restart the container: it also turns unhealthy when an external source (e.g. doko-train) is down |

## Why the image is built by Nix

The upstream Dockerfile compiles Rust in `rust:1.96-slim`. With `lib/local-image.nix`
that build would run in `preStart` on the 3 vCPU / 2.9 GiB VPS: minutes of CPU, a
large memory peak next to live services, and docker.io, gcr.io and crates.io all
reachable at start. Built by Nix, the binary and image are produced on the
workstation that builds the system (`bin/vps-deploy.sh` builds locally) and are
copied with the closure; `Cargo.lock` checksums keep it offline and reproducible.
The image tag is the image's output hash. Podman also ignores a Dockerfile
`HEALTHCHECK` for OCI images, so the health check is declared in `default.nix`.

## Secrets (owner)

Nothing is needed for the first deploy: without secrets the collector runs, skips the
ODPT feeds, and keeps statistics in `/data/outbox/` until it can send them.

| Key in `secrets.yaml` | Used as |
|---|---|
| `odpt-consumer-key` | env var `ODPT_CONSUMER_KEY` (ODPT feeds and Tokyo Metro info) |
| `stats-token` | env var `CF_STATS_TOKEN` (HMAC key for the Worker's `POST /admin/ingest`, 32+ chars, same value as the Worker secret) |
| `client-key` | PEM file, the private key of the client certificate, mounted at `/run/secrets/timep/client.key` (owner 65532, 0400) |

The client certificate itself is public: commit it (e.g. `containers/timep-ingest/client.pem`)
and set `services.timep-ingest.clientCertificate = ./client.pem;` (mounted at
`/run/secrets/timep/client.pem`), together with `client-key`.

To add them:

1. Create or edit the file (the first time `bin/secret-edit.sh` refuses a missing file,
   so call sops directly; `.sops.yaml` already has the rule):
   `nix develop -c sops --config .sops.yaml containers/timep-ingest/secrets.yaml`
   and add the keys above (PEM as a YAML block scalar, `client-key: |`).
   Afterwards `./bin/secret-edit.sh timep-ingest` works.
2. List the keys you added in `hosts/kagoya_vps/default.nix`:
   `services.timep-ingest.secrets = [ "odpt-consumer-key" "stats-token" "client-key" ];`
   (client-key goes with clientCertificate). Only list keys that are in the file: sops-nix checks
   each listed key at build time, and a missing one fails the whole host build.
3. Commit both files and deploy. A changed value restarts the container.

## Deploy and check

```sh
./bin/vps-deploy.sh
# on the VPS
systemctl status podman-timep-ingest
journalctl -u podman-timep-ingest -o cat | grep -m1 '^start'   # odpt_key=/worker=/client_cert= set or unset
podman healthcheck run timep-ingest && podman inspect timep-ingest --format '{{.State.Health.Status}}'
podman stats --no-stream timep-ingest
ls -l /var/lib/timep-ingest
```

Outside service hours (from the timetable, else 0:30–5:00 JST) an empty doko-train response counts as success (since f2f5af7). 58eff60 polls all 78 doko-train lines, spread over each minute (about 81 requests/min to doko-train.jp).
After adding the ODPT key, check `status.json` `hosts` for new redirect targets
(upstream docs §3).

## Roll back

- Stop only this service: set `services.timep-ingest.enable = false;` and deploy. The data
  in `/var/lib/timep-ingest` and the backups stay.
- Whole system: `./bin/vps-rollback.sh`, or revert the commit and deploy.
- Restore data: `sudo restic-daily restore latest --include /var/lib/timep-ingest --target /tmp/restore`.

## Updating the collector

Change the commit in the `timep` input URL in `flake.nix`, run
`nix flake lock --update-input timep`, and have the new commit reviewed first. A plain
`nix flake update` does not move it.

## Test

`nix build .#vmTests.timep-ingest -L` (2 QEMU VMs, needs KVM): runs the module offline
without secrets and with fake secrets, and checks the hardening, the data directory,
secret delivery and that the health check works.
