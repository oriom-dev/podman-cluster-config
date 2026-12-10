# Node.js 24 used by the Mosimo services (mosimo-pds, the BSAF sidecar of
# happyview). Imported by each of those modules; the module system deduplicates it.
# nodejs_24 comes from flake.lock's nixpkgs; this only guards the version floor.
{ lib, pkgs, ... }:
{
  assertions = [{
    assertion = lib.versionAtLeast pkgs.nodejs_24.version "24.22.1";
    message = "Mosimo services require Node.js >= 24.22.1 (CVE-2026-111497)";
  }];
}
