#!/usr/bin/env bash

[[ $# -eq 1 ]] || fail 'stage requires the system path'
acquire_remote_lock
[[ ! -e $TRANSACTION_FILE ]] || fail 'another deployment transaction is active'
valid_system "$1" || fail "copied system is missing or invalid: $1"
set_profile "$CANDIDATE_PROFILE" "$1"
printf 'staged_system=%s\n' "$1"
