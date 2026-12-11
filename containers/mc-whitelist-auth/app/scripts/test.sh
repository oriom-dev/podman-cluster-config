#!/usr/bin/env bash
# Runs the compiled tests (dist/test) against a throwaway PostgreSQL on a Unix socket.
# Needs initdb/pg_ctl on PATH (postgresql in the Nix build, or `nix shell`).
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'pg_ctl -D "$tmp/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$tmp"' EXIT

initdb -D "$tmp/data" -U test --auth=trust --no-instructions >/dev/null
pg_ctl -D "$tmp/data" -l "$tmp/log" -w \
  -o "-c listen_addresses= -k $tmp -c fsync=off" start >/dev/null
createdb -h "$tmp" -U test mca_test

export TEST_DATABASE_URL="postgresql://test@/mca_test?host=$tmp"
cd "$here"
node --test --test-concurrency=1 'dist/test/*.test.js'
