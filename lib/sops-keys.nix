# The sops.secrets of each host whose key is not in its secrets file, as a list
# of messages (empty when every key is there). Reads only the key names: sops
# leaves them in plain text and encrypts the values, so no key is needed and no
# value is seen. Used by the `sops-keys` flake check and bin/secret-rename.sh.
{ lib }:
nixosConfigurations:
let
  # Top-level keys of a sops YAML file ("name: ENC[...]" at column 0).
  topKeys = file: lib.concatMap
    (line: let m = builtins.match "([A-Za-z0-9_.-]+):.*" line; in if m == null then [ ] else m)
    (lib.splitString "\n" (builtins.readFile file));
  shortPath = file:
    let m = builtins.match ".*-source/(.*)" (toString file); in if m == null then toString file else builtins.head m;
  missing = host: cfg: lib.concatLists (lib.mapAttrsToList
    (name: s:
      let key = builtins.head (lib.splitString "/" s.key); in
      lib.optional (s.format == "yaml" && s.key != "" && !(builtins.elem key (topKeys s.sopsFile)))
        "${host}: sops.secrets.\"${name}\" reads key ${s.key}, which ${shortPath s.sopsFile} does not have")
    (cfg.config.sops.secrets or { }));
in
lib.concatLists (lib.mapAttrsToList missing nixosConfigurations)
