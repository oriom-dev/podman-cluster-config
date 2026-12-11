#!/usr/bin/env bash

[[ $# -eq 0 ]] || fail 'status accepts no arguments'
acquire_remote_lock
rollback_system=unavailable
candidate_system=none
transaction=none
[[ -e $ROLLBACK_PROFILE ]] && rollback_system=$(readlink -e "$ROLLBACK_PROFILE")
[[ -e $CANDIDATE_PROFILE ]] && candidate_system=$(readlink -e "$CANDIDATE_PROFILE")
[[ -e $TRANSACTION_FILE ]] && transaction=$(sed -n '1p' "$TRANSACTION_FILE")
if [[ -z $(git -C "$REPOSITORY" status --porcelain=v1 --untracked-files=all) ]]; then
  remote_tree=clean
else
  remote_tree=dirty
fi
printf 'remote_commit=%s\nremote_tree=%s\nactive_system=%s\npersistent_system=%s\nrollback_system=%s\ntransaction=%s\n' \
  "$(git -C "$REPOSITORY" rev-parse HEAD)" "$remote_tree" \
  "$(readlink -e /run/current-system)" "$(readlink -e /nix/var/nix/profiles/system)" \
  "$rollback_system" "$transaction"
printf 'candidate_system=%s\n' "$candidate_system"
if [[ -r $GC_STATUS_FILE ]]; then
  sed 's/^/nix_gc_/' "$GC_STATUS_FILE"
else
  printf 'nix_gc_last_run=never\n'
fi
nixos-version --json
systemctl show mosimo-pds mosimo-bsaf mosimo-bsaf-publisher \
  podman-cluster-hello podman-jpost-api podman-mc-whitelist-db podman-mc-whitelist-auth podman-mc-velocity \
  --property=Id,ActiveState,SubState,NRestarts,ExecStart
# Minecraft status ping (containers/mc-velocity/status.nix): mc_velocity=up, mc_<server>=up|down.
if [[ -r /run/mc-status/status ]]; then
  sed 's/^/mc_/' /run/mc-status/status
fi
