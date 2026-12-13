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
# A second VM checks the firewall from outside, each time against a control that
# is reachable, so a broken test network cannot pass for a closed port:
#   - a host listener on an open port is reachable, one on a closed port is not;
#   - a loopback-published container port is not reachable;
#   - a port published on all addresses by a container in `publicPortContainers`
#     is reachable: Podman DNATs it in PREROUTING, so it never meets the host's
#     INPUT filter, and the published-port filter (modules/container-policy.nix)
#     lets it through as declared;
#   - a port Podman publishes on all addresses without that declaration (a
#     hand-run `podman run -p`) is dropped by the published-port filter and
#     logged, while the host itself still reaches it and a loopback-published
#     port keeps working (Caddy's way in);
#   - a container still reaches another machine (egress is not DNATed);
#   - all of it again after Podman rewrote its rules, the firewall restarted and
#     the undeclared container restarted; the filter stays when the firewall
#     stops (fail closed).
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

  # Host listeners on every address: one on a port the firewall opens, one on a
  # port it does not. They differ only in the port.
  openPort = 18091;
  closedPort = 18092;
  # A container published on every address, like oriom-dev's Gopher port.
  publicPort = 18093;
  # The same container's UDP port (oriom-dev's CoAP): only its rule is checked.
  publicUdpPort = 18095;
  # Published on every address by hand, without a declaration: one container on
  # the default network (bridge podman0), one on testnet (podman1).
  strayPort = 18094;
  strayNetPort = 18097;
  # A listener on the client for container egress.
  clientPort = 18096;
  probeRoot = pkgs.runCommand "podman-runtime-probe" { } ''
    mkdir -p $out && echo host-listener > $out/probe
  '';
  hostListener = port: {
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.python3}/bin/python3 -m http.server ${toString port} --bind 0.0.0.0 --directory ${probeRoot}";
      DynamicUser = true;
    };
  };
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
      # Published on every address with no firewall rule for it.
      public = {
        image = img;
        imageFile = image;
        ports = [ "${toString publicPort}:8000" "${toString publicUdpPort}:8000/udp" ];
        cmd = [ "sh" "-c" "mkdir -p /tmp/www && echo public-ok > /tmp/www/probe && cd /tmp/www && exec python3 -m http.server 8000" ];
        extraOptions = common ++ [ "--read-only" "--tmpfs=/tmp:size=16m" ];
      };
      # No network at all.
      isolated = {
        image = img;
        imageFile = image;
        cmd = [ "sleep" "infinity" ];
        extraOptions = common ++ [ "--network=none" "--read-only" ];
      };
    };
    oriom.containerPolicy.publicPortContainers = [ "public" ];
    # 18080 is opened only to show that the loopback binding alone keeps it private.
    networking.firewall.allowedTCPPorts = [ openPort 18080 ];
    systemd.services.host-open = hostListener openPort;
    systemd.services.host-closed = hostListener closedPort;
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
    networking.firewall.allowedTCPPorts = [ clientPort ];
    systemd.services.client-listener = hostListener clientPort;
  };

  testScript = ''
    start_all()
    for unit in ["podman-web", "podman-sidecar", "podman-db", "podman-app", "podman-isolated", "podman-public"]:
        server.wait_for_unit(f"{unit}.service")

    with subtest("versions"):
        print(server.succeed("podman version --format '{{.Client.Version}}'"))
        print(server.succeed("podman info --format '{{.Host.DatabaseBackend}} {{.Host.NetworkBackend}} {{.Host.CgroupsVersion}}'"))
        print(server.succeed("cat /etc/containers/containers.conf || true"))

    with subtest("loopback-published port works on the host"):
        server.wait_until_succeeds("curl -sf http://127.0.0.1:18080/probe | grep -F volume-ok", timeout=120)

    # curl exits 28 on a timeout (the firewall dropped the SYN) and 7 when the
    # connection is refused (nothing listens on that address).
    def from_client(port):
        return f"rc=0; curl -s --max-time 5 -o /dev/null http://server:{port}/probe || rc=$?; echo $rc"

    def check_reachability():
        # Control first: the client reaches the server through an open port.
        client.wait_until_succeeds("curl -sf --max-time 5 http://server:${toString openPort}/probe | grep -F host-listener", timeout=60)
        # Same listener on a closed port: up on the host, dropped from outside.
        server.succeed("curl -sf http://127.0.0.1:${toString closedPort}/probe | grep -F host-listener")
        t.assertEqual(client.succeed(from_client(${toString closedPort})).strip(), "28", "closed port was not dropped")
        # The loopback-published port: its host port is open in the firewall here,
        # so only the loopback binding keeps it away.
        t.assertEqual(client.succeed(from_client(18080)).strip(), "7", "loopback-published port answered from outside")
        # Declared in publicPortContainers (no firewall rule): reachable.
        client.succeed("curl -sf --max-time 5 http://server:${toString publicPort}/probe | grep -F public-ok")
        # Published on every address without a declaration: up on the host,
        # dropped from outside.
        for port in [${toString strayPort}, ${toString strayNetPort}]:
            server.succeed(f"curl -sf --max-time 5 http://127.0.0.1:{port}/probe | grep -F stray-ok")
            t.assertEqual(client.succeed(from_client(port)).strip(), "28", f"undeclared published port {port} was not dropped")
        # A container reaches another machine.
        server.succeed(f"podman exec app wget -q -T 5 -O - http://{client_ip}:${toString clientPort}/probe | grep -F host-listener")

    def filter_first():
        # The jump (into Podman bridges only) is the first rule of mangle FORWARD
        # in both families.
        for cmd in ["iptables", "ip6tables"]:
            first = server.succeed(f"{cmd} -t mangle -S FORWARD | sed -n 2p").strip()
            t.assertIn("-o podman+", first, f"{cmd} mangle FORWARD does not start with the filter")
            t.assertIn("-j oriom-dnat", first, f"{cmd} mangle FORWARD does not start with the filter")

    def start_stray():
        for name, port, net in [("stray", ${toString strayPort}, "podman"), ("stray-net", ${toString strayNetPort}, "testnet")]:
            server.succeed(
                f"podman run -d --replace --name {name} --network={net} -p {port}:8000 ${img} "
                + "sh -c 'mkdir -p /tmp/www && echo stray-ok > /tmp/www/probe && cd /tmp/www && exec python3 -m http.server 8000'")
            server.wait_until_succeeds(f"curl -sf --max-time 5 http://127.0.0.1:{port}/probe | grep -F stray-ok", timeout=60)

    client.wait_for_unit("client-listener.service")
    client_ip = client.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1").strip()

    with subtest("firewall and port bindings, seen from another machine"):
        server.wait_for_unit("host-open.service")
        server.wait_for_unit("host-closed.service")
        server.wait_for_unit("podman-public.service")
        server.wait_for_unit("podman-testnet.service")
        start_stray()
        check_reachability()
        filter_first()
        print(server.succeed("iptables -t mangle -S; ip6tables -t mangle -S oriom-dnat"))
        server.succeed("iptables -t mangle -S oriom-dnat | grep -F -- '--ctproto 17 --ctorigdstport ${toString publicUdpPort}'")
        server.succeed("iptables -t mangle -S oriom-dnat | grep -F -- '--ctproto 6 --ctorigdstport ${toString publicPort}'")
        t.assertEqual(server.succeed("iptables -t mangle -S oriom-dnat | grep -c -- '-j RETURN'").strip(), "2")
        server.wait_until_succeeds("journalctl -k --grep oriom-dnat-drop | grep -F 'OUT=podman0' | grep -F 'DPT=8000'", timeout=30)
        server.wait_until_succeeds("journalctl -k --grep oriom-dnat-drop | grep -F \"OUT=$(podman network inspect testnet --format '{{.NetworkInterface}}')\"", timeout=30)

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

    with subtest("the same after Podman rewrote its rules and the firewall reloaded"):
        check_reachability()
        server.succeed("systemctl restart firewall.service")
        check_reachability()
        filter_first()
        start_stray()
        check_reachability()
        filter_first()

    with subtest("the filter stays when the firewall stops"):
        server.succeed("systemctl stop firewall.service")
        server.succeed("iptables -t mangle -S FORWARD | grep -F -- '-j oriom-dnat'")
        t.assertEqual(client.succeed(from_client(${toString strayPort})).strip(), "28", "undeclared port reachable with the firewall stopped")
        client.succeed("curl -sf --max-time 5 http://server:${toString publicPort}/probe | grep -F public-ok")
        server.succeed("systemctl start firewall.service")
        check_reachability()
        print(server.succeed("nft list tables || true"))
        print(server.succeed("iptables -S | head -40 || true"))
  '';
}
