# The Headscale policy the k3s tests run on: containers/headscale/acl.hujson, and
# while the k3s rules are not in it, the proposal tests/lib/k3s-acl-rules.hujson
# appended to its rules and tag:orchestrator added to its tag owners.
{ pkgs, lib }:
let
  aclFile = ../../containers/headscale/acl.hujson;
  aclText = builtins.readFile aclFile;
  aclEnd = "}\n  ]\n}\n";
  owner = ''"tag:admin": []'';
in
if lib.hasInfix "tag:orchestrator:6443" aclText then aclFile
else
  assert lib.hasSuffix aclEnd aclText;
  assert lib.hasInfix owner aclText;
  assert !(lib.hasInfix "tag:orchestrator" aclText);
  pkgs.writeText "acl.hujson" (
    lib.replaceStrings [ owner ] [ ''${owner},
    "tag:orchestrator": []'' ] (lib.removeSuffix aclEnd aclText)
    + "},\n" + builtins.readFile ./k3s-acl-rules.hujson + "  ]\n}\n")
