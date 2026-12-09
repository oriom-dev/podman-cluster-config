#!/usr/bin/env bash

[[ $# -eq 1 ]] || fail 'stage requires the system path'
acquire_remote_lock
[[ ! -e $TRANSACTION_FILE ]] || fail 'another deployment transaction is active'
# Exit 3 tells the client the copy itself is gone, so copying again can help.
if ! valid_system "$1"; then
  printf 'error: copied system is missing or invalid: %s\n' "$1" >&2
  exit 3
fi
set_profile "$CANDIDATE_PROFILE" "$1"
printf 'staged_system=%s\n' "$1"
