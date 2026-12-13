#!/usr/bin/env bash
# Checks bin/secret-rename.sh and lib/sops-keys.nix with a throwaway age key and
# sample secrets.yaml files in a scratch Git repository (no real secret, no host):
#
#   bash tests/secret-rename.sh
#
# Cases: a fresh run, a run after a partial one, a second run, a new key whose
# value differs (stops before removing anything), a key in neither name, and the
# key-name check on configurations that do and do not find their keys. Also
# checks that no sample value reaches the script's output. Needs Nix; sops, age
# and jq come from the repository's nixpkgs.
# shellcheck disable=SC2015 # `test && pass || bad`: pass never fails
set -euo pipefail
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=test \
  GIT_COMMITTER_EMAIL=test@example.invalid GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
if ! command -v sops >/dev/null || ! command -v age-keygen >/dev/null || ! command -v jq >/dev/null; then
  [[ -z ${SECRET_RENAME_TEST_REEXEC:-} ]] || { echo 'sops, age or jq not found' >&2; exit 1; }
  SECRET_RENAME_TEST_REEXEC=1 exec nix shell --inputs-from "$repo" nixpkgs#sops nixpkgs#age nixpkgs#jq \
    --command bash "$repo/tests/secret-rename.sh" "$@"
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
age-keygen -o "$work/age.txt" 2>/dev/null
recipient=$(age-keygen -y "$work/age.txt")
export SOPS_AGE_KEY_FILE=$work/age.txt
failed=0
pass() { echo "ok   $1"; }
bad() { echo "FAIL $1"; failed=1; }

# A sample value: random, so the output check below cannot match by accident.
sample() { printf '%s-%s' "$1" "$(head -c 12 /dev/urandom | base64 | tr -d '/+=')"; }

setup() { # a fresh scratch repository in $sb
  sb=$work/repo-$1
  mkdir -p "$sb/bin" "$sb/containers/alpha" "$sb/containers/beta" "$sb/containers/gamma" \
    "$sb/hosts/one" "$sb/nodes/two"
  cp "$repo/bin/secret-rename.sh" "$sb/bin/"
  cat > "$sb/.sops.yaml" <<EOF
creation_rules:
  - path_regex: containers/.*/secrets\.yaml\$
    key_groups:
      - age:
          - $recipient
EOF
  v_a1=$(sample a1) v_a2=$(sample a2) v_b1=$(printf -- '-----BEGIN KEY-----\n%s\n%s\n-----END KEY-----\n' "$(sample b)" "$(sample b)")
  v_keep=$(sample keep) v_drop=$(sample drop) v_g=$(sample g)
  jq -n --arg a1 "$v_a1" --arg a2 "$v_a2" --arg keep "$v_keep" --arg drop "$v_drop" \
    '{"alpha_one": $a1, "alpha-two-old": $a2, "keep-me": $keep, "drop-me": $drop}' > "$sb/containers/alpha/secrets.yaml"
  jq -n --arg b1 "$v_b1" '{"beta_pem": $b1}' > "$sb/containers/beta/secrets.yaml"
  jq -n --arg g "$v_g" '{"gamma_only": $g}' > "$sb/containers/gamma/secrets.yaml"
  for s in alpha beta gamma; do
    (cd "$sb" && sops encrypt --input-type json --output-type yaml -i "containers/$s/secrets.yaml")
  done
  # The two shapes of map in the repository: a function of lib, and a plain set.
  cat > "$sb/hosts/one/secret-renames.nix" <<'EOF'
# Temporary map.
{ lib, ... }:
{
  sops.secrets = lib.mapAttrs (_: key: { inherit key; }) {
    "alpha/one" = "alpha_one";
    "alpha/two" = "alpha-two-old";
    "beta/pem" = "beta_pem";
  };
}
EOF
  cat > "$sb/nodes/two/secret-renames.nix" <<'EOF'
{
  sops.secrets."gamma/only".key = "gamma_only";
}
EOF
  cat > "$sb/hosts/one/default.nix" <<'EOF'
{
  imports = [
    ./hardware.nix
    ./secret-renames.nix
    ../../nodes/two/secret-renames.nix
  ];
}
EOF
  (cd "$sb" && git init -q -b main && git add -A && git commit -q -m init)
}

