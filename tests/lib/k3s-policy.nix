# The Headscale policy the k3s tests run on: containers/headscale/acl.hujson,
# which holds the k3s rules (tag:orchestrator).
{ lib, ... }:
let
  aclFile = ../../containers/headscale/acl.hujson;
in
assert lib.hasInfix "tag:orchestrator:6443" (builtins.readFile aclFile);
aclFile
