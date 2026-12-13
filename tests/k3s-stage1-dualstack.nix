# The k3s cluster dual-stack, with its own tag for the server (owner's decisions
# of 2026-12-13, tests/k3s-stage1-dualstack.md), on modules/k3s-node.nix and the
# production Headscale policy with the k3s rules (QEMU VMs; needs KVM).
#
#   nix build .#vmTests.k3s-stage1-dualstack -L
#
# Not a flake check (tests/net-isolation.md). All keys and tokens are made up for
# the test. Four VMs on one link that plays the internet (TEST-NET-2 and
# 2001:db8:1::/64):
#   - `internet` (198.51.100.1, 2001:db8:1::1): Headscale (tailnet IPv4 and IPv6
#     as in production), DNS on 1.1.1.1 and 9.9.9.9 with A and AAAA, a server
#     that tells who it sees (:7000) on 198.51.100.1 and 2001:db8:ffff::1 (an
#     IPv6 server off the link); it also holds 10.250.0.1, a blocked range for
#     the worker.
#   - `worker` (198.51.100.3, home-desktop): hosts/common, the egress filter of
#     nodes/_base, tag:worker and tag:orchestrator, the k3s server with
#     `uplink = "eth1"`: no IPv6 on the uplink, IPv6 on tailscale0 and the Pods.
#   - `ingress` (198.51.100.2, 2001:db8:1::2, kagoya-vps): hosts/common with
#     IPv6 and a default IPv6 route, tag:ingress, a k3s agent, Caddy on the host.
#   - `worker2` (198.51.100.4): another tag:worker node without tag:orchestrator.
# Checks, in order:
#  1. the ACL: k3s's ports reach the orchestrator only, not another tag:worker
#  2. the cluster forms dual-stack over the tailnet: node IPs, Pod ranges, one
#     flannel-wg between the tailnet IPv4 addresses carrying both families, MTU
#  3. Pods and Services with IPv4 and IPv6; Pod to Pod and Pod to Service over
#     IPv6 across the nodes, both ways, 2 MB (fragmented over tailscale0)
#  4. CoreDNS: AAAA for Services and, through forward, for outside names
#  5. IPv6 out of a Pod on ingress (masqueraded to ingress's address)
#  6. home-desktop: no IPv6 on the uplink, none out of its Pods or host, not even
#     through the tunnel with root on the worker; not one IPv6 frame on the wire
#  7. Caddy on the host to Pods over IPv6, under default-deny NetworkPolicies
#  8. the worker's egress filter still holds for IPv4
# Lines starting with K3S1- are the measurements for the report.
{ pkgs, lib, ... }:
let
  net = "198.51.100";
  internetIP = "${net}.1";
  ingressPublic = "${net}.2";
  internetIP6 = "2001:db8:1::1";
  ingressIP6 = "2001:db8:1::2";
  outsideIP6 = "2001:db8:ffff::1"; # an IPv6 server beyond the router
  # Sequential allocation, in enrollment order (ingress first, as kagoya-vps).
  ingressIP = "100.64.0.1";
  workerIP = "100.64.0.2";
  worker2IP = "100.64.0.3";
  ingressTS6 = "fd7a:115c:a1e0::1";
  workerTS6 = "fd7a:115c:a1e0::2";
  blockedAddr = "10.250.0.1"; # desktop-1's gateway on the node switch

  w = import ./lib/net-k3s-workload.nix {
    inherit pkgs lib;
    dnsForward = [ "1.1.1.1" "9.9.9.9" ]; # as the nodes' resolv.conf
  };
  tokenFile = pkgs.writeText "k3s-token" "k3s-stage1-token";
  policy = import ./lib/k3s-policy.nix { inherit pkgs lib; };

  tls = pkgs.runCommand "headscale-test-tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
      -out cert.pem -keyout key.pem -subj '/CN=headscale.test' \
      -addext "subjectAltName=DNS:headscale.test"
    mkdir -p $out && cp cert.pem key.pem $out
  '';

  whoami = pkgs.writeShellScript "whoami" ''echo "seen $SOCAT_PEERADDR"'';

  egressModule = ../nodes/_base/egress.nix;

  uplink = host: { lib, ... }: {
    networking = {
      # No DHCP default route on eth0 (the test driver's QEMU user network).
      useDHCP = lib.mkForce false;
      interfaces.eth1.ipv4.addresses = lib.mkForce [{ address = "${net}.${toString host}"; prefixLength = 24; }];
      defaultGateway = { address = internetIP; interface = "eth1"; };
      nameservers = [ "1.1.1.1" "9.9.9.9" ];
    };
    security.pki.certificateFiles = [ "${tls}/cert.pem" ];
  };

  # Opened on tailscale0 in the test only, so that the ACL is what decides.
  probeTCP = [ 6443 8000 9999 ];
  probeUDP = [ 51820 ];

  k3sNode = role: { lib, ... }: {
    imports = [ ../modules/k3s-node.nix ];
    virtualisation = {
      memorySize = if role == "server" then 2048 else 1536;
      diskSize = 4096;
    };
    environment.systemPackages = with pkgs; [ kubectl jq socat procps wireguard-tools curl tcpdump ];
    environment.sessionVariables.KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";
    oriom.k3s = { enable = true; inherit role tokenFile; };
    services.k3s = {
      images = [ w.image w.corednsImage ];
      extraFlags = [ "--pause-image ${w.imageRef}" ] ++ lib.optionals (role == "server") [
        "--write-kubeconfig-mode 0600"
        "--tls-san ${workerIP}"
      ];
    } // lib.optionalAttrs (role == "server") {
      # Not "coredns": k3s deletes the manifest of that name when it is disabled.
      manifests.test-coredns.content = w.coredns;
    };
    # Started by the test once the node is on the tailnet.
    systemd.services.k3s.wantedBy = lib.mkForce [ ];
    networking.firewall.interfaces.tailscale0 = {
      allowedTCPPorts = probeTCP;
      allowedUDPPorts = probeUDP;
    };
  };

  # Fixed ClusterIPs, IPv4 and IPv6, so the host Caddy needs no cluster DNS.
  svcIPs = {
    web-a = { v4 = "10.43.100.10"; v6 = "fd8a:3c5e:9b10:4300::100a"; node = "ingress"; };
    api-b = { v4 = "10.43.100.11"; v6 = "fd8a:3c5e:9b10:4300::100b"; node = "worker"; };
    db-c = { v4 = "10.43.100.12"; v6 = "fd8a:3c5e:9b10:4300::100c"; node = "ingress"; };
    other-d = { v4 = "10.43.100.13"; v6 = "fd8a:3c5e:9b10:4300::100d"; node = "worker"; };
  };
  dualService = name: s: {
    apiVersion = "v1";
    kind = "Service";
    metadata = { inherit name; namespace = "apps"; };
    spec = {
      selector.app = name;
      ipFamilyPolicy = "RequireDualStack";
      ipFamilies = [ "IPv4" "IPv6" ];
      clusterIP = s.v4; # the API wants both fields, the first family first
      clusterIPs = [ s.v4 s.v6 ];
      ports = [ { name = "http"; port = 8000; } { name = "bulk"; port = 8001; } ];
    };
  };
  probes = {
    probe-w = { node = "worker"; namespace = "probe"; };
    probe-i = { node = "ingress"; namespace = "probe"; };
  };
  workloads = pkgs.writeText "workloads.yaml" (w.toYAML (
    [{ apiVersion = "v1"; kind = "Namespace"; metadata.name = "apps"; }]
    ++ lib.mapAttrsToList (n: s: w.deployment n { inherit (s) node; }) svcIPs
    ++ lib.mapAttrsToList dualService svcIPs
    ++ [{ apiVersion = "v1"; kind = "Namespace"; metadata.name = "probe"; }]
    ++ lib.mapAttrsToList w.deployment probes
  ));
  policies = pkgs.writeText "policies.yaml" (w.toYAML w.basePolicies);

  caddyHosts = {
    "a.test" = "${svcIPs.web-a.v4}:8000";
    "b.test" = "${svcIPs.api-b.v4}:8000";
    "a6.test" = "[${svcIPs.web-a.v6}]:8000";
    "b6.test" = "[${svcIPs.api-b.v6}]:8000";
    "c6.test" = "[${svcIPs.db-c.v6}]:8000";
    "d6.test" = "[${svcIPs.other-d.v6}]:8000";
  };
