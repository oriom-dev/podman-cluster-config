# Nodes built from the generic image

First step of the node-autojoin design: build `home-desktop` (first as
`home-desktop-next`, "Names" below) on desktop-1 from
a declarative, generic image, let it make its own keys, and register it through two
owner gates. The pull-based deployment (design §5) does not exist yet; until it
does, a registered node is deployed with `bin/node-deploy.sh` over the tailnet.

| Path | What |
|---|---|
| `_base/node.nix` | The generic node: sshd on the tailnet only, tailscale, zram swap, operator with the admin keys |
| `_base/default.nix` | `node.nix` + the Hyper-V VHDX (`nix build .#node-image-hyperv`) |
| `_base/kvp.nix` | Reads the KVP items provision.ps1 sets (name, address, join key) |
| `_base/identity.nix` | First boot: SSH host key, PQ age key (secrets holders), `bundle.json`, console fingerprint |
| `_base/join.nix` | Joins Headscale as `tag:pending` with the one-time key from KVP |
| `_base/data-disk.nix` | Blank data disk → btrfs `@data` at `/srv/data`, snapper snapshots |
| `_base/admin-keys.nix` | Management keys |
| `hyperv/provision.ps1` | Creates the VM (owner, administrator PowerShell) |
| `home-desktop/` | The node's own configuration, deployed after registration |
| `ssh_config.example` | SSH over the admin tailnet with the Windows agent |
| `../lib/node-bundle.nix` | Fingerprint of a bundle; `nix flake check` re-checks `nodes/*/bundle.json` |
| `../tests/node-identity.nix` | VM test of all of the above except Hyper-V itself |

## Steps

Owner gates are marked 🔑. Everything else is a script.

1. Build the image and stage it on S: (WSL, `nix develop`):
   `nix build .#node-image-hyperv` and copy the `.vhdx` to
   `S:\HyperV\staging\node-image-hyperv.vhdx` (note its sha256 for `-ImageSha256`).
   provision.ps1 puts the system disk (root and Nix store, at most 32 GB) on C:
   and the data disk on S:; `-SystemDrive S` keeps everything off C:.
2. 🔑 Administrator Windows PowerShell on desktop-1:
   `provision.ps1 -NodeName home-desktop-next -VmName kytos-home-desktop -Ipv4 10.250.0.3 -ImagePath S:\HyperV\staging\node-image-hyperv.vhdx`.
   The VM starts, receives its name and address through KVP, makes its keys and
   shows `node home-desktop-next  registration fingerprint xxxx-…` on its console
   (`vmconnect localhost kytos-home-desktop`). Write the fingerprint down.
3. 🔑 Join key: `bin/node-preauth.sh tag:pending` (key to the clipboard), then
   `provision.ps1 -VmName kytos-home-desktop -Action SetJoinKey` and paste. The node
   joins as `tag:pending`. Then `-Action ClearJoinKey`.
4. Management terminal: `bin/admin-tailnet.sh up` (the first time:
   🔑 `bin/node-preauth.sh tag:admin --stdout | bin/admin-tailnet.sh up`;
   bring it up before taking a deploy lock, or take the lock with
   `flock -o LOCK cmd` so a daemon started by cmd does not keep it), then
   `bin/node-bundle.sh home-desktop-next <tailnet IP>`. It writes
   `nodes/home-desktop-next/bundle.json` and prints the fingerprint, the
   known_hosts line and the `.sops.yaml` key.
5. Registration PR (a bot may open it): `bundle.json`, the known_hosts line in
   `nodes/known_hosts`, the age recipient in `.sops.yaml` for
   `containers/backup-receiver`, `sops updatekeys containers/backup-receiver/secrets.yaml`
   (🔑 owner, needs the operator age key), and the node's name on the `Host` line
   of `nodes/ssh_config`. Known hosts and SSH use the tailnet name, not the address.
   🔑 Merge after comparing the PR's fingerprint with the console.
6. 🔑 On the VPS: `headscale nodes tag -i <id> -t <tag> …`, one `-t` for each tag
   the node declares in `oriom.node.tags` (`nix eval
   'path:.#nixosConfigurations.<name>.config.oriom.node.tags'`; default
   `tag:worker`). The reconciler of design §2.4 does this later.
