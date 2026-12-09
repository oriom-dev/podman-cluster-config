# podman-runtime: the container patterns kagoya-vps uses, on the pinned Podman.
#
#   nix build .#vmTests.podman-runtime -L
#
# Written for the Podman 5 -> 6 update (nixpkgs 27.05). One VM imports the real
# hosts/common (iptables firewall on, nftables off, Podman settings) and runs
# offline images with the options the production containers use:
#   - a host port published on loopback only (Caddy's way in);
#   - a user-defined bridge network created by a oneshot unit, reached by
#     --network-alias across containers (mc-whitelist);
#   - --network=container: sharing (cluster-dashboard);
#   - --network=none (omni-tcp-probe);
#   - a named volume with :U and --user, --read-only, --tmpfs, --cap-drop=ALL,
#     no-new-privileges, pids/memory/cpu limits, journald logs, --init;
#   - a --health-cmd healthcheck.
# It also checks that a published port is not reachable from another machine.
{ pkgs, lib, ... }:
let
  image = pkgs.dockerTools.buildImage {
    name = "localhost/podman-runtime-test";
    tag = "test";
    copyToRoot = pkgs.buildEnv {
      name = "podman-runtime-test-env";
      paths = [ pkgs.python3 pkgs.busybox ];
      pathsToLink = [ "/bin" ];
    };
    config.Cmd = [ "python3" "-m" "http.server" "8000" ];
  };
  img = "localhost/podman-runtime-test:test";
  common = [
    "--cap-drop=ALL"
    "--security-opt=no-new-privileges"
    "--pids-limit=64"
    "--memory=128m"
    "--cpus=0.25"
    "--log-driver=journald"
  ];
  podman = "${pkgs.podman}/bin/podman";
in
pkgs.testers.runNixOSTest {
  name = "podman-runtime";

  nodes.server = { config, ... }: {
    imports = [ ../hosts/common ];
    virtualisation.memorySize = 2048;
    # Five containers load the image at boot; the default 1 GiB disk runs out.
    virtualisation.diskSize = 6144;
    virtualisation.oci-containers.containers = {
      # Loopback-published web server with a healthcheck and a named volume.
      web = {
        image = img;
        imageFile = image;
        ports = [ "127.0.0.1:18080:8000" ];
        volumes = [ "web-data:/data:U" ];
        cmd = [ "sh" "-c" "echo volume-ok > /data/probe && cd /data && exec python3 -m http.server 8000" ];
        extraOptions = common ++ [
          "--user=70:70"
          "--read-only"
          "--tmpfs=/tmp:rw,mode=1777"
          "--init"
          "--health-cmd=python3 -c 'import urllib.request; urllib.request.urlopen(\"http://127.0.0.1:8000/probe\")'"
          "--health-interval=5s"
        ];
      };
      # Shares web's network namespace.
      sidecar = {
        image = img;
        imageFile = image;
        dependsOn = [ "web" ];
        cmd = [ "sh" "-c" "while true; do wget -q -O /tmp/out http://127.0.0.1:8000/probe && cp /tmp/out /tmp/seen; sleep 2; done" ];
        extraOptions = common ++ [ "--network=container:web" "--read-only" "--tmpfs=/tmp:size=16m" ];
      };
      # Two containers on a user-defined network, by alias.
      db = {
        image = img;
        imageFile = image;
        extraOptions = common ++ [ "--network=testnet" "--network-alias=db.ts.home.arpa" ];
      };
      app = {
        image = img;
        imageFile = image;
        dependsOn = [ "db" ];
        cmd = [ "sh" "-c" "while true; do wget -q -O /dev/null http://db.ts.home.arpa:8000/ && touch /tmp/db-ok; sleep 2; done" ];
        extraOptions = common ++ [ "--network=testnet" "--network-alias=app.ts.home.arpa" "--tmpfs=/tmp:size=16m" ];
      };
      # No network at all.
      isolated = {
        image = img;
        imageFile = image;
        cmd = [ "sleep" "infinity" ];
        extraOptions = common ++ [ "--network=none" "--read-only" ];
      };
    };
    systemd.services.podman-testnet = {
      before = [ "podman-db.service" "podman-app.service" ];
      requiredBy = [ "podman-db.service" "podman-app.service" ];
      serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
      script = ''
        ${config.virtualisation.podman.package}/bin/podman network exists testnet ||
          ${config.virtualisation.podman.package}/bin/podman network create testnet
      '';
    };
  };

  nodes.client = { pkgs, ... }: {
    environment.systemPackages = [ pkgs.curl ];
  };

  testScript = ''
    start_all()
    for unit in ["podman-web", "podman-sidecar", "podman-db", "podman-app", "podman-isolated"]:
        server.wait_for_unit(f"{unit}.service")

    with subtest("versions"):
        print(server.succeed("podman version --format '{{.Client.Version}}'"))
        print(server.succeed("podman info --format '{{.Host.DatabaseBackend}} {{.Host.NetworkBackend}} {{.Host.CgroupsVersion}}'"))
        print(server.succeed("cat /etc/containers/containers.conf || true"))

    with subtest("loopback-published port works on the host"):
        server.wait_until_succeeds("curl -sf http://127.0.0.1:18080/probe | grep -F volume-ok", timeout=120)

    with subtest("published loopback port is not reachable from another machine"):
        client.fail("curl -sf --max-time 5 http://server:18080/probe")

    with subtest("healthcheck reports healthy"):
        server.wait_until_succeeds(
            "test \"$(podman inspect web --format '{{.State.Health.Status}}')\" = healthy", timeout=120)

    with subtest("named volume with :U is owned by the container user"):
        server.succeed("test \"$(podman volume inspect web-data --format '{{.Mountpoint}}' | xargs stat -c %u)\" = 70")

    with subtest("--network=container: shares the namespace"):
        server.wait_until_succeeds("podman exec sidecar cat /tmp/seen | grep -F volume-ok", timeout=60)

    with subtest("user-defined network resolves aliases"):
        server.wait_until_succeeds("podman exec app test -f /tmp/db-ok", timeout=90)
        server.succeed("podman network inspect testnet --format '{{.Driver}}' | grep -F bridge")

    with subtest("--network=none has no network"):
        server.succeed("test \"$(podman inspect isolated --format '{{.HostConfig.NetworkMode}}')\" = none")
        server.fail("podman exec isolated wget -q -T 3 -O /dev/null http://10.88.0.1/")

    with subtest("a restart of a container keeps its port and volume"):
        server.succeed("systemctl restart podman-web.service")
        server.wait_until_succeeds("curl -sf http://127.0.0.1:18080/probe | grep -F volume-ok", timeout=120)

    with subtest("firewall still applies after Podman wrote its rules"):
        client.fail("curl -sf --max-time 5 http://server:18080/probe")
        print(server.succeed("nft list tables || true"))
        print(server.succeed("iptables -S | head -40 || true"))
  '';
}
