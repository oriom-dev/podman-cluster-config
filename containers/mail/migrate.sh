# oriom-mail-migrate: copy the accounts of Stalwart 0.15 into 1.x with vandelay
# (README, "Stalwart 1.x"). Run as root.
#
#   oriom-mail-migrate archive [DUMP]   0.15 -> archives (stage 3, and again at the switch)
#   oriom-mail-migrate inspect          what the archives hold (counts)
#   oriom-mail-migrate accounts [DUMP]  create the 1.x accounts (1.x installed; at the switch)
#   oriom-mail-migrate export           archives -> 1.x (--update-keywords)
#   oriom-mail-migrate check            message and mailbox counts, archive and 1.x
#
# 0.15 is never written: the accounts are read from a dump of stalwart-export
# (default @DUMP@), loaded into a throwaway 0.15 that listens on 127.0.0.1:@SCRATCH_PORT@
# only, with a master user whose password is made for the run and never shown. The
# throwaway copy is deleted afterwards; the archives stay in @WORK@/archive (root
# only). Message contents are never printed: only names, addresses and counts.
#
# `accounts` copies each account's password hash and TOTP URL from the dump into the
# 1.x account (1.x takes a hash as it is), so the password and the authenticator app
# keep working; nobody sees them. The 1.x account is named after the 0.15 primary
# address (the first one): 1.x has no separate primary, the account address is
# <name>@domain. The 0.15 name and the addresses of the account and of its sending
# identities become aliases (0.15's catch-all covered them; 1.x refuses an identity
# whose address is not the account's).
#
# `accounts`, `export` and `check` put 1.x in maintenance while they run: stalwart.service
# restarts in recovery mode on 127.0.0.1:@V1_PORT@ only (no SMTP, IMAP or Caddy), with an
# administrator whose password is made for the run (credential oriom-mail-maintenance in
# /run/credstore, root only), and restarts normally at the end. The recovery
# administrator's own password is not needed (admin-password-hash holds only its hash).
set -euo pipefail
umask 077

WORK=@WORK@
DUMP_DEFAULT=@DUMP@
PORT=@SCRATCH_PORT@
V1_URL=http://127.0.0.1:@V1_PORT@
DOMAIN=@DOMAIN@
MAINT=/run/credstore/oriom-mail-maintenance

SCRATCH=$WORK/scratch
ARCHIVE=$WORK/archive
ACCOUNTS=$WORK/accounts.json
PID=""
LPASS=""
V1_PASS=""
KEEP_SCRATCH=0

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
mkdir -p "$WORK" "$ARCHIVE"
chmod 0700 "$WORK"

cleanup() {
  if [ -n "$PID" ]; then
    kill -INT "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
  fi
  [ "$KEEP_SCRATCH" = 1 ] || rm -rf "$SCRATCH"
  if [ -n "$V1_PASS" ]; then
    rm -f "$MAINT"
    echo "1.x: back to normal operation"
    systemctl restart stalwart.service || echo "1.x did not start again: systemctl status stalwart" >&2
  fi
}
trap cleanup EXIT

# 1.x in maintenance (see the top): recovery mode on $V1_URL only, one-time password.
v1_maintenance() {
  [ -z "$V1_PASS" ] || return 0
  systemctl cat stalwart.service > /dev/null 2>&1 || { echo "no stalwart.service (1.x) here" >&2; exit 1; }
  V1_PASS=$(head -c 32 /dev/urandom | base64 | tr -d '/+=')
  mkdir -p /run/credstore
  chmod 0700 /run/credstore
  printf '%s' "$V1_PASS" > "$MAINT"
  chmod 0400 "$MAINT"
  echo "1.x: maintenance (recovery mode on $V1_URL only)"
  systemctl restart stalwart.service
  for _ in $(seq 120); do
    curl -sf -m 2 -o /dev/null "$V1_URL/healthz/live" && return 0
    sleep 1
  done
  echo "1.x did not start in maintenance" >&2
  exit 1
}

# curl as USER (USER%admin acts as that account) on 1.x; the password goes through
# stdin, not the command line.
v1_curl() {
  local user=$1
  shift
  printf 'user = "%s:%s"\n' "$user" "$V1_PASS" | curl -K - "$@"
}

