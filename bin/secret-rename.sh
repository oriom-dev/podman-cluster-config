#!/usr/bin/env bash
# Renames keys in containers/<service>/secrets.yaml as the temporary maps
# (*/secret-renames.nix: "<service>/<new key>" = "<old key>") say, removes the old
# keys and the keys given with --drop, then deletes the maps and their imports:
#
#   SOPS_AGE_KEY_FILE=<operator age key> bin/secret-rename.sh [--drop SERVICE/KEY]... [--commit] [--no-check]
#
# For each map entry:
#   only the old key       copy its value to the new key, then compare the two
#   both keys              they must hold the same value, else stop
#   only the new key       already done
#   neither                stop
# Old keys are removed only after every entry has passed. Then the key names the
# hosts read are checked (flake check sops-keys, names only) and, with --commit,
# everything is committed as one change. Values pass through pipes only: never to
# the terminal, a file or a command line. Running it again after a partial run
# picks up where it stopped. Undo before --commit: git checkout -- containers
# hosts nodes; after: git revert.
#
# Needs sops, jq and nix; outside the devShell it re-runs itself under `nix shell`.
set -euo pipefail

repo=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
if ! command -v sops >/dev/null || ! command -v jq >/dev/null; then
  [[ -z ${SECRET_RENAME_REEXEC:-} ]] || { echo 'sops or jq not found' >&2; exit 1; }
  SECRET_RENAME_REEXEC=1 exec nix shell --inputs-from "$repo" nixpkgs#sops nixpkgs#jq \
    --command "$repo/bin/secret-rename.sh" "$@"
fi

fail() { printf 'secret-rename: %s\n' "$*" >&2; exit 1; }
note() { printf '==> %s\n' "$*" >&2; }

drops=() commit=0 check=1
while [[ $# -gt 0 ]]; do
  case $1 in
    --drop) [[ ${2:-} =~ ^[a-z0-9-]+/[A-Za-z0-9_.-]+$ ]] || fail "--drop needs SERVICE/KEY"; drops+=("$2"); shift 2 ;;
    --commit) commit=1; shift ;;
    --no-check) check=0; shift ;;
    *) fail "usage: secret-rename.sh [--drop SERVICE/KEY]... [--commit] [--no-check]" ;;
  esac
done
[[ -n ${SOPS_AGE_KEY_FILE:-} && -r $SOPS_AGE_KEY_FILE ]] ||
  fail 'set SOPS_AGE_KEY_FILE to the operator age key'
cd "$repo"
if ((commit)) && [[ -n $(git status --porcelain -- containers hosts nodes) ]]; then
  fail 'containers/, hosts/ or nodes/ has uncommitted changes; --commit wants a clean start'
fi

file_of() { # SERVICE
  [[ $1 =~ ^[a-z0-9-]+$ && -f containers/$1/secrets.yaml ]] || fail "no containers/$1/secrets.yaml"
  printf 'containers/%s/secrets.yaml' "$1"
}
has_key() { # FILE KEY: top-level key names are plain text in a sops file
  awk -F: -v k="$2" '$1 == k { found = 1 } END { exit !found }' "$1"
}
digest() { # FILE KEY: a hash of the value, kept in memory only
  sops decrypt --extract "[\"$2\"]" "$1" | sha256sum | cut -d' ' -f1
}
same() { # FILE KEY1 KEY2: a failed decryption stops the script, never compares equal
  local a b
  a=$(digest "$1" "$2") || exit 1
  b=$(digest "$1" "$3") || exit 1
  [[ -n $a && $a == "$b" ]]
}
sops_edit() { sops --config "$repo/.sops.yaml" "$@" >/dev/null; }

