{
  description = "NixOS configuration for the Oriom multi-region Podman cluster";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    flake-utils.url = "github:numtide/flake-utils";

    nixvim.url = "github:nix-community/nixvim";

    disko.url = "github:nix-community/disko";
    disko.inputs.nixpkgs.follows = "nixpkgs";

    sops-nix.url = "github:Mic92/sops-nix";
    sops-nix.inputs.nixpkgs.follows = "nixpkgs";

    mosimo = {
      url = "github:jphacks/sd_2607/main";
      flake = false;
    };

    # timep-collector (containers/timep-ingest) and timep-app (containers/timep-app).
    # Pinned to a reviewed commit in the URL, not only in flake.lock, so
    # `nix flake update` never pulls unreviewed code; move it only after a review.
    # The repository is private since 2026-12-10, so it is fetched over SSH with the
    # operator's key (the system is built on the operator workstation).
    timep = {
      url = "git+ssh://git@gitlab.com/oriom/timep?rev=fe692058b3179cc7b1db18485f15a2f28bb06225";
      flake = false;
    };

    # The webmail (static site) served at https://mail.oriom.dev/ (containers/mail).
    # Pinned like timep: move the rev only after a review. Private, fetched over SSH.
    webmail = {
      url = "git+ssh://git@gitlab.com/oriom/webmail?rev=f7d7e0bfe978f74356f95528601fd70a4b927245";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    oriom-dev.url = "github:oriom-dev/oriom-dev";
    oriom-dev.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = inputs@{ self, nixpkgs, flake-utils, disko, sops-nix, ... }:
    let
      # All cluster nodes run x86_64-linux. Host outputs stay system-independent
      # (`.#nixosConfigurations.<host>`) because bin/vps-* and nixos-rebuild use that path.
      hostSystem = "x86_64-linux";

      mkHost = modules: nixpkgs.lib.nixosSystem {
        system = hostSystem;
        specialArgs = {
          inherit inputs;
        };
        modules = modules ++ [{
          system.configurationRevision = self.rev or self.dirtyRev or null;
        }];
      };

      nixosConfigurations = {
        kagoya-vps = mkHost [
          disko.nixosModules.disko
          sops-nix.nixosModules.sops
          ./hosts/kagoya_vps
        ];
        # Hyper-V VM on desktop-1; first install from `.#home-desktop-image`.
        home-desktop = mkHost [
          sops-nix.nixosModules.sops
          ./hosts/home_desktop
        ];
      };

      perSystem = flake-utils.lib.eachDefaultSystem (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in {
          packages.vps = pkgs.buildEnv {
            name = "oriom-vps-cli";
            paths = with pkgs; [
              age
              bash
              coreutils
              curl
              git
              gnugrep
              nix
              openssh
              python3 # bin/mail-setup.sh
              sops
              util-linux
            ];
          };

          devShells.default = pkgs.mkShell {
            packages = with pkgs; [
              age
              curl
              git
              nil
              nixos-rebuild
              openssh
              podman
              python3
              sops
            ];

            shellHook = ''
              export SOPS_AGE_KEY_FILE="$(pwd)/.config/age.txt"
            '';
          };
        });
    in
    perSystem // {
      inherit nixosConfigurations;

      packages = nixpkgs.lib.recursiveUpdate perSystem.packages {
        ${hostSystem}.home-desktop-image =
          nixosConfigurations.home-desktop.config.system.build.hypervImage;
      };

      # VM tests run by hand only. `nix flake check` does not evaluate
      # legacyPackages, so these stay out of the check that every deploy runs
      # (lib/vps/client.sh) and out of a plain `nix flake check`, which would
      # otherwise boot them. See tests/net-isolation.md.
      #   nix build .#vmTests.net-isolation -L
      legacyPackages.${hostSystem}.vmTests = {
        # Network isolation on k3s over the tailnet (3 QEMU VMs, about 4.5 GB of
        # RAM; needs KVM; 15 minutes or more).
        net-isolation = import ./tests/net-isolation.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
        };
        # The production container patterns (ports, networks, volumes,
        # healthchecks) on the pinned Podman, behind the real host firewall
        # (2 QEMU VMs; needs KVM; a few minutes).
        podman-runtime = import ./tests/podman-runtime.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
        };
        # containers/mc-whitelist-auth and its PostgreSQL behind Caddy, with the real
        # tenant registry (1 QEMU VM; needs KVM; a few minutes).
        mc-whitelist-auth = import ./tests/mc-whitelist-auth.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        # Velocity with the gate plugin, the sign-in service and one Paper server
        # (containers/mc-velocity, containers/mc-paper; 3 QEMU VMs, about 4.5 GB of
        # RAM; needs KVM).
        mc-proxy = import ./tests/mc-proxy.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        # containers/timep-ingest with and without its secrets (2 QEMU VMs; needs
        # KVM; about 5 minutes after the collector is built).
        timep-ingest = import ./tests/timep-ingest.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        # containers/timep-app with the collector, without and with the internal key,
        # behind Caddy (2 QEMU VMs; needs KVM).
        timep-app = import ./tests/timep-app.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        # containers/mail (Stalwart) at stage 1.5 behind Caddy: SMTP acceptance,
        # the category Sieve scripts, submission, export (1 QEMU VM; needs KVM;
        # a few minutes).
        mail = import ./tests/mail.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
      };

      # `nix flake check` evaluates and builds every host system closure.
      checks = nixpkgs.lib.recursiveUpdate perSystem.checks or { } {
        ${hostSystem} = nixpkgs.lib.mapAttrs
          (_: host: host.config.system.build.toplevel)
          nixosConfigurations // {
            # Roadmap M3 PoC in disposable QEMU VMs (needs KVM; several minutes).
            m3-k3s-poc = import ./tests/m3-k3s-poc.nix {
              pkgs = nixpkgs.legacyPackages.${hostSystem};
              inherit (nixpkgs) lib;
            };
            m3-k3s-tailnet = import ./tests/m3-k3s-tailnet.nix {
              pkgs = nixpkgs.legacyPackages.${hostSystem};
              inherit (nixpkgs) lib;
            };
            m3-oci-parity = import ./tests/m3-oci-parity.nix {
              pkgs = nixpkgs.legacyPackages.${hostSystem};
              inherit (nixpkgs) lib;
            };
            # IPv4 and IPv6 clients reach the Omni probe (QEMU VMs; needs KVM).
            omni-tcp-probe = import ./tests/omni-tcp-probe.nix {
              pkgs = nixpkgs.legacyPackages.${hostSystem};
              inherit (nixpkgs) lib;
            };
          };
      };
    };
}
