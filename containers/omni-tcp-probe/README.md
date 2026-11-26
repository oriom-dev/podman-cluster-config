# Temporary Omni TCP probe

A receive-only TCP endpoint for distinguishing bicycle cellular connectivity from
failures at the production server. It never replies, authenticates a device, or
sends lock/control commands. A successful capture does not make the bicycle
online in the production management system.

## Exposure and limits

- Host: `kagoya-vps`, public IPv4 `133.18.180.180` and IPv6
  `2406:8c00:0:3462:133:18:180:180`.
- Port: **9682/TCP** on both IPv4 and IPv6. No HTTP path or TLS.
- Listeners: a systemd socket unit (`podman-omni-tcp-probe.socket`) binds
  `0.0.0.0:9682` and `[::]:9682` (v6-only) and passes them to the container by
  socket activation. Podman publishes no port and the container runs with
  `--network=none`. This avoids enabling IPv6 on the Podman network, which would
  make netavark turn on host-wide IPv6 forwarding and stop the host accepting
  router advertisements.
- DNS: `omni-probe.oriom.dev` is a CNAME to `oriom.dev`, which has both A and
  AAAA records. Use DNS-only mode, without a CDN/HTTP proxy. The receiver does
  not require a particular hostname.
- This is a deliberate, temporary exception to the normal loopback/Caddy policy.
  Cellular source addresses are unknown, so this port accepts public connections.
- Maximum 8 active connections; 64 KiB captured per connection; 30 seconds idle;
  120 seconds total lifetime. The container is read-only, unprivileged, has no
  capabilities, and is limited to 64 MiB, 32 processes, and 0.25 CPU.
- JSON logs include UTC time, connection ID, peer address, exact received bytes in
  hex, and disconnect reason. `peer` is `[address, port]` for both families, e.g.
  `["198.51.100.7", 52942]` or `["2001:db8::7", 52942]`; IPv4 clients are never
  logged as `::ffff:`-mapped addresses. Container output goes to journald; no capture file
  or additional persistent volume is created. Log retention follows host journal
  settings; per-service journal rate limiting may drop events during abuse.
- Public scanners can connect. Correlate timestamps, device IMEI/payload, and the
  recorded test action; not every incoming connection is necessarily the bike.

## Deploy and observe

Use the existing checkout on the VPS. First review its worktree, pull with
`git pull --ff-only`, then build and activate the NixOS configuration:

```sh
sudo nixos-rebuild build --flake .#kagoya-vps
sudo nixos-rebuild switch --flake .#kagoya-vps
# switch starts the socket; start the container now instead of on first connect.
sudo systemctl start podman-omni-tcp-probe.service
sudo systemctl status podman-omni-tcp-probe.socket podman-omni-tcp-probe.service --no-pager
ss -Htln 'sport = :9682'          # expect 0.0.0.0:9682 and [::]:9682
sudo journalctl -u podman-omni-tcp-probe.service --since '10 minutes ago' --no-pager
```

The `listen` event should show `"socket_activated": true` and both addresses.

Before changing the bicycle, connect from another machine over **both** IPv4 and
IPv6 and send a distinctive non-device marker each time. Confirm each hex payload
appears with the expected UTC time and the client's own address in `peer`.
Opening this port in a browser is not an HTTP health check. Use a TCP client.

```sh
printf 'OMNI-PROBE-V4\n' | nc -4 -N -w 5 omni-probe.oriom.dev 9682
printf 'OMNI-PROBE-V6\n' | nc -6 -N -w 5 omni-probe.oriom.dev 9682
```

```powershell
Test-NetConnection 133.18.180.180 -Port 9682
Test-NetConnection 2406:8c00:0:3462:133:18:180:180 -Port 9682
```

After DNS and the receiver are verified, save the bicycle settings, change only
its endpoint, and confirm a fresh firmware readback. Keep APN settings unchanged
for this comparison. Restore the original endpoint and verify it after capture:

```text
Host: iot.omnibike.lycle.app101.net
Port: 9682
IPMODE: 1
```

Connection without payload already proves a TCP path from the observed source;
receiving device-identifying data strengthens attribution. Failure to connect
still requires checking DNS, setting application, firewalls, and cellular state.
No device response protocol is implemented, so disconnect/retry is expected.

## Stop and remove after the investigation

Immediate stop. Stop the socket too: while it listens, a new connection starts the
service again.

```sh
sudo systemctl stop podman-omni-tcp-probe.socket podman-omni-tcp-probe.service
```

To remove the service and firewall exception persistently, delete
`services.omni-tcp-probe.enable = true;` (and later the import) from
`hosts/kagoya_vps/default.nix`, commit/push/pull that change, and rebuild.
Confirm the container and port listener are gone. Do not delete historical logs
until the investigation evidence has been saved.

## Local validation

No third-party Python dependencies:

```sh
python -m unittest discover -s containers/omni-tcp-probe -v
```

Tests exercise real local TCP connections: exact byte capture without a reply,
byte limits, idle and lifetime limits, rejection of excess connections, peer
address format, and inherited IPv4/IPv6 listeners as passed by systemd.

The NixOS VM test runs the module itself (systemd socket, Podman, firewall) and
connects from a second VM over IPv4 and IPv6 (needs KVM):

```sh
nix build .#checks.x86_64-linux.omni-tcp-probe -L
```
