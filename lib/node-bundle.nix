# Registration bundles (nodes/<name>/bundle.json, made on the node by
# nodes/_base/identity.nix). The fingerprint is recomputed here from the public
# values, so a bundle edited after the owner compared it with the console fails
# `nix flake check`.
{ lib }:
rec {
  canonical = b: ''
    oriom-node-bundle-v1
    name=${b.name}
    ssh=${b.ssh_host_key}
    age=${b.age_recipient}
  '';

  fingerprint = b:
    let h = builtins.substring 0 24 (builtins.hashString "sha256" (canonical b));
    in lib.concatMapStringsSep "-" (i: builtins.substring (i * 4) 4 h) (lib.range 0 5);

  # Every nodes/<name>/bundle.json, checked: { <name> = bundle; }.
  load = nodesDir:
    let
      names = lib.attrNames (lib.filterAttrs
        (n: t: t == "directory" && builtins.pathExists (nodesDir + "/${n}/bundle.json"))
        (builtins.readDir nodesDir));
      one = n:
        let b = lib.importJSON (nodesDir + "/${n}/bundle.json");
        in
        if b.name != n then throw "nodes/${n}/bundle.json: name ${b.name} does not match the directory"
        else if fingerprint b != b.fingerprint then
          throw "nodes/${n}/bundle.json: fingerprint ${b.fingerprint} does not match its keys (${fingerprint b})"
        else b;
    in
    lib.genAttrs names one;
}