7. `bin/node-deploy.sh home-desktop-next` from the merged main.

## Names

Kytos is the name of this cluster. Node names are role names: the host name, the
tailnet name, `nodes/<name>` and the k3s node are all `home-desktop`, `worker-1`
and so on. Only the Hyper-V VM says what it belongs to: `kytos-<node name>`
(provision.ps1's default; the old VM `home-desktop` keeps its name until it is
removed).

The replacement of home-desktop cannot take the name while the old VM still owns
it (tailnet name, `nixosConfigurations.home-desktop`, `hosts/home_desktop`). So:

| Phase | Hyper-V VM | Node (host, tailnet, `nodes/`, flake) |
|---|---|---|
| Old | `home-desktop` | `home-desktop` (`hosts/home_desktop`) |
| Cut-over | `kytos-home-desktop` | `home-desktop-next` |
| After the cut-over (now) | `kytos-home-desktop` (unchanged) | `home-desktop`; the old VM is `home-desktop-old` (stopped) |

The rename after the cut-over, with the old VM stopped and its data moved (done
2026-12-13):

1. 🔑 VPS: `headscale nodes rename -i <old id> home-desktop-old`, then
   `headscale nodes rename -i <new id> home-desktop` (tailnet names are unique).
2. A commit: `git mv nodes/home-desktop-next nodes/home-desktop`, `name =
   "home-desktop"`, and the bundle's name with its fingerprint recomputed from the
   same keys (`lib/node-bundle.nix`); `hosts/home_desktop` becomes
   `nixosConfigurations.home-desktop-old` (kept for a rollback until the old VM is
   removed); flake, `.sops.yaml`, `nodes/known_hosts`, `nodes/ssh_config` and the
   offsite receiver follow. No new console comparison is needed: the keys are the
   registered ones.
3. `bin/node-deploy.sh home-desktop`: node-identity rewrites its name and bundle
   (same keys; `_base/identity.nix`), which must equal the committed bundle. Then
   on the node `sudo hostname home-desktop` (switch does not change the running
   kernel's name) and `sudo tailscale set --hostname=home-desktop` (the name the
   node reports, shown by the dashboard).

The tailnet IP does not change with the name. The offsite backup finds its
receiver by the tailnet name (`containers/backup/offsite.nix`).

## Management key

The owner's `id_mldsa44_ed25519` on Windows is `ssh-mldsa44-ed25519@openssh.com`,
the pre-standard name of Win32-OpenSSH 10.4p1. OpenSSH 10.6p2 (this nixpkgs: sshd on
the nodes, `ssh` in the devShell) only knows `ssh-mldsa44-ed25519` and refuses it;
WSL's global ssh (10.3p1) and Win32-OpenSSH 9.5p2 know no ML-DSA at all.

Decided (owner, 2026-12-12): a new key with the standard name, made by the owner in
WSL with the devShell's OpenSSH (`ssh-keygen -t mldsa44-ed25519`), kept in WSL as
`~/.ssh/id_mldsa44_ed25519` with a passphrase, and loaded into a WSL ssh-agent
only while it is used. Its public key is `_base/admin-keys/desktop1-wsl-mldsa44.pub`
(`SHA256:/PVtWF0sCqGiQQNDEbz+W4ek1DchWOBqd3dEfTlmwC8`). The nodes also accept the
`desktop1` Ed25519 key from the Windows agent until it is removed; the key exchange
is post-quantum either way (mlkem768x25519).

## Snapshots

Routine: snapper on `/srv/data`, hourly, keeping 24 hourly, 7 daily and 4 weekly
snapshots in `/srv/data/.snapshots` (same disk; not a backup). Restore a file with
`cp /srv/data/.snapshots/<n>/snapshot/<path> …` or `snapper -c data undochange`.
The root file system is ext4 (the Hyper-V image builder only makes ext4 with a
partition table); NixOS generations cover the system, and keys are rebuilt, not
restored. Before a risky change the owner takes a Hyper-V production checkpoint.
