{ system }:
let
  # Node.js 24 from the same nixos-unstable revision as flake.lock's nixpkgs
  # (f13cc22, checked 2026-12-10), which ships 24.22.3 and so fixes
  # CVE-2026-111497 (fixed in 24.22.1). Keep `rev` at a cached revision.
  requiredVersion = "24.22.1";
  fixedVersion = "24.22.1";
  nixpkgsSource = builtins.fetchTree {
    type = "github";
    owner = "NixOS";
    repo = "nixpkgs";
    rev = "f13cc2263db2091fb4650f8029eb334455cbde33";
    narHash = "sha256-MUOpxIfAgUwK21CCfOOVW5fUuVQZp0NF0aIqd5iCPYA=";
  };
  overridePkgs = import nixpkgsSource.outPath { inherit system; };
in
{
  inherit requiredVersion fixedVersion;
  package = overridePkgs.nodejs_24;
}
