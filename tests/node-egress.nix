# The egress filter of the worker nodes (nodes/_base/egress.nix).
#
#   nix build .#vmTests.node-egress -L
#
# Three VMs on one link that plays the internet, all with public-looking addresses
# from TEST-NET-2 (198.51.100.0/24), since the test network's 192.168.1.0/24 is
# itself a blocked range:
#   - `internet` (198.51.100.1): the node's gateway. It is Headscale (with DERP and
#     STUN) at headscale.test, a DNS server on 1.1.1.1 and 9.9.9.9, a web server
#     standing in for cache.nixos.org, and it also holds one address from each
#     blocked range that can be assigned (desktop-1's gateway 10.250.0.1, the home
#     LAN 192.168.150.1, WSL 172.26.208.1, CGNAT 100.127.255.1, metadata
#     169.254.169.254, 192.0.0.1, 198.18.0.1), all answering on TCP 80 and ping.
#   - `node` (198.51.100.2): hosts/common with the filter on eth1 (the uplink in
#     the test), tag:worker on the tailnet, and a Podman container on the default
#     bridge.
#   - `admin` (198.51.100.4): tag:admin, logs in to the node over the tailnet.
# Checks:
#   - the blocked destinations and ICMP are dropped and logged, for root, for an
#     unprivileged user and for a container; the same probes pass with the filter
#     taken out, so the filter is what drops them
#   - public IPv4, DNS (UDP and TCP), the Nix cache and Headscale are reachable
#   - the tailnet works: a direct WireGuard path (UDP 41641), SSH from tag:admin
#   - lo and the Podman bridge are not filtered
#   - a firewall reload or restart leaves exactly one jump and one set of rules
{ pkgs, lib, inputs, ... }:
let
  net = "198.51.100";

  tls = pkgs.runCommand "headscale-test-tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
      -out cert.pem -keyout key.pem -subj '/CN=headscale.test' \
      -addext "subjectAltName=DNS:headscale.test"
    mkdir -p $out && cp cert.pem key.pem $out
  '';

  policy = ../containers/headscale/acl.hujson;

  adminKey = pkgs.runCommand "admin-test-key" { nativeBuildInputs = [ pkgs.openssh ]; } ''
    mkdir $out
    ssh-keygen -q -t ed25519 -N "" -C admin-test -f $out/id
  '';

  # Blocked destinations the `internet` VM answers on: without the filter they are
  # reachable, with it they must not be.
  reachableBlocked = [
    "10.250.0.1"
    "192.168.150.1"
    "172.26.208.1"
    "100.127.255.1"
    "169.254.169.254"
    "192.0.0.1"
    "198.18.0.1"
  ];

  image = pkgs.dockerTools.buildImage {
    name = "localhost/egress-test";
    tag = "test";
    copyToRoot = pkgs.buildEnv {
      name = "egress-test-env";
      paths = [ pkgs.busybox ];
      pathsToLink = [ "/bin" ];
    };
    config.Cmd = [ "httpd" "-f" "-p" "8000" "-h" "/" ];
  };

  # Public, as far as the filter is concerned.
  publicAddress = host: { address = "${net}.${toString host}"; prefixLength = 24; };
  uplink = host: {
    networking = {
      enableIPv6 = false;
      # No second default route over QEMU's user network (eth0): tailscaled binds
      # its sockets to the interface of the default route.
      useDHCP = lib.mkForce false;
      interfaces.eth0.useDHCP = false;
      interfaces.eth1.ipv4.addresses = lib.mkForce [ (publicAddress host) ];
      defaultGateway = { address = "${net}.1"; interface = "eth1"; };
      nameservers = [ "1.1.1.1" "9.9.9.9" ];
    };
    security.pki.certificateFiles = [ "${tls}/cert.pem" ];
  };