# --- the maps --------------------------------------------------------------
mapfile -t maps < <(git ls-files -- '*secret-renames.nix')
entries=()
for m in "${maps[@]}"; do
  [[ $m =~ ^[A-Za-z0-9/._-]+$ ]] || fail "unexpected path: $m"
  # Modules that only build sops.secrets; lib.mapAttrs is all they use.
  json=$(nix eval --json --impure --expr "
    let f = import $repo/$m;
        v = if builtins.isFunction f then f { lib = { inherit (builtins) mapAttrs; }; } else f;
    in builtins.mapAttrs (_: s: s.key) v.sops.secrets")
  while IFS=$'\t' read -r name old; do
    [[ $name =~ ^[a-z0-9-]+/[A-Za-z0-9_.-]+$ && $old =~ ^[A-Za-z0-9_.-]+$ ]] ||
      fail "$m: unexpected entry $name = $old"
    entries+=("${name%%/*} $old ${name#*/}")
  done < <(jq -r 'to_entries[] | "\(.key)\t\(.value)"' <<<"$json")
done
note "${#entries[@]} renames from ${#maps[@]} map(s), ${#drops[@]} key(s) to drop"

# --- 1. look before changing anything ---------------------------------------
for e in "${entries[@]}"; do
  read -r svc old new <<<"$e"
  f=$(file_of "$svc")
  if has_key "$f" "$new" && has_key "$f" "$old"; then
    same "$f" "$old" "$new" ||
      fail "$f: $new and $old differ; nothing changed. Fix by hand (sops), then run again"
    note "$svc: $new already there, same value"
  elif has_key "$f" "$new"; then
    note "$svc: $new already there, $old gone"
  elif ! has_key "$f" "$old"; then
    fail "$f has neither $old nor $new; nothing changed"
  fi
done
for d in "${drops[@]}"; do file_of "${d%%/*}" >/dev/null; done

# --- 2. copy the values that are not under their new key yet ----------------
for e in "${entries[@]}"; do
  read -r svc old new <<<"$e"
  f=$(file_of "$svc")
  has_key "$f" "$new" && continue
  sops decrypt --extract "[\"$old\"]" "$f" | jq -Rs . | sops_edit set --value-stdin "$f" "[\"$new\"]"
  same "$f" "$old" "$new" || fail "$f: the copy to $new differs from $old"
  note "$svc: $old -> $new copied, same value"
done

# --- 3. remove the old keys and the dropped ones ---------------------------
for e in "${entries[@]}"; do
  read -r svc old new <<<"$e"
  f=$(file_of "$svc")
  if has_key "$f" "$old"; then sops_edit unset "$f" "[\"$old\"]"; note "$svc: $old removed"; fi
done
for d in "${drops[@]}"; do
  f=$(file_of "${d%%/*}")
  if has_key "$f" "${d#*/}"; then sops_edit unset "$f" "[\"${d#*/}\"]"; note "${d%%/*}: ${d#*/} removed"; fi
done

# --- 4. delete the maps and the lines that import them ----------------------
for m in "${maps[@]}"; do
  git rm -q -- "$m"
  base=${m##*/}
  while IFS= read -r importer; do
    sed -i "\#^[[:space:]]*[./A-Za-z0-9_-]*/${base//./\\.}[[:space:]]*\$#d" "$importer"
  done < <(git grep -l -F "$base" -- '*.nix' || true)
done
if left=$(git grep -n -F 'secret-renames.nix' -- '*.nix'); then
  fail "still referenced after removing the imports:"$'\n'"$left"
fi
note "maps and their imports removed"
tracked=()
for p in containers hosts nodes; do [[ -e $p ]] && tracked+=("$p"); done

# --- 5. key names the hosts read --------------------------------------------
if ((check)); then
  note 'checking that every host finds its keys (flake check sops-keys)'
  git add -A -- "${tracked[@]}" # the flake sees tracked files only
  nix eval --raw ".#checks.x86_64-linux.sops-keys.drvPath" >/dev/null ||
    fail 'a host reads a key its secrets.yaml does not have (see above)'
fi

if ((commit)); then
  git add -A -- "${tracked[@]}"
  git commit -q -m "chore(secrets): rename sops keys and drop the rename maps" \
    -m "$(printf '%s\n' "${entries[@]/#/rename }" "${drops[@]/#/drop }")"
  note "committed $(git rev-parse --short HEAD)"
fi
note 'done'