# Load DUMP into a throwaway 0.15 on 127.0.0.1:$PORT and start it.
start_scratch() {
  local dump=$1
  [ -d "$dump" ] && [ -n "$(ls -A "$dump")" ] || { echo "no dump in $dump" >&2; exit 1; }
  rm -rf "$SCRATCH"
  mkdir -p "$SCRATCH"
  LPASS=$(head -c 32 /dev/urandom | base64 | tr -d '/+=')
  cat > "$SCRATCH/config.toml" <<EOF
[store.rocksdb]
type = "rocksdb"
path = "$SCRATCH/db"
compression = "lz4"
[storage]
data = "rocksdb"
fts = "rocksdb"
blob = "rocksdb"
lookup = "rocksdb"
directory = "internal"
[directory.internal]
type = "internal"
store = "rocksdb"
[server]
hostname = "scratch.invalid"
[server.listener.http]
bind = ["127.0.0.1:$PORT"]
protocol = "http"
[http]
url = "'http://127.0.0.1:$PORT'"
[authentication.fallback-admin]
user = "admin"
secret = "$LPASS"
[authentication.master]
user = "master"
secret = "$LPASS"
[tracer.stdout]
type = "stdout"
level = "warn"
enable = true
[queue.strategy]
route = "'local'"
[resolver]
type = "custom"
custom = ["udp://127.0.0.1:53"]
timeout = "1s"
attempts = 1
[spam-filter]
resource = "file:///dev/null"
[webadmin]
resource = "file:///dev/null"
[config]
local-keys = ["store.*", "directory.*", "tracer.*", "server.*", "certificate.*", "config.local-keys.*", "authentication.fallback-admin.*", "authentication.master.*", "storage.*", "queue.*", "resolver.*", "spam-filter.*", "webadmin.*", "http.*"]
EOF
  echo "loading $dump into a throwaway 0.15 (127.0.0.1:$PORT)"
  @S015@ --config="$SCRATCH/config.toml" --import "$dump" > "$SCRATCH/import.log" 2>&1 \
    || { echo "import failed (log: $SCRATCH/import.log, kept until the next run)" >&2; KEEP_SCRATCH=1; exit 1; }
  @S015@ --config="$SCRATCH/config.toml" > "$SCRATCH/run.log" 2>&1 &
  PID=$!
  for _ in $(seq 120); do
    curl -sf -m 2 -o /dev/null "http://127.0.0.1:$PORT/healthz/live" && return 0
    kill -0 "$PID" 2>/dev/null || { echo "the throwaway 0.15 exited" >&2; exit 1; }
    sleep 0.5
  done
  echo "the throwaway 0.15 did not start" >&2
  exit 1
}

scratch_get() { curl -sf -u "admin:$LPASS" "http://127.0.0.1:$PORT$1"; }

# Individual accounts: name, addresses, and the addresses of their identities.
list_accounts() {
  local names name acc ids
  names=$(scratch_get "/api/principal?types=individual&limit=1000" | jq -r '.data.items[].name')
  echo "[" > "$ACCOUNTS.new"
  local first=1
  for name in $names; do
    acc=$(curl -sf -u "$name%master:$LPASS" "http://127.0.0.1:$PORT/jmap/session" \
      | jq -r '.primaryAccounts["urn:ietf:params:jmap:mail"] // empty')
    ids="[]"
    if [ -n "$acc" ]; then
      ids=$(curl -sf -u "$name%master:$LPASS" -H 'Content-Type: application/json' \
        "http://127.0.0.1:$PORT/jmap/" -d "$(jq -nc --arg a "$acc" '{using: ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail", "urn:ietf:params:jmap:submission"], methodCalls: [["Identity/get", {accountId: $a, properties: ["email"]}, "i"]]}')" \
        | jq -c '[.methodResponses[0][1].list[].email]')
    fi
    [ $first = 1 ] || echo "," >> "$ACCOUNTS.new"
    first=0
    scratch_get "/api/principal/$name" \
      | jq -c --argjson ids "$ids" '{name: .data.name, emails: ([.data.emails] | flatten), identities: $ids}' >> "$ACCOUNTS.new"
  done
  echo "]" >> "$ACCOUNTS.new"
  jq -c . "$ACCOUNTS.new" > "$ACCOUNTS"
  rm -f "$ACCOUNTS.new"
}