run() { # ARGS...: run the script in $sb, output to $out, status to $rc
  out=$work/out-$RANDOM
  set +e
  (cd "$sb" && bin/secret-rename.sh --no-check "$@") > "$out" 2>&1
  rc=$?
  set -e
}
value() { (cd "$sb" && sops decrypt --extract "[\"$2\"]" "containers/$1/secrets.yaml"); }
keys() { grep -oE '^[A-Za-z0-9_.-]+:' "$sb/containers/$1/secrets.yaml" | tr -d : | grep -vx sops | sort | tr '\n' ' '; }
leaks() { # the output must hold none of the sample values
  local v
  for v in "$v_a1" "$v_a2" "$v_b1" "$v_keep" "$v_drop" "$v_g"; do
    grep -qF -- "${v%%$'\n'*}" "$out" && return 0
    grep -qF -- "$(sed -n 2p <<<"$v")" "$out" 2>/dev/null && [[ -n $(sed -n 2p <<<"$v") ]] && return 0
  done
  return 1
}
expect_done() { # NAME: the end state of a successful run
  local name=$1
  [[ $rc -eq 0 ]] || { bad "$name: exit $rc"; sed 's/^/     /' "$out"; return; }
  [[ $(keys alpha) == "keep-me one two " ]] || bad "$name: alpha keys are '$(keys alpha)'"
  [[ $(keys beta) == "pem " ]] || bad "$name: beta keys are '$(keys beta)'"
  [[ $(keys gamma) == "only " ]] || bad "$name: gamma keys are '$(keys gamma)'"
  [[ $(value alpha one) == "$v_a1" && $(value alpha two) == "$v_a2" && $(value alpha keep-me) == "$v_keep" ]] ||
    bad "$name: an alpha value changed"
  [[ $(value beta pem) == "$v_b1" ]] || bad "$name: the multi-line value changed"
  [[ $(value gamma only) == "$v_g" ]] || bad "$name: the gamma value changed"
  [[ ! -e $sb/hosts/one/secret-renames.nix && ! -e $sb/nodes/two/secret-renames.nix ]] || bad "$name: a map is left"
  grep -q 'secret-renames' "$sb/hosts/one/default.nix" && bad "$name: an import is left"
  grep -q './hardware.nix' "$sb/hosts/one/default.nix" || bad "$name: removed another import"
  leaks && bad "$name: a value reached the output"
  pass "$name"
}

# 1. Fresh run, one commit.
setup fresh
run --drop alpha/drop-me --commit
expect_done 'fresh run with --drop and --commit'
[[ $(cd "$sb" && git status --porcelain) == "" && $(cd "$sb" && git rev-list --count HEAD) == 2 ]] ||
  bad 'fresh run: not exactly one clean commit'

# 2. Second run on the result: nothing left to do, the maps are gone.
run --drop alpha/drop-me
[[ $rc -eq 0 ]] && pass 'second run is a no-op' || { bad "second run: exit $rc"; cat "$out"; }

# 3. After a partial run: one new key copied (both present), one old key already gone.
setup partial
(cd "$sb" && value alpha alpha_one | jq -Rs . | sops set --value-stdin containers/alpha/secrets.yaml '["one"]')
(cd "$sb" && value gamma gamma_only | jq -Rs . | sops set --value-stdin containers/gamma/secrets.yaml '["only"]' &&
  sops unset containers/gamma/secrets.yaml '["gamma_only"]')
run --drop alpha/drop-me
expect_done 'run after a partial one'

# 4. A new key with another value: stop, remove nothing.
setup differ
(cd "$sb" && printf '"%s"' "$(sample other)" | sops set --value-stdin containers/alpha/secrets.yaml '["two"]')
before=$(sha256sum "$sb"/containers/*/secrets.yaml)
run --drop alpha/drop-me
if [[ $rc -ne 0 ]] && grep -q 'differ' "$out" && [[ $(sha256sum "$sb"/containers/*/secrets.yaml) == "$before" ]] &&
   [[ -e $sb/hosts/one/secret-renames.nix ]]; then
  pass 'different values stop before any removal'
else
  bad "different values: exit $rc, files or maps changed"; cat "$out"
fi

# 5. A key under neither name.
setup neither
(cd "$sb" && sops unset containers/beta/secrets.yaml '["beta_pem"]')
run
[[ $rc -ne 0 ]] && grep -q 'neither' "$out" && pass 'missing key stops' || { bad "missing key: exit $rc"; cat "$out"; }

# 6. Without SOPS_AGE_KEY_FILE.
setup nokey
out=$work/out-nokey
(cd "$sb" && env -u SOPS_AGE_KEY_FILE bin/secret-rename.sh --no-check) > "$out" 2>&1 && bad 'runs without a key' ||
  pass 'refuses to run without SOPS_AGE_KEY_FILE'

# 7. lib/sops-keys.nix: finds the keys after the rename, names the missing ones.
setup check
run --drop alpha/drop-me
check() { # KEY: missing messages for a host reading alpha/<KEY>
  nix eval --json --impure --expr "
    let lib = (builtins.getFlake \"path:$repo\").inputs.nixpkgs.lib;
        cfg = s: { config.sops.secrets = s; };
    in import $repo/lib/sops-keys.nix { inherit lib; } {
      h = cfg { \"alpha/x\" = { key = \"$1\"; format = \"yaml\"; sopsFile = $sb/containers/alpha/secrets.yaml; };
                \"whole\" = { key = \"\"; format = \"binary\"; sopsFile = $sb/containers/beta/secrets.yaml; }; };
      nosops = { config = { }; };
    }"
}
[[ $(check one) == '[]' ]] && pass 'sops-keys: present key' || bad "sops-keys: present key gave $(check one)"
[[ $(check alpha_one) == *'reads key alpha_one'* ]] && pass 'sops-keys: missing key named' ||
  bad "sops-keys: missing key gave $(check alpha_one)"

exit "$failed"
