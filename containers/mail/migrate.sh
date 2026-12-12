# oriom-mail-migrate: copy the accounts of Stalwart 0.15 into 1.x with vandelay
# (README, "Stalwart 1.x"). Run as root.
#
#   oriom-mail-migrate archive [DUMP]   0.15 -> archives (stage 3, and again at the switch)
#   oriom-mail-migrate inspect          what the archives hold (counts)
#   oriom-mail-migrate accounts [DUMP]  create the 1.x accounts (1.x running; at the switch)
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
# keep working; nobody sees them. Addresses of the account and of its sending
# identities become aliases (0.15's catch-all covered them; 1.x refuses an identity
# whose address is not the account's).
set -euo pipefail
umask 077

WORK=@WORK@
DUMP_DEFAULT=@DUMP@
PORT=@SCRATCH_PORT@
V1_URL=http://127.0.0.1:@HTTP_PORT@
DOMAIN=@DOMAIN@
RECOVERY_SECRET=@RECOVERY_SECRET@

SCRATCH=$WORK/scratch
ARCHIVE=$WORK/archive
ACCOUNTS=$WORK/accounts.json
PID=""
LPASS=""

[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
mkdir -p "$WORK" "$ARCHIVE"
chmod 0700 "$WORK"

cleanup() {
  if [ -n "$PID" ]; then
    kill -INT "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
  fi
  rm -rf "$SCRATCH"
}

# Load DUMP into a throwaway 0.15 on 127.0.0.1:$PORT and start it.
start_scratch() {
  local dump=$1
  [ -d "$dump" ] && [ -n "$(ls -A "$dump")" ] || { echo "no dump in $dump" >&2; exit 1; }
  trap cleanup EXIT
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
    || { echo "import failed (log: $SCRATCH/import.log, kept until the next run)" >&2; trap - EXIT; exit 1; }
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
  STALWART_URL=$V1_URL STALWART_USER=admin STALWART_PASSWORD=$(tr -d '\r\n' < "$RECOVERY_SECRET") \
    HOME=$WORK XDG_CACHE_HOME=$WORK/.cache stalwart-cli --no-color "$@"
}

cmd_accounts() {
  local dump=${1:-$DUMP_DEFAULT} dom name lp secrets body
  curl -sf -m 5 -o /dev/null "$V1_URL/healthz/live" || { echo "1.x is not running on $V1_URL" >&2; exit 1; }
  start_scratch "$dump"
  list_accounts
  dom=$(v1_cli query Domain --json | jq -r --arg d "$DOMAIN" 'select(.name == $d) | .id' | head -1)
  [ -n "$dom" ] || { echo "no domain $DOMAIN in 1.x" >&2; exit 1; }
  for name in $(account_names); do
    lp=$(local_part "$name")
    # The account exists when the recovery administrator can open its JMAP session.
    if curl -sf -o /dev/null -u "$lp@$DOMAIN%admin:$(tr -d '\r\n' < "$RECOVERY_SECRET")" "$V1_URL/jmap/session"; then
      echo "$lp: already in 1.x"
      continue
    fi
    # Password hash and TOTP URL straight from the dump into the request body; not
    # printed, not written to a file.
    secrets=$(scratch_get "/api/principal/$name" | jq -c '[.data.secrets // [] | flatten[]]')
    body=$(jq -nc --arg n "$lp" --arg d "$dom" --arg dn "$DOMAIN" --argjson s "$secrets" \
      --argjson a "$(jq -c --arg n "$name" '.[] | select(.name == $n)' "$ACCOUNTS")" '
      ([$a.emails[], $a.identities[]] | map(select(endswith("@" + $dn) and (startswith("@") | not)))
        | map(split("@")[0]) | unique | map(select(. != $n))) as $aliases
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
  local name lp
  [ -s "$ACCOUNTS" ] || { echo "run archive first" >&2; exit 1; }
  for name in $(account_names); do
    lp=$(local_part "$name")
    # The recovery administrator acts as the account (user%admin).
    VANDELAY_PASSWORD=$(tr -d '\r\n' < "$RECOVERY_SECRET") vandelay --color never export -q --update-keywords \
      --url "$V1_URL" --auth-basic "$lp@$DOMAIN%admin" --account-name "$lp@$DOMAIN" "$ARCHIVE/$lp.sqlite" \
      || echo "$lp: vandelay reported objects it did not copy (above)"
    echo "$lp: exported"
  done
  cmd_check
}

cmd_check() {
  local name lp acc
  for name in $(account_names); do
    lp=$(local_part "$name")
    acc=$(curl -sf -u "$lp@$DOMAIN%admin:$(tr -d '\r\n' < "$RECOVERY_SECRET")" "$V1_URL/jmap/session" \
      | jq -r '.primaryAccounts["urn:ietf:params:jmap:mail"]')
    echo "$lp: archive $(vandelay --color never inspect "$ARCHIVE/$lp.sqlite" | grep -iE '^ *(email|mailbox)' | tr -s ' ' | tr '\n' ' ')"
    curl -sf -u "$lp@$DOMAIN%admin:$(tr -d '\r\n' < "$RECOVERY_SECRET")" -H 'Content-Type: application/json' "$V1_URL/jmap/" \
      -d "$(jq -nc --arg a "$acc" '{using: ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"], methodCalls: [["Email/query", {accountId: $a, calculateTotal: true, limit: 1}, "q"], ["Mailbox/get", {accountId: $a, properties: ["totalEmails"]}, "m"]]}')" \
      | jq -r --arg lp "$lp" '"\($lp): 1.x emails \(.methodResponses[0][1].total), mailboxes \(.methodResponses[1][1].list | length)"'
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
