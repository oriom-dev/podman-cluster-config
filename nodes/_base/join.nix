# Joins the Headscale tailnet with the owner's one-time key (gate 1 of the
# node-autojoin design §2.2). The owner issues the key on the VPS
# (bin/node-preauth.sh: tag:pending, single use, 30 minutes) and hands it to the VM
# with `provision.ps1 -Action SetJoinKey`, which puts it in the KVP item
# `oriom-join-key`. No SSH path is needed for this: the VM has no inbound path from
# the host, and tag:pending may do nothing on the tailnet.
#
# The key is written to a root-only file under /run for `tailscale up` and removed
# right after. A key that fails (expired, used) is not retried; the service waits
# for a different one. Once joined, the node stays joined across reboots
# (tailscaled state), and the service exits at once.
{ config, lib, pkgs, ... }:
let
  cfg = config.oriom.node;
in
{
  options.oriom.node.loginServer = lib.mkOption {
    type = lib.types.str;
    default = "https://headscale.oriom.dev";
  };

  config.systemd.services.node-join = {
    description = "Join the tailnet with the one-time key from Hyper-V KVP";
    wantedBy = [ "multi-user.target" ];
    after = [ "tailscaled.service" "node-identity.service" "network-online.target" ];
    wants = [ "network-online.target" ];
    requires = [ "tailscaled.service" "node-identity.service" ];
    path = with pkgs; [ coreutils gnugrep config.services.tailscale.package cfg.kvp.package ];
    serviceConfig = {
      Type = "simple";
      Restart = "on-failure";
      RestartSec = 30;
      RuntimeDirectory = "node-join";
      RuntimeDirectoryMode = "0700";
    };
    script = ''
      set -u
      joined() {
        tailscale status --json 2>/dev/null | grep -q '"BackendState": *"Running"'
      }
      # tailscaled needs a moment after start to report its state.
      for _ in $(seq 30); do
        state=$(tailscale status --json 2>/dev/null | grep -o '"BackendState": *"[A-Za-z]*"' || true)
        [ -n "$state" ] && break
        sleep 1
      done
      # Joined before: tailscaled logs in again by itself from its state, so the
      # (used) key still in KVP must not be tried. The marker survives reboots.
      if joined || [ -e /var/lib/node-identity/joined ]; then
        echo "already on the tailnet"
        exit 0
      fi
      name=$(cat /var/lib/node-identity/name)
      tried=""
      while :; do
        key=$(kvp-get oriom-join-key || true)
        sum=$(printf '%s' "$key" | sha256sum | cut -c 1-16)
        if [ -z "$key" ] || [ "$sum" = "$tried" ]; then
          sleep 10
          continue
        fi
        tried=$sum
        f=$RUNTIME_DIRECTORY/key
        printf '%s' "$key" > "$f"
        unset key
        if tailscale up --login-server=${lib.escapeShellArg cfg.loginServer} --auth-key="file:$f" \
             --hostname="$name" --reset --accept-dns=false --netfilter-mode=off --timeout=60s; then
          rm -f "$f"
          touch /var/lib/node-identity/joined
          echo "joined the tailnet as $name: $(tailscale ip -4)"
          exit 0
        fi
        rm -f "$f"
        echo "the join key was refused; waiting for a new one (provision.ps1 -Action SetJoinKey)" >&2
      done
    '';
  };
}