in
pkgs.testers.runNixOSTest {
  name = "node-egress";

  nodes = {
    internet = { lib, ... }: {
      networking = {
        enableIPv6 = false;
        interfaces.eth1.ipv4.addresses = lib.mkForce ([ (publicAddress 1) ]
          ++ map (a: { address = a; prefixLength = 32; }) ([ "1.1.1.1" "9.9.9.9" ] ++ reachableBlocked));
        firewall.enable = false;
      };
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          listen-address = [ "1.1.1.1" "9.9.9.9" ];
          bind-interfaces = true;
          no-resolv = true;
          address = [ "/cache.nixos.org/${net}.1" "/headscale.test/${net}.1" ];
        };
      };
      services.headscale = {
        enable = true;
        port = 8080;
        settings = {
          server_url = "https://headscale.test";
          prefixes.v4 = "100.64.0.0/10";
          prefixes.allocation = "sequential";
          derp = {
            server = {
              enabled = true;
              region_id = 999;
              stun_listen_addr = "0.0.0.0:3478";
              ipv4 = "${net}.1";
            };
            urls = [ ];
          };
          dns = {
            magic_dns = false;
            override_local_dns = false;
          };
          policy.path = policy;
        };
      };
      services.nginx = {
        enable = true;
        virtualHosts."cache.nixos.org" = {
          default = true;
          locations."= /nix-cache-info".return = "200 'StoreDir: /nix/store\\n'";
          locations."/".return = "200 'open\\n'";
        };
        virtualHosts."headscale.test" = {
          onlySSL = true;
          sslCertificate = "${tls}/cert.pem";
          sslCertificateKey = "${tls}/key.pem";
          locations."/" = {
            proxyPass = "http://127.0.0.1:8080";
            proxyWebsockets = true;
          };
        };
      };
      environment.systemPackages = [ pkgs.headscale pkgs.jq ];
    };

    node = { lib, ... }: {
      imports = [
        ../hosts/common
        ../nodes/_base/egress.nix
        (uplink 2)
      ];
      virtualisation.memorySize = 1536;
      virtualisation.diskSize = 4096;
      oriom.egressFilter = { enable = true; interface = "eth1"; };
      # As nodes/_base/node.nix: SSH over the tailnet only.
      networking.firewall.interfaces.tailscale0.allowedTCPPorts = [ 22 ];
      services.openssh.openFirewall = false;
      users.users.operator = {
        isNormalUser = true;
        openssh.authorizedKeys.keyFiles = [ "${adminKey}/id.pub" ];
      };
      users.users.prober.isNormalUser = true;
      environment.systemPackages = with pkgs; [ curl dnsutils socat jq iputils ];
    };

    admin = { ... }: {
      imports = [ (uplink 4) ];
      services.tailscale.enable = true;
      environment.systemPackages = with pkgs; [ openssh jq ];
    };
  };

  testScript = ''

    blocked_reachable = ${builtins.toJSON reachableBlocked}

    def http(dst, user=None, timeout=4):
        cmd = f"curl -sf --max-time {timeout} http://{dst}/"
        if user:
            cmd = f"runuser -u {user} -- {cmd}"
        return cmd

    def drops(dest):
        """Packets the rule for `dest` (or "icmp") has dropped so far."""
        out = node.succeed("iptables -w -t mangle -L oriom-egress -n -v -x")
        for line in out.splitlines():
            f = line.split()
            if len(f) < 9 or f[2] != "oriom-egress-drop":
                continue
            if (dest == "icmp" and f[3] in ("icmp", "1")) or (dest != "icmp" and f[8] == dest):
                return int(f[0])
        raise Exception(f"no rule for {dest}:\n{out}")

    def filter_state():
        jumps = node.succeed("iptables -w -t mangle -S POSTROUTING | grep -c -- '-j oriom-egress$' || true").strip()
        rules = node.succeed("iptables -w -t mangle -S oriom-egress | grep -c '^-A' || true").strip()
        logs = node.succeed("iptables -w -t mangle -S oriom-egress-drop | grep -c '^-A' || true").strip()
        return (int(jumps), int(rules), int(logs))

    start_all()
    internet.wait_for_unit("headscale")
    internet.wait_for_unit("nginx")
    internet.wait_for_unit("dnsmasq")
    internet.wait_for_open_port(443)
    internet.wait_for_open_port(8080)
    node.wait_for_unit("firewall.service")
    node.wait_for_unit("tailscaled.service")
    admin.wait_for_unit("tailscaled.service")

    with subtest("the filter is in place on the uplink only"):
        print(node.succeed("ip -4 route; iptables -w -t mangle -S"))
        t.assertEqual(node.succeed("ip -4 route show default").strip().split()[:5], ["default", "via", "${net}.1", "dev", "eth1"])
        t.assertEqual(len(node.succeed("ip -4 route show default").strip().splitlines()), 1)
        t.assertEqual(filter_state(), (1, 12, 2))
        node.succeed("iptables -w -t mangle -S POSTROUTING | grep -q -- '-A POSTROUTING -o eth1 -j oriom-egress'")

    with subtest("public IPv4, DNS and the Nix cache are reachable"):
        for ns in ["1.1.1.1", "9.9.9.9"]:
            t.assertEqual(node.succeed(f"dig +short +time=3 +tries=1 @{ns} cache.nixos.org").strip(), "${net}.1")
            t.assertEqual(node.succeed(f"dig +short +tcp +time=3 +tries=1 @{ns} headscale.test").strip(), "${net}.1")
        node.succeed("getent hosts cache.nixos.org | grep -q ${net}.1")
        node.succeed("curl -sf --max-time 5 http://cache.nixos.org/nix-cache-info | grep -q StoreDir")
        node.succeed("runuser -u prober -- curl -sf --max-time 5 http://cache.nixos.org/nix-cache-info")
        node.wait_until_succeeds("curl -sf --max-time 5 https://headscale.test/health", timeout=120)

    with subtest("blocked destinations and ICMP are dropped and logged"):
        # The log is rate-limited (a burst of 20, then 6 a minute): the probes whose
        # log lines are checked go first.
        node.fail(http("10.250.0.1", user="prober", timeout=2))
        node.fail("ping -c 1 -W 2 ${net}.1")
        node.fail("ping -c 1 -W 2 1.1.1.1")
        node.fail(http("192.168.150.1", timeout=2))
        for dst in blocked_reachable:
            node.fail(http(dst))
        # Not assignable on the `internet` VM; the counters show they left nowhere.
        node.fail("curl -sf --max-time 3 http://240.0.0.1/")
        node.succeed("echo x | socat -u - UDP4-DATAGRAM:224.0.0.251:5353 || true")
        node.succeed("echo x | socat -u - UDP4-DATAGRAM:239.255.255.250:1900 || true")
        for dest in ["10.0.0.0/8", "192.168.0.0/16", "172.16.0.0/12", "100.64.0.0/10",
                     "169.254.0.0/16", "192.0.0.0/24", "198.18.0.0/15", "224.0.0.0/4",
                     "240.0.0.0/4", "icmp"]:
            t.assertGreater(drops(dest), 0, dest)
        klog = node.succeed("journalctl -k --no-pager --grep oriom-egress-drop")
        print(klog)
        for dst in ["10.250.0.1", "192.168.150.1", "1.1.1.1"]:
            t.assertIn(f"DST={dst}", klog)
        t.assertIn("PROTO=ICMP", klog)
        # The limit holds: far fewer lines than dropped packets.
        t.assertLessEqual(len(klog.splitlines()), 30)
        uid = node.succeed("id -u prober").strip()
        t.assertIn(f"UID={uid}", klog)

    with subtest("lo is not filtered"):
        node.succeed("systemd-run --unit=lo-probe socat TCP4-LISTEN:18080,bind=127.0.0.1,fork,reuseaddr SYSTEM:'echo open'")
        node.wait_for_open_port(18080)
        node.succeed("timeout 5 socat -u TCP4:127.0.0.1:18080 - | grep -q open")

    with subtest("a Podman container: the bridge is not filtered, its egress is"):
        node.succeed("podman load -i ${image}")
        node.succeed("podman run -d --name web localhost/egress-test:test")
        node.wait_until_succeeds("podman inspect -f '{{.State.Running}}' web | grep -q true", timeout=60)
        ctr = node.succeed("podman inspect -f '{{.NetworkSettings.IPAddress}}' web").strip()
        print(f"container at {ctr}")
        t.assertTrue(ctr.startswith("10.88."), ctr)
        node.wait_until_succeeds(f"curl -s --max-time 3 -o /dev/null -w '%{{http_code}}' http://{ctr}:8000/ | grep -qv '^000$'", timeout=60)
        before = drops("10.0.0.0/8")
        node.fail("podman exec web wget -q -T 4 -O - http://10.250.0.1/")
        t.assertGreater(drops("10.0.0.0/8"), before)
        node.fail("podman exec web wget -q -T 4 -O - http://192.168.150.1/")
        node.succeed("podman exec web wget -q -T 5 -O - http://${net}.1/ | grep -q open")

    with subtest("the tailnet: Headscale, a direct path, SSH from tag:admin"):
        def key(tag):
            return internet.succeed(f"headscale preauthkeys create --tags {tag} --expiration 30m -o json | jq -r .key").strip()
        admin.succeed(f"tailscale up --login-server=https://headscale.test --auth-key={key('tag:admin')} "
                      "--hostname=admin --accept-dns=false --timeout=60s")
        # As nodes/_base/join.nix does it.
        node.succeed(f"tailscale up --login-server=https://headscale.test --auth-key={key('tag:worker')} "
                     "--hostname=node --accept-dns=false --netfilter-mode=off --timeout=60s")
        node_ip = node.succeed("tailscale ip -4").strip()
        t.assertTrue(node_ip.startswith("100.64."), node_ip)
        admin.wait_until_succeeds(f"tailscale ping -c 1 --timeout 5s {node_ip} | grep -q 'via ${net}.2:41641'", timeout=120)
        admin.succeed("install -m 0600 ${adminKey}/id /root/id")
        out = admin.succeed(f"ssh -i /root/id -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10 "
                            f"operator@{node_ip} hostname").strip()
        t.assertEqual(out, "node")
        # Outside the tailnet, the same address range is dropped on the uplink.
        node.fail("curl -sf --max-time 3 http://100.127.255.1/")

    with subtest("without the filter the same probes pass (the filter is what drops them)"):
        node.succeed("iptables -w -t mangle -D POSTROUTING -o eth1 -j oriom-egress")
        for dst in blocked_reachable:
            node.succeed(http(dst) + " | grep -q open")
        node.succeed("ping -c 1 -W 2 ${net}.1")
        node.succeed("podman exec web wget -q -T 5 -O - http://10.250.0.1/ | grep -q open")

    with subtest("a firewall reload or restart puts back one jump and one set of rules"):
        node.succeed("systemctl reload firewall.service")
        t.assertEqual(filter_state(), (1, 12, 2))
        node.fail(http("10.250.0.1"))
        node.succeed("systemctl reload firewall.service")
        node.succeed("systemctl restart firewall.service")
        t.assertEqual(filter_state(), (1, 12, 2))
        node.fail(http("192.168.150.1"))
        node.succeed("curl -sf --max-time 5 http://cache.nixos.org/nix-cache-info")
        admin.succeed(f"tailscale ping -c 1 --timeout 5s {node_ip} | grep -q 'via ${net}.2:41641'")
        # Stopping the firewall does not open the uplink (fail closed).
        node.succeed("systemctl stop firewall.service")
        node.fail(http("10.250.0.1"))
        node.succeed("systemctl start firewall.service")
        t.assertEqual(filter_state(), (1, 12, 2))
  '';
}
