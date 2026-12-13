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
      url = "git+ssh://git@gitlab.com/oriom/timep?rev=8827413a606b6e2e06a93fb3dfdb76b4eac54978";
      flake = false;
    };

    # The webmail (static site) served at https://mail.oriom.dev/ (containers/mail).
    # Pinned like timep: move the rev only after a review. Private, fetched over SSH.
    webmail = {
      url = "git+ssh://git@gitlab.com/oriom/webmail?rev=20a56a3e4de0d8e3991138b97a5e3f1097c2e65b";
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
        # The old home-desktop VM (Hyper-V VM `home-desktop` on desktop-1, stopped
        # since the cut-over; tailnet name home-desktop-old). Kept for a rollback
        # until that VM is removed; first install from `.#home-desktop-old-image`.
        home-desktop-old = mkHost [
          sops-nix.nixosModules.sops
          ./hosts/home_desktop
        ];
        # The generic node (nodes/_base): what `.#node-image-hyperv` boots before
        # a node is registered. Nothing node-specific; name and address from KVP.
        node-base = mkHost [
          ./nodes/_base
        ];
        # home-desktop (nodes/README.md; VM kytos-home-desktop), deployed over the
        # tailnet with bin/node-deploy.sh.
        home-desktop = mkHost [
          sops-nix.nixosModules.sops
          ./nodes/home-desktop
        ];
      };

      nodeBundles = import ./lib/node-bundle.nix { inherit (nixpkgs) lib; };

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
              socat # bin/win-agent-bridge.sh
              sops
              tailscale # bin/admin-tailnet.sh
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
        ${hostSystem} = {
          home-desktop-old-image =
            nixosConfigurations.home-desktop-old.config.system.build.hypervImage;
          # Generic node image for desktop-1 (nodes/hyperv/provision.ps1).
          node-image-hyperv =
            nixosConfigurations.node-base.config.system.build.hypervImage;
        };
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
        # The k3s migration's checks before production (plan §6) on the production
        # Headscale policy: the k3s ACL rules, wireguard-native, IPv6, CoreDNS
        # forward, host Caddy to Pods, node authorization, the egress filter,
        # server memory (3 QEMU VMs, about 4.5 GB of RAM; needs KVM).
        k3s-stage0 = import ./tests/k3s-stage0.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
        };
        # The next stage on modules/k3s-node.nix: tag:orchestrator, a dual-stack
        # cluster with home-desktop's uplink kept free of IPv6 (4 QEMU VMs, about
        # 5 GB of RAM; needs KVM; about 16 minutes).
        k3s-stage1-dualstack = import ./tests/k3s-stage1-dualstack.nix {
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
        # The generic node: first-boot keys and bundle, KVP parameters, joining the
        # tailnet as tag:pending, tag:admin SSH with a post-quantum key, the btrfs
        # data disk with snapshots, sops-nix with the node's PQ age key (3 QEMU VMs;
        # needs KVM; about 10 minutes).
        node-identity = import ./tests/node-identity.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        # The worker nodes' egress filter (nodes/_base/egress.nix): blocked ranges
        # and ICMP dropped and logged, public IPv4, DNS, the tailnet, lo and the
        # Podman bridge not (3 QEMU VMs; needs KVM).
        node-egress = import ./tests/node-egress.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        mail = import ./tests/mail.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        # containers/happyview/jetstream-watchdog.nix against a stand-in HappyView and
        # its cursor row in SQLite (1 QEMU VM; needs KVM; about 5 minutes).
        happyview-watchdog = import ./tests/happyview-watchdog.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
        };
        # containers/mail with Stalwart 1.x (version = "1"): first start, the plan,
        # Sieve, SMTP, IMAP, certificate renewal, export (1 QEMU VM; needs KVM).
        mail1 = import ./tests/mail1.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        # Stages 5 and 6: the webmail's sign-in with Kanidm through the gateway at
        # /session/*, Stalwart switched to Kanidm as its directory (1 QEMU VM; needs KVM).
        mail-session = import ./tests/mail-session.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        # Stalwart 1.x with Kanidm as its directory: bearer tokens, app passwords,
        # the recovery administrator (1 QEMU VM; needs KVM).
        mail-oidc = import ./tests/mail-oidc.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        # 0.15 -> 1.x with vandelay, a catch-up copy, and 1.x -> 0.15 (2 QEMU VMs;
        # needs KVM).
        mail-migrate = import ./tests/mail-migrate.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
          inherit inputs;
        };
        # modules/ssh.nix: post-quantum key exchanges only on sshd and the ssh client,
        # the ML-DSA-44 + Ed25519 host key (2 QEMU VMs; needs KVM; a few minutes).
        ssh = import ./tests/ssh.nix {
          pkgs = nixpkgs.legacyPackages.${hostSystem};
          inherit (nixpkgs) lib;
        };
        # containers/kanidm behind Caddy: OIDC discovery, authorization code with
        # PKCE, service-account API tokens, online backup (1 QEMU VM; needs KVM).
        kanidm = import ./tests/kanidm.nix {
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
            # nodes/<name>/bundle.json: fingerprints match the committed keys.
            node-bundles = nixpkgs.legacyPackages.${hostSystem}.writeText "node-bundles"
              (builtins.toJSON (nixpkgs.lib.mapAttrs (_: b: b.fingerprint)
                (nodeBundles.load ./nodes)));
            # oriom.node.tags: every declared tag is owned in the Headscale policy.
            node-tags =
              let
                acl = builtins.readFile ./containers/headscale/acl.hujson;
                nodes = nixpkgs.lib.filterAttrs (_: h: h.config ? oriom.node.tags) nixosConfigurations;
                tags = nixpkgs.lib.mapAttrs (n: h: map
                  (tag: if nixpkgs.lib.hasInfix "\"${tag}\": [" acl then tag
                    else throw "${n}: ${tag} is not in containers/headscale/acl.hujson's tagOwners")
                  h.config.oriom.node.tags) nodes;
              in
              nixpkgs.legacyPackages.${hostSystem}.writeText "node-tags" (builtins.toJSON tags);
            # Every key a host reads from a secrets.yaml is in that file (names only;
            # lib/sops-keys.nix). Fails at evaluation, so every deploy checks it.
            sops-keys =
              let missing = import ./lib/sops-keys.nix { inherit (nixpkgs) lib; } nixosConfigurations;
              in
              if missing == [ ] then nixpkgs.legacyPackages.${hostSystem}.writeText "sops-keys" "ok"
              else throw ("missing sops keys:\n" + nixpkgs.lib.concatStringsSep "\n" missing);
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