# Accounts not moved (space separated; MIGRATE_SKIP overrides): 0.15's "admin" is the
# management account (no mail), and 1.x's recovery administrator already has the name.
SKIP=${MIGRATE_SKIP-admin}
account_names() {
  jq -r --arg skip "$SKIP" '($skip | split(" ")) as $s | .[].name | select(. as $n | $s | index($n) | not)' "$ACCOUNTS"
}
local_part() { echo "${1%@*}"; }
# The 1.x name of a 0.15 account: the local part of its primary address (the first
# address of the domain), else its 0.15 name.
v1_name() {
  jq -r --arg n "$1" --arg dn "$DOMAIN" '.[] | select(.name == $n)
    | [.emails[] | select(. != null and endswith("@" + $dn) and (startswith("@") | not))]
    | (first // $n) | split("@")[0]' "$ACCOUNTS"
}

cmd_archive() {
  local dump=${1:-$DUMP_DEFAULT} name t0 t1
  start_scratch "$dump"
  list_accounts
  echo "accounts: $(account_names | tr '\n' ' ')"
  [ -z "$SKIP" ] || echo "not moved: $SKIP"
  for name in $(account_names); do
    t0=$(date +%s)
    VANDELAY_PASSWORD=$LPASS vandelay --color never import jmap -q \
      --url "http://127.0.0.1:$PORT" --auth-basic "$name%master" --account-name "$name" \
      "$ARCHIVE/$(local_part "$name").sqlite"
    t1=$(date +%s)
    echo "$name: archived in $((t1 - t0)) s"
  done
  cmd_inspect
}

cmd_inspect() {
  local a
  for a in "$ARCHIVE"/*.sqlite; do
    [ -e "$a" ] || { echo "no archives yet"; return 0; }
    echo "== $(basename "$a" .sqlite) ($(du -h "$a" | cut -f1))"
    vandelay --color never inspect "$a"
  done
}

v1_cli() {
  STALWART_URL=$V1_URL STALWART_USER=admin STALWART_PASSWORD=$V1_PASS \
    HOME=$WORK XDG_CACHE_HOME=$WORK/.cache stalwart-cli --no-color "$@"
}

cmd_accounts() {
  local dump=${1:-$DUMP_DEFAULT} dom name lp secrets body
  start_scratch "$dump"
  list_accounts
  v1_maintenance
  dom=$(v1_cli query Domain --json | jq -r --arg d "$DOMAIN" 'select(.name == $d) | .id' | head -1)
  [ -n "$dom" ] || { echo "no domain $DOMAIN in 1.x" >&2; exit 1; }
  for name in $(account_names); do
    lp=$(v1_name "$name")
    # The account exists when the recovery administrator can open its JMAP session.
    if v1_curl "$lp@$DOMAIN%admin" -sf -o /dev/null "$V1_URL/jmap/session"; then
      echo "$lp: already in 1.x"
      continue
    fi
    # Password hash and TOTP URL straight from the dump into the request body; not
    # printed, not written to a file.
    secrets=$(scratch_get "/api/principal/$name" | jq -c '[.data.secrets // [] | flatten[]]')
    body=$(jq -nc --arg n "$lp" --arg d "$dom" --arg dn "$DOMAIN" --argjson s "$secrets" \
      --argjson a "$(jq -c --arg n "$name" '.[] | select(.name == $n)' "$ACCOUNTS")" '
      ([$a.emails[], $a.identities[]] | map(select(. != null and endswith("@" + $dn) and (startswith("@") | not)))
        | map(split("@")[0]) | . + [$a.name | split("@")[0]] | unique | map(select(. != $n))) as $aliases
      | ($s | map(select(startswith("$") and (startswith("$app$") | not))) | first) as $hash
      | ($s | map(select(startswith("otpauth://"))) | first) as $otp
      | {name: $n, domainId: $d,
         aliases: ($aliases | to_entries | map({key: (.key | tostring), value: {name: .value, domainId: $d, enable: true}}) | from_entries),
         credentials: (if $hash then {"0": ({"@type": "Password", secret: $hash}
           + (if $otp then {otpUrl: $otp} else {} end))} else {} end)}')
    v1_cli create Account/User --json "$body" > /dev/null
    echo "$lp: created ($(echo "$body" | jq -r '[.aliases[].name] | length') aliases, password $(echo "$body" | jq -r 'if .credentials["0"] then "copied" else "none" end'), TOTP $(echo "$body" | jq -r 'if .credentials["0"].otpUrl then "copied" else "none" end'))"
  done
}

cmd_export() {
  local name lp v1
  [ -s "$ACCOUNTS" ] || { echo "run archive first" >&2; exit 1; }
  v1_maintenance
  for name in $(account_names); do
    lp=$(local_part "$name")
    v1=$(v1_name "$name")
    # The recovery administrator acts as the account (user%admin).
    VANDELAY_PASSWORD=$V1_PASS vandelay --color never export -q --update-keywords \
      --url "$V1_URL" --auth-basic "$v1@$DOMAIN%admin" --account-name "$v1@$DOMAIN" "$ARCHIVE/$lp.sqlite" \
      || echo "$v1: vandelay reported objects it did not copy (above)"
    echo "$v1: exported"
  done
  cmd_check
}

cmd_check() {
  local name lp v1 acc
  v1_maintenance
  for name in $(account_names); do
    lp=$(local_part "$name")
    v1=$(v1_name "$name")
    acc=$(v1_curl "$v1@$DOMAIN%admin" -sf "$V1_URL/jmap/session" \
      | jq -r '.primaryAccounts["urn:ietf:params:jmap:mail"]')
    echo "$v1: archive $(vandelay --color never inspect "$ARCHIVE/$lp.sqlite" | grep -iE '^ *(email|mailbox)' | tr -s ' ' | tr '\n' ' ')"
    v1_curl "$v1@$DOMAIN%admin" -sf -H 'Content-Type: application/json' "$V1_URL/jmap/" \
      -d "$(jq -nc --arg a "$acc" '{using: ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"], methodCalls: [["Email/query", {accountId: $a, calculateTotal: true, limit: 1}, "q"], ["Mailbox/get", {accountId: $a, properties: ["totalEmails"]}, "m"]]}')" \
      | jq -r --arg lp "$v1" '"\($lp): 1.x emails \(.methodResponses[0][1].total), mailboxes \(.methodResponses[1][1].list | length)"'
  done
}

case "${1:-}" in
  archive) shift; cmd_archive "$@" ;;
  inspect) cmd_inspect ;;
  accounts) shift; cmd_accounts "$@" ;;
  export) cmd_export ;;
  check) cmd_check ;;
  *) sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