in
pkgs.testers.runNixOSTest {
  name = "k3s-stage1-dualstack";

  nodes = {
    internet = { lib, ... }: {
      virtualisation.memorySize = 768;
      networking = {
        interfaces.eth1.ipv4.addresses = lib.mkForce ([{ address = internetIP; prefixLength = 24; }]
          ++ map (a: { address = a; prefixLength = 32; }) [ "1.1.1.1" "9.9.9.9" blockedAddr ]);
        interfaces.eth1.ipv6.addresses = lib.mkForce [
          { address = internetIP6; prefixLength = 64; }
          { address = outsideIP6; prefixLength = 128; }
        ];
        firewall.enable = false;
      };
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          listen-address = [ "1.1.1.1" "9.9.9.9" ];
          bind-interfaces = true;
          no-resolv = true;
          address = [
            "/headscale.test/${internetIP}"
            "/upstream.test/${internetIP}"
            "/upstream.test/${outsideIP6}"
          ];
        };
      };
      systemd.services.whoami = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.socat}/bin/socat TCP6-LISTEN:7000,fork,reuseaddr,ipv6only=0 EXEC:${whoami}";
      };
      services.headscale = {
        enable = true;
        port = 8080;
        settings = {
          server_url = "https://headscale.test";
          # As containers/headscale/default.nix.
          prefixes.v4 = "100.64.0.0/10";
          prefixes.v6 = "fd7a:115c:a1e0::/48";
          prefixes.allocation = "sequential";
          derp = {
            server = {
              enabled = true;
              region_id = 999;
              stun_listen_addr = "0.0.0.0:3478";
              ipv4 = internetIP;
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
      environment.systemPackages = [ pkgs.headscale pkgs.jq pkgs.curl pkgs.tcpdump ];
    };

    ingress = { lib, ... }: {
      imports = [ ../hosts/common (uplink 2) (k3sNode "agent") ];
      # As kagoya-vps: a global IPv6 address and a default route.
      networking = {
        enableIPv6 = true;
        interfaces.eth1.ipv6.addresses = lib.mkForce [{ address = ingressIP6; prefixLength = 64; }];
        defaultGateway6 = { address = internetIP6; interface = "eth1"; };
      };
      oriom.k3s = {
        nodeIP = { v4 = ingressIP; v6 = ingressTS6; };
        serverAddr = "https://${workerIP}:6443";
      };
      services.caddy = {
        enable = true;
        globalConfig = "auto_https off";
        virtualHosts = lib.mapAttrs' (host: up: lib.nameValuePair "http://${host}" {
          extraConfig = "reverse_proxy ${up}";
        }) caddyHosts;
      };
      networking.firewall.interfaces.eth1.allowedTCPPorts = [ 80 ];
    };

    worker = { lib, ... }: {
      imports = [ ../hosts/common (uplink 3) (k3sNode "server") egressModule ];
      oriom.egressFilter = { enable = true; interface = "eth1"; };
      # As nodes/_base/node.nix; modules/k3s-node.nix turns it on for the
      # interfaces made after boot and keeps it off on the uplink.
      networking.enableIPv6 = false;
      oriom.k3s = {
        nodeIP = { v4 = workerIP; v6 = workerTS6; };
        uplink = "eth1";
      };
    };

    worker2 = { lib, ... }: {
      imports = [ (uplink 4) ];
      virtualisation.memorySize = 512;
      services.tailscale = { enable = true; openFirewall = true; };
      environment.systemPackages = [ pkgs.socat ];
      networking.firewall.interfaces.tailscale0 = {
        allowedTCPPorts = probeTCP;
        allowedUDPPorts = probeUDP;
      };
    };
  };

  testScript = ''
    import ipaddress
    import json
    import time

    def kubectl(cmd):
        return worker.succeed(f"kubectl {cmd}")

    def pod(app, ns="apps"):
        return kubectl(f"-n {ns} get po -l app={app} -o jsonpath='{{.items[0].metadata.name}}'").strip()

    def pod_ips(app, ns="apps"):
        return kubectl(f"-n {ns} get po -l app={app} -o jsonpath='{{.items[0].status.podIPs[*].ip}}'").split()

    def v6_of(ips):
        return [a for a in ips if ":" in a][0]

    def in_pod(app, cmd, ns="apps"):
        return worker.execute(f"kubectl -n {ns} exec {pod(app, ns)} -- {cmd} 2>&1")

    def sock(addr, port):
        return f"'TCP6:[{addr}]:{port},connect-timeout=3'" if ":" in addr else f"TCP4:{addr}:{port},connect-timeout=3"

    def tcp_open(m, addr, port):
        return m.execute(f"socat -T3 {sock(addr, port)} - </dev/null 2>&1")

    def dropped(status, out, what):
        # No answer at all (an ACL or firewall drop), not a closed port.
        t.assertNotEqual(status, 0, f"{what} should be blocked: {out}")
        t.assertRegex(out, "timed out|Operation now in progress", f"{what} must be dropped: {out}")
        t.assertNotIn("Connection refused", out)

    def peer_addr(out, word):
        # socat shows an IPv6 peer as [fd8a:0000:...]: the address after `word`, compressed.
        tok = out.split(word)[-1].split()[0].strip("[]")
        a = ipaddress.ip_address(tok)
        if a.version == 6 and a.ipv4_mapped:
            a = a.ipv4_mapped
        return str(a)

    def frag_creates(m):
        head, vals = [l.split() for l in m.succeed("grep '^Ip:' /proc/net/snmp").splitlines()]
        return int(dict(zip(head[1:], vals[1:]))["FragCreates"])

    def v6_addrs(m, iface, run=None):
        run = run or m.execute
        return [l.split()[0] for l in run("cat /proc/net/if_inet6")[1].splitlines() if l.split()[-1:] == [iface]]

    # The internet first, so the capture sees the worker's uplink from its boot.
    internet.start()
    internet.wait_for_unit("multi-user.target")
    internet.succeed("systemd-run --unit=cap6 tcpdump -i eth1 -n -e -U -w /tmp/v6.pcap ip6")
    internet.wait_until_succeeds("test -s /tmp/v6.pcap")
    start_all()
    internet.wait_for_unit("headscale")
    internet.wait_for_unit("nginx")
    internet.wait_for_unit("dnsmasq")
    internet.wait_for_unit("whoami")
    internet.wait_for_open_port(443)
    worker_mac = worker.succeed("cat /sys/class/net/eth1/address").strip()

    def enroll(m, ip, ip6, tags):
        key = internet.wait_until_succeeds(
            f"headscale preauthkeys create --reusable --tags {tags} --expiration 10m -o json | jq -er .key", timeout=300).strip()
        m.wait_for_unit("tailscaled")
        m.wait_until_succeeds("getent hosts headscale.test", timeout=300)
        m.succeed(f"tailscale up --login-server=https://headscale.test --auth-key={key} "
                  f"--hostname={m.name} --accept-dns=false --netfilter-mode=off --timeout=60s")
        t.assertEqual(m.succeed("tailscale ip -4").strip(), ip)
        if ip6:
            t.assertEqual(m.succeed("tailscale ip -6").strip(), ip6)

    with subtest("versions"):
        print("K3S1-VERSION " + worker.succeed("k3s --version | sed -n 1p").strip()
              + " | headscale " + internet.succeed("headscale version 2>&1 | sed -n 1p").strip()
              + " | tailscale " + worker.succeed("tailscale version | sed -n 1p").strip()
              + " | kernel " + worker.succeed("uname -r").strip())

    with subtest("(1) the ACL: k3s reaches tag:orchestrator, not another tag:worker"):
        enroll(ingress, "${ingressIP}", "${ingressTS6}", "tag:ingress")
        enroll(worker, "${workerIP}", "${workerTS6}", "tag:worker,tag:orchestrator")
        enroll(worker2, "${worker2IP}", None, "tag:worker")
        for ip in ["${workerIP}", "${worker2IP}"]:
            ingress.wait_until_succeeds(f"tailscale ping -c 1 {ip}", timeout=60)
        print("K3S1-TAILNET worker tailscale0 IPv6: " + " ".join(v6_addrs(worker, "tailscale0")))
        t.assertIn("${workerTS6}", worker.succeed("ip -6 -o addr show dev tailscale0"))
        for m in [worker, worker2, ingress]:
            for port in ${builtins.toJSON probeTCP}:
                m.succeed(f"systemd-run --unit=tcp{port} socat TCP6-LISTEN:{port},fork,reuseaddr,ipv6only=0 SYSTEM:'echo open'")
            for port in ${builtins.toJSON probeUDP}:
                m.succeed(f"systemd-run --unit=udp{port} socat -u UDP4-RECVFROM:{port},fork OPEN:/tmp/udp{port},creat,append")
        expect = [
            # (src, dst, dst address, proto, port, passes)
            (ingress, worker, "${workerIP}", "tcp", 6443, True),
            (ingress, worker, "${workerIP}", "udp", 51820, True),
            (ingress, worker, "${workerIP}", "tcp", 8000, True),     # restic, already
            (ingress, worker, "${workerIP}", "tcp", 9999, False),
            (ingress, worker, "${workerTS6}", "tcp", 6443, True),    # tailnet IPv6, same rules
            (ingress, worker, "${workerTS6}", "tcp", 9999, False),
            (ingress, worker2, "${worker2IP}", "tcp", 6443, False),  # a tag:worker only
            (ingress, worker2, "${worker2IP}", "udp", 51820, False),
            (ingress, worker2, "${worker2IP}", "tcp", 8000, True),   # control: it is a tag:worker
            (worker, ingress, "${ingressIP}", "udp", 51820, True),
            (worker, ingress, "${ingressIP}", "tcp", 6443, False),
            (worker2, ingress, "${ingressIP}", "udp", 51820, False),
        ]
        for src, dst, ip, proto, port, passes in expect:
            what = f"{src.name} -> {dst.name} {ip} {proto}/{port}"
            if proto == "tcp":
                dst.succeed(f"socat -T3 {sock(ip, port)} - </dev/null")  # control from the node itself
                status, out = tcp_open(src, ip, port)
                print(f"K3S1-ACL {what}: {'pass' if status == 0 else 'blocked'}")
                if passes:
                    t.assertEqual(status, 0, f"{what} should pass: {out}")
                else:
                    dropped(status, out, what)
            else:
                marker = f"from-{src.name}-{port}"
                dst.succeed(f"echo self-{port} | socat -u - UDP4-SENDTO:{ip}:{port}")
                dst.wait_until_succeeds(f"grep -q self-{port} /tmp/udp{port}", timeout=10)
                for _ in range(3):
                    src.succeed(f"echo {marker} | socat -u - UDP4-SENDTO:{ip}:{port}")
                time.sleep(3)
                got = dst.execute(f"grep -q {marker} /tmp/udp{port}")[0] == 0
                print(f"K3S1-ACL {what}: {'pass' if got else 'blocked'}")
                t.assertEqual(got, passes, what)
        for m in [worker, worker2, ingress]:
            m.succeed("systemctl stop " + " ".join([f"tcp{p}" for p in ${builtins.toJSON probeTCP}]
                                                    + [f"udp{p}" for p in ${builtins.toJSON probeUDP}]))
        worker2.shutdown()

    with subtest("(2) the cluster forms dual-stack over the tailnet"):
        worker.succeed("systemctl start k3s")
        worker.wait_until_succeeds("kubectl get node worker", timeout=900)
        ingress.succeed("systemctl start k3s")
        worker.wait_until_succeeds(
            "[ $(kubectl get nodes -o json | jq '[.items[] | select(.status.conditions[] | select(.type==\"Ready\" and .status==\"True\"))] | length') -eq 2 ]",
            timeout=900)
        print("K3S1-NODES " + kubectl("get nodes -o wide").strip().replace("\n", " | "))
        cidrs = {}
        for n, ips in [("worker", ["${workerIP}", "${workerTS6}"]), ("ingress", ["${ingressIP}", "${ingressTS6}"])]:
            addrs = kubectl(f"get node {n} -o jsonpath='{{.status.addresses[?(@.type==\"InternalIP\")].address}}'").split()
            t.assertEqual(sorted(addrs), sorted(ips), n)
            cidrs[n] = kubectl(f"get node {n} -o jsonpath='{{.spec.podCIDRs[*]}}'").split()
            t.assertEqual(len(cidrs[n]), 2, n)
            t.assertTrue(cidrs[n][1].startswith("fd8a:3c5e:9b10:42") and cidrs[n][1].endswith("/64"), cidrs[n])
        print(f"K3S1-CIDR {cidrs}")
        for m, peer, peer_ip in [(worker, "ingress", "${ingressIP}"), (ingress, "worker", "${workerIP}")]:
            m.wait_until_succeeds("wg show flannel-wg latest-handshakes | awk '$2 > 0' | grep -q .", timeout=300)
            links = m.succeed("ip -o link show")
            t.assertNotIn("flannel-wg-v6", links, "one tunnel for both families")
            t.assertNotIn("flannel.1", links)
            wg = m.succeed("wg show flannel-wg").strip()
            print(f"K3S1-WG {m.name}: " + wg.replace("\n", " | "))
            t.assertIn("listening port: 51820", wg)
            # Over the peer's tailnet IPv4, with both of the peer's Pod ranges.
            t.assertIn(f"{peer_ip}:51820", m.succeed("wg show flannel-wg endpoints"))
            m.wait_until_succeeds(f"[ \"$(wg show flannel-wg allowed-ips | cut -f2 | tr ' ' '\\n' | sort | xargs)\" = \"{' '.join(sorted(cidrs[peer]))}\" ]", timeout=60)
            mtu = m.succeed("cat /sys/class/net/flannel-wg/mtu").strip()
            ts_mtu = m.succeed("cat /sys/class/net/tailscale0/mtu").strip()
            print(f"K3S1-FLANNEL {m.name} tailscale0-mtu={ts_mtu} flannel-wg-mtu={mtu} flannel-wg-ipv6={v6_addrs(m, 'flannel-wg')}")
            t.assertEqual(mtu, "1280")
            t.assertNotEqual(v6_addrs(m, "flannel-wg"), [])
        print("K3S1-FLANNEL subnet.env worker: " + worker.succeed("cat /run/flannel/subnet.env").strip().replace("\n", " "))

        worker.wait_until_succeeds(
            "[ \"$(kubectl -n kube-system get deploy coredns -o jsonpath='{.status.readyReplicas}')\" = 2 ]", timeout=900)
        worker.wait_until_succeeds("kubectl get serviceaccount default", timeout=120)
        kubectl("apply -f ${workloads}")
        kubectl("-n apps wait --for=condition=Available deploy --all --timeout=900s")
        kubectl("-n probe wait --for=condition=Available deploy --all --timeout=900s")

    with subtest("(3) Pods and Services with IPv4 and IPv6; IPv6 across the nodes"):
        ips = {a: pod_ips(a) for a in ${builtins.toJSON (builtins.attrNames svcIPs)}}
        print(f"K3S1-PODIPS {ips}")
        for a, l in ips.items():
            t.assertEqual(len(l), 2, a)
            t.assertTrue(l[1].startswith("fd8a:3c5e:9b10:42"), l)
        mtu = in_pod("web-a", "cat /sys/class/net/eth0/mtu")[1].strip()
        print(f"K3S1-POD eth0 mtu={mtu}")
        t.assertEqual(mtu, "1280")
        for name, s in ${builtins.toJSON svcIPs}.items():
            got = kubectl(f"-n apps get svc {name} -o jsonpath='{{.spec.clusterIPs[*]}} {{.spec.ipFamilyPolicy}}'").split()
            print(f"K3S1-SVC {name}: {got}")
            t.assertEqual(got, [s["v4"], s["v6"], "RequireDualStack"])
        frag0 = frag_creates(worker)
        # Pod to Pod and Pod to Service over IPv6, ingress -> worker and worker -> ingress.
        for src, dst, svc6 in [("web-a", "api-b", "${svcIPs.api-b.v6}"), ("api-b", "db-c", "${svcIPs.db-c.v6}")]:
            for target in [v6_of(ips[dst]), svc6]:
                st, out = in_pod(src, f"socat -T5 {sock(target, 8000)} -")
                print(f"K3S1-POD6 {src} -> [{target}]:8000: {out.strip().splitlines()[-1:]}")
                t.assertEqual(st, 0, out)
                t.assertEqual(peer_addr(out, "from"), v6_of(ips[src]), "no NAT inside the cluster")
            size = in_pod(src, f"bash -c \"socat -T10 -u {sock(v6_of(ips[dst]), 8001)} - | wc -c\"")[1].strip()
            print(f"K3S1-BULK6 {src} -> {dst}: {size}")
            t.assertEqual(size, "2000000")
        frag1 = frag_creates(worker)
        print(f"K3S1-FRAG worker Ip FragCreates {frag0} -> {frag1} (flannel-wg 1280 + 60 over tailscale0 1280)")

    with subtest("(4) CoreDNS: AAAA for Services and outside names"):
        for app in ["probe-w", "probe-i"]:
            out6 = worker.wait_until_succeeds(f"kubectl -n probe exec {pod(app, 'probe')} -- getent ahostsv6 api-b.apps.svc.cluster.local", timeout=120)
            out4 = kubectl(f"-n probe exec {pod(app, 'probe')} -- getent ahostsv4 api-b.apps.svc.cluster.local")
            up6 = worker.wait_until_succeeds(f"kubectl -n probe exec {pod(app, 'probe')} -- getent ahostsv6 upstream.test", timeout=120)
            print(f"K3S1-DNS {app}: api-b AAAA {out6.split()[:1]} A {out4.split()[:1]}; upstream.test AAAA {up6.split()[:1]}")
            t.assertIn("${svcIPs.api-b.v6}", out6)
            t.assertIn("${svcIPs.api-b.v4}", out4)
            t.assertIn("${outsideIP6}", up6)

    with subtest("(5) IPv6 out of a Pod on ingress"):
        out = ingress.succeed(f"socat -T5 {sock('${outsideIP6}', 7000)} - </dev/null")  # the host itself
        t.assertEqual(peer_addr(out, "seen"), "${ingressIP6}")
        st, out = in_pod("probe-i", f"socat -T5 {sock('${outsideIP6}', 7000)} -", ns="probe")
        print(f"K3S1-EGRESS6 probe-i -> [${outsideIP6}]:7000: status={st} {out.strip()}")
        t.assertEqual(st, 0, out)
        t.assertEqual(peer_addr(out, "seen"), "${ingressIP6}", "masqueraded to ingress's address")

    with subtest("(6) home-desktop: no IPv6 on the uplink or out of it"):
        t.assertEqual(worker.succeed("cat /proc/sys/net/ipv6/conf/eth1/disable_ipv6").strip(), "1")
        t.assertEqual(v6_addrs(worker, "eth1"), [])
        ifaces = sorted(set(l.split()[-1] for l in worker.succeed("cat /proc/net/if_inet6").splitlines()))
        print(f"K3S1-RED worker interfaces with IPv6: {ifaces}")
        print("K3S1-RED worker IPv6 routes: " + worker.succeed("ip -6 route show table all | grep -v '^local\\|^multicast\\|^anycast' || true").strip().replace("\n", " | "))
        t.assertNotIn("default", worker.succeed("ip -6 route show"))
        for target in ["${outsideIP6}", "${internetIP6}"]:
            st, out = in_pod("probe-w", f"socat -T5 {sock(target, 7000)} -", ns="probe")
            print(f"K3S1-RED probe-w -> [{target}]:7000: status={st} {out.strip().splitlines()[-1:]}")
            t.assertNotEqual(st, 0, out)
            st, out = tcp_open(worker, target, 7000)
            print(f"K3S1-RED worker host -> [{target}]:7000: status={st} {out.strip().splitlines()[-1:]}")
            t.assertNotEqual(st, 0, out)
        # A root on the worker routes an outside address into the tunnel.
        wg_peer = worker.succeed("wg show flannel-wg peers").strip()
        allowed = worker.succeed("wg show flannel-wg allowed-ips | cut -f2").strip().replace(" ", ",")
        worker.succeed(f"wg set flannel-wg peer {wg_peer} allowed-ips {allowed},${outsideIP6}/128")
        worker.succeed("ip -6 route add ${outsideIP6}/128 dev flannel-wg")
        st, out = in_pod("probe-w", f"socat -T5 {sock('${outsideIP6}', 7000)} -", ns="probe")
        print(f"K3S1-RED via the tunnel, guard on: status={st} {out.strip().splitlines()[-1:]}")
        t.assertNotEqual(st, 0, out)
        guard = ingress.succeed("ip6tables -w -t mangle -L oriom-k3s-tunnel -n -v -x")
        print("K3S1-RED ingress guard: " + " | ".join(l.strip() for l in guard.splitlines() if "DROP" in l))
        t.assertTrue(any(l.split()[2] == "DROP" and int(l.split()[0]) > 0 for l in guard.splitlines()[2:] if len(l.split()) > 2))
        # Without the guard ingress forwards it and masquerades it: what it is for.
        ingress.succeed("ip6tables -w -t mangle -D PREROUTING -i flannel-wg -j oriom-k3s-tunnel")
        st, out = in_pod("probe-w", f"socat -T5 {sock('${outsideIP6}', 7000)} -", ns="probe")
        print(f"K3S1-RED via the tunnel, guard off: status={st} {out.strip().splitlines()[-1:]}")
        ingress.succeed("ip6tables -w -t mangle -I PREROUTING 1 -i flannel-wg -j oriom-k3s-tunnel")
        worker.succeed("ip -6 route del ${outsideIP6}/128 dev flannel-wg")
        worker.succeed(f"wg set flannel-wg peer {wg_peer} allowed-ips {allowed}")
        t.assertIn("seen", out, f"control: without the guard the worker gets out through ingress: {out}")
        t.assertEqual(peer_addr(out, "seen"), "${ingressIP6}")

    with subtest("(7) Caddy on the host to Pods over IPv6, under default deny"):
        def get(host):
            status, code = internet.execute(
                f"curl -s -o /tmp/body -w '%{{http_code}}' --max-time 15 -H 'Host: {host}' http://${ingressPublic}/")
            body = internet.execute("cat /tmp/body")[1].strip() if status == 0 else ""
            return (code.strip() if status == 0 else "000"), body
        ingress.wait_for_unit("caddy")
        hosts = ${builtins.toJSON (builtins.attrNames caddyHosts)}
        seen = {}
        for host in hosts:
            internet.wait_until_succeeds(f"curl -sf -o /dev/null --max-time 10 -H 'Host: {host}' http://${ingressPublic}/", timeout=120)
            code, body = get(host)
            seen[host] = peer_addr(body, "from")
            print(f"K3S1-CADDY before policies {host}: {code} {body}")
            t.assertEqual(code, "200", host)
        kubectl("apply -f ${policies}")
        worker.wait_until_fails(f"kubectl -n apps exec {pod('other-d')} -- socat -T3 TCP:db-c:8000,connect-timeout=2 -", timeout=120)
        worker.wait_until_fails(f"kubectl -n apps exec {pod('web-a')} -- socat -T3 TCP:db-c:8000,connect-timeout=2 -", timeout=120)
        time.sleep(5)
        after = {h: get(h)[0] for h in hosts}
        print(f"K3S1-CADDY default deny only: {after}")
        # Same node: open whatever the policies say (stage 0's finding, accepted).
        t.assertEqual(after, {"a.test": "200", "b.test": "502", "a6.test": "200", "b6.test": "502", "c6.test": "200", "d6.test": "502"})
        policy = {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
                  "metadata": {"name": "host-caddy-to-api-b", "namespace": "apps"},
                  "spec": {"podSelector": {"matchLabels": {"app": "api-b"}}, "policyTypes": ["Ingress"],
                           "ingress": [{"from": [{"ipBlock": {"cidr": f"{seen['b.test']}/32"}},
                                                 {"ipBlock": {"cidr": f"{seen['b6.test']}/128"}}],
                                        "ports": [{"protocol": "TCP", "port": 8000}]}]}}
        worker.succeed(f"echo '{json.dumps(policy)}' | kubectl apply -f -")
        internet.wait_until_succeeds("curl -sf -o /dev/null --max-time 10 -H 'Host: b6.test' http://${ingressPublic}/", timeout=120)
        time.sleep(5)
        results = {h: get(h)[0] for h in hosts}
        print(f"K3S1-CADDY with the host's IPv4 and IPv6 allowed to api-b: {results}")
        t.assertEqual(results["b.test"], "200")
        t.assertEqual(results["b6.test"], "200")
        t.assertEqual(results["d6.test"], "502", "other-d on the worker stays private over IPv6")

    with subtest("(8) the worker's egress filter (IPv4) with dual-stack"):
        st, out = in_pod("probe-w", "socat -T5 TCP:${internetIP}:7000,connect-timeout=3 -", ns="probe")
        print(f"K3S1-EGRESS4 probe-w -> ${internetIP}:7000: status={st} {out.strip()}")
        t.assertEqual(st, 0, out)
        st, out = in_pod("probe-w", "socat -T5 TCP:${blockedAddr}:7000,connect-timeout=3 -", ns="probe")
        print(f"K3S1-EGRESS4 probe-w -> ${blockedAddr}:7000: status={st}")
        t.assertNotEqual(st, 0, out)

    with subtest("not one IPv6 frame from the worker's uplink"):
        internet.succeed("systemctl stop cap6")
        frames = internet.succeed(f"tcpdump -r /tmp/v6.pcap -n -e ether src {worker_mac} 2>/dev/null | wc -l").strip()
        total = internet.succeed("tcpdump -r /tmp/v6.pcap -n 2>/dev/null | wc -l").strip()
        print(f"K3S1-RED IPv6 frames on the link: {total} in all, {frames} from the worker ({worker_mac})")
        t.assertEqual(frames, "0")
        t.assertNotEqual(total, "0", "control: the link carries IPv6 (ingress)")

    with subtest("memory"):
        for m in [worker, ingress]:
            used = m.succeed("free -m | awk '/^Mem:/ {print $3}'").strip()
            rss = m.succeed("ps -eo rss=,comm= | awk '$2 ~ /^(k3s|containerd)/ {s[$2]+=$1} END {for (k in s) printf \"%s=%dMiB \", k, s[k]/1024}'").strip()
            print(f"K3S1-MEM {m.name}: used={used}MiB rss[{rss}]")
  '';
}
