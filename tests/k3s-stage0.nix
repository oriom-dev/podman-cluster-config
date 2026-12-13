# What the k3s migration plan (§6) asks to check before production, on the
# production Headscale policy (QEMU VMs; needs KVM).
#
#   nix build .#vmTests.k3s-stage0 -L
#
# Not a flake check (tests/net-isolation.md, "flake check に入れない理由"). All
# keys and tokens are made up for the test. Results: tests/k3s-stage0.md.
#
# Three VMs on one link that plays the internet, with public-looking addresses
# from TEST-NET-2 (the test network's 192.168.1.0/24 is a range the worker's
# egress filter drops):
#   - `internet` (198.51.100.1): Headscale with containers/headscale/acl.hujson
#     (plus tests/lib/k3s-acl-rules.hujson while those rules are not in it), DNS
#     on 1.1.1.1 and 9.9.9.9, a web server; it also holds 10.250.0.1, a blocked
#     range for the worker.
#   - `worker` (198.51.100.3, home-desktop): hosts/common, IPv6 off and the
#     egress filter of nodes/_base (when that module exists) as on the node,
#     tag:worker, the k3s server.
#   - `ingress` (198.51.100.2, kagoya-vps): hosts/common with IPv6, tag:ingress,
#     a k3s agent, Caddy on the host (not in a Pod) in front of Services.
# k3s uses tailscale0 as its only underlay, flannel's wireguard-native backend,
# our own CoreDNS with `forward`, secrets encryption. Checks, in order:
#  1. the ACL: exactly the k3s ports pass, everything else stays closed, both ways
#  2. the cluster forms; flannel wireguard-native (peers, allowed-ips, MTU);
#     versions; the server reaches the agent's Pods (exec, logs) without 10250
#  3. a worker root cannot send into the tunnel as an address outside its own
#     Pod range (WireGuard allowed-ips); 2 MB both ways
#  4. CoreDNS: cluster names and outside names (forward) on both nodes
#  5. IPv6: the Pod-side interfaces on ingress carry none
#  6. the host firewall: no port of the ingress host from the worker through the tunnel
#  7. Caddy on the host to Pods under default-deny NetworkPolicies
#  8. Node authorizer and NodeRestriction; secrets encrypted at rest
#  9. the egress filter: Pods on the worker are filtered too, k3s is not hit
# 10. memory of the server and the agent
# Lines starting with K3S0- are the measurements for the report.
{ pkgs, lib, ... }:
let
  net = "198.51.100";
  internetIP = "${net}.1";
  ingressPublic = "${net}.2";
  workerPublic = "${net}.3";
  # Sequential allocation; ingress enrolls first, as kagoya-vps did.
  ingressIP = "100.64.0.1";
  workerIP = "100.64.0.2";
  blockedAddr = "10.250.0.1"; # desktop-1's gateway on the node switch

  w = import ./lib/net-k3s-workload.nix {
    inherit pkgs lib;
    dnsForward = [ "1.1.1.1" "9.9.9.9" ]; # as the nodes' resolv.conf
  };
  tokenFile = pkgs.writeText "k3s-token" "k3s-stage0-token";

  tls = pkgs.runCommand "headscale-test-tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
      -out cert.pem -keyout key.pem -subj '/CN=headscale.test' \
      -addext "subjectAltName=DNS:headscale.test"
    mkdir -p $out && cp cert.pem key.pem $out
  '';

  # The production policy. Until the k3s rules are in it, they are appended
  # from tests/lib/k3s-acl-rules.hujson (the proposal).
  aclFile = ../containers/headscale/acl.hujson;
  aclText = builtins.readFile aclFile;
  aclEnd = "}\n  ]\n}\n";
  policy =
    if lib.hasInfix "tag:ingress:51820" aclText then aclFile
    else
      assert lib.hasSuffix aclEnd aclText;
      pkgs.writeText "acl.hujson" (lib.removeSuffix aclEnd aclText
        + "},\n" + builtins.readFile ./lib/k3s-acl-rules.hujson + "  ]\n}\n");

  # The egress filter of the generic node (item 106). Used when the module exists.
  egressModule = ../nodes/_base/egress.nix;
  hasEgress = builtins.pathExists egressModule;

  uplink = host: { lib, ... }: {
    networking = {
      # No DHCP default route on eth0 (the test driver's QEMU user network):
      # tailscaled would bind to it and never reach Headscale.
      useDHCP = lib.mkForce false;
      interfaces.eth1.ipv4.addresses = lib.mkForce [{ address = "${net}.${toString host}"; prefixLength = 24; }];
      defaultGateway = { address = internetIP; interface = "eth1"; };
      nameservers = [ "1.1.1.1" "9.9.9.9" ];
    };
    security.pki.certificateFiles = [ "${tls}/cert.pem" ];
  };

  # Ports opened on tailscale0 in the test only, so that the ACL is what
  # decides (production opens only what k3s uses).
  probeTCP = [ 6443 8000 9925 9999 10250 51820 ];
  probeUDP = [ 51820 9998 ];

  k3sNode = role: ip: { lib, ... }: {
    virtualisation = {
      memorySize = if role == "server" then 2048 else 1536;
      diskSize = 4096;
    };
    environment.systemPackages = with pkgs; [ kubectl jq socat procps wireguard-tools curl sqlite ];
    environment.sessionVariables.KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";

    services.k3s = {
      enable = true;
      inherit role tokenFile;
      images = [ w.image w.corednsImage ];
      nodeIP = ip;
      extraFlags = [
        "--pause-image ${w.imageRef}"
        "--flannel-iface tailscale0"
      ] ++ lib.optionals (role == "server") [
        "--flannel-backend wireguard-native"
        "--disable coredns" # ours, with forward (tests/lib/net-k3s-workload.nix)
        "--disable traefik"
        "--disable servicelb"
        "--disable local-storage"
        "--disable metrics-server"
        "--secrets-encryption"
        "--write-kubeconfig-mode 0600"
        "--tls-san ${ip}"
      ];
    } // lib.optionalAttrs (role == "server") {
      # Not "coredns": k3s deletes the manifest of that name when it is disabled.
      manifests.test-coredns.content = w.coredns;
    } // lib.optionalAttrs (role == "agent") {
      serverAddr = "https://${workerIP}:6443";
    };
    # Started by the test once the node is on the tailnet.
    systemd.services.k3s.wantedBy = lib.mkForce [ ];

    networking.dhcpcd.denyInterfaces = [ "flannel*" "cni*" "veth*" ];

    networking.firewall = {
      interfaces.tailscale0 = {
        allowedTCPPorts = probeTCP;
        allowedUDPPorts = probeUDP;
      };
      # As tests/net-isolation.nix, for the wireguard-native interface: new
      # connections from the Pod bridge and the tunnel never reach the host,
      # except Pods on the server to the API server.
      extraCommands = ''
        ip46tables -I nixos-fw 1 -i flannel-wg -m conntrack --ctstate NEW -j nixos-fw-log-refuse
        ip46tables -I nixos-fw 1 -i cni0 -m conntrack --ctstate NEW -j nixos-fw-log-refuse
      '' + lib.optionalString (role == "server") ''
        ip46tables -I nixos-fw 1 -i cni0 -p tcp --dport 6443 -m conntrack --ctstate NEW -j nixos-fw-accept
      '';
    };
  };

  clusterIPs = {
    web-a = "10.43.100.10"; # ingress, published by the host Caddy
    api-b = "10.43.100.11"; # worker, published by the host Caddy
    db-c = "10.43.100.12"; # ingress, not published
    other-d = "10.43.100.13"; # worker, not published
  };
  services = {
    web-a.node = "ingress";
    api-b.node = "worker";
    db-c.node = "ingress";
    other-d.node = "worker";
  };
  probes = {
    probe-w = { node = "worker"; namespace = "probe"; };
    probe-i = { node = "ingress"; namespace = "probe"; };
  };
  workloads = pkgs.writeText "workloads.yaml" (w.toYAML (
    [{ apiVersion = "v1"; kind = "Namespace"; metadata.name = "apps"; }]
    ++ lib.mapAttrsToList w.deployment services
    ++ lib.mapAttrsToList (n: s: w.service n (s // { clusterIP = clusterIPs.${n}; })) services
    ++ [{ apiVersion = "v1"; kind = "Namespace"; metadata.name = "probe"; }]
    ++ lib.mapAttrsToList w.deployment probes
  ));
  # Default deny and DNS for every Pod in apps (the host Caddy's allows are
  # added by the test once the address it shows up with is known).
  policies = pkgs.writeText "policies.yaml" (w.toYAML w.basePolicies);

  caddyHosts = {
    "a.test" = "web-a";
    "b.test" = "api-b";
    "c.test" = "db-c";
    "d.test" = "other-d";
  };
in
pkgs.testers.runNixOSTest {
  name = "k3s-stage0";

  nodes = {
    internet = { lib, ... }: {
      virtualisation.memorySize = 768;
      networking = {
        interfaces.eth1.ipv4.addresses = lib.mkForce ([{ address = internetIP; prefixLength = 24; }]
          ++ map (a: { address = a; prefixLength = 32; }) [ "1.1.1.1" "9.9.9.9" blockedAddr ]);
        firewall.enable = false;
      };
      services.dnsmasq = {
        enable = true;
        resolveLocalQueries = false;
        settings = {
          listen-address = [ "1.1.1.1" "9.9.9.9" ];
          bind-interfaces = true;
          no-resolv = true;
          address = [ "/headscale.test/${internetIP}" "/upstream.test/${internetIP}" ];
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
        virtualHosts.default = {
          default = true;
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
      # Also the outside client of the entry point.
      environment.systemPackages = [ pkgs.headscale pkgs.jq pkgs.curl ];
    };

    ingress = { lib, ... }: {
      imports = [ ../hosts/common (uplink 2) (k3sNode "agent" ingressIP) ];
      # As kagoya-vps: IPv6 on, with a global address (the test framework's
      # 2001:db8:1::/64 on eth1).
      networking.enableIPv6 = true;
      # The entry point stays on the host (plan §1): Caddy proxies to fixed
      # ClusterIPs, since the host does not use the cluster DNS.
      services.caddy = {
        enable = true;
        globalConfig = "auto_https off";
        virtualHosts = lib.mapAttrs' (host: svc: lib.nameValuePair "http://${host}" {
          extraConfig = "reverse_proxy ${clusterIPs.${svc}}:8000";
        }) caddyHosts;
      };
      networking.firewall.interfaces.eth1.allowedTCPPorts = [ 80 ];
    };

    worker = { lib, ... }: {
      imports = [ ../hosts/common (uplink 3) (k3sNode "server" workerIP) ]
        ++ lib.optionals hasEgress [ egressModule { oriom.egressFilter = { enable = true; interface = "eth1"; }; } ];
      # As nodes/_base/node.nix.
      networking.enableIPv6 = false;
    };
  };

  testScript = ''
    import json
    import time

    has_egress = ${if hasEgress then "True" else "False"}

    def kubectl(cmd):
        return worker.succeed(f"kubectl {cmd}")

    def pod(app, ns="apps"):
        return kubectl(f"-n {ns} get po -l app={app} -o jsonpath='{{.items[0].metadata.name}}'").strip()

    def pod_ip(app, ns="apps"):
        return kubectl(f"-n {ns} get po -l app={app} -o jsonpath='{{.items[0].status.podIP}}'").strip()

    def in_pod(app, cmd, ns="apps"):
        return worker.execute(f"kubectl -n {ns} exec {pod(app, ns)} -- {cmd} 2>&1")

    def tcp_open(m, addr, port):
        return m.execute(f"socat -T3 TCP:{addr}:{port},connect-timeout=3 - </dev/null 2>&1")

    def dropped(status, out, what):
        # No answer at all (an ACL or firewall drop), not a closed port.
        t.assertNotEqual(status, 0, f"{what} should be blocked: {out}")
        t.assertRegex(out, "timed out|Operation now in progress", f"{what} must be dropped: {out}")
        t.assertNotIn("Connection refused", out)

    def mem(m, unit, procs, label):
        cur = m.succeed(f"systemctl show {unit} -p MemoryCurrent --value").strip()
        cur = int(cur) if cur.isdigit() else 0
        rss = m.succeed("ps -eo rss=,comm= | awk '$2 ~ /^(" + procs + ")/ {s[$2]+=$1} END {for (k in s) printf \"%s=%dMiB \", k, s[k]/1024}'").strip()
        used = m.succeed("free -m | awk '/^Mem:/ {print $3}'").strip()
        avail = m.succeed("free -m | awk '/^Mem:/ {print $7}'").strip()
        print(f"K3S0-MEM {m.name} {label}: {unit}={cur // 1048576}MiB rss[{rss}] used={used}MiB available={avail}MiB")

    start_all()
    internet.wait_for_unit("headscale")
    internet.wait_for_unit("nginx")
    internet.wait_for_unit("dnsmasq")
    internet.wait_for_open_port(443)

    def enroll(m, ip, tag):
        key = internet.wait_until_succeeds(
            f"headscale preauthkeys create --reusable --tags {tag} --expiration 10m -o json | jq -er .key", timeout=300).strip()
        m.wait_for_unit("tailscaled")
        m.wait_until_succeeds("getent hosts headscale.test", timeout=300)
        m.succeed(f"tailscale up --login-server=https://headscale.test --auth-key={key} "
                  f"--hostname={m.name} --accept-dns=false --netfilter-mode=off --timeout=60s")
        t.assertEqual(m.succeed("tailscale ip -4").strip(), ip)

    with subtest("versions"):
        print("K3S0-VERSION " + worker.succeed("k3s --version | sed -n 1p").strip()
              + " | headscale " + internet.succeed("headscale version 2>&1 | sed -n 1p").strip()
              + " | tailscale " + worker.succeed("tailscale version | sed -n 1p").strip()
              + " | kernel " + worker.succeed("uname -r").strip()
              + " | coredns ${w.corednsVersion}"
              + f" | egress filter: {has_egress}")

    with subtest("(1) the ACL: the k3s ports pass, nothing else does"):
        enroll(ingress, "${ingressIP}", "tag:ingress")
        enroll(worker, "${workerIP}", "tag:worker")
        ingress.wait_until_succeeds("tailscale ping -c 1 ${workerIP}", timeout=60)
        mem(worker, "k3s", "k3s|containerd", "before k3s")
        mem(ingress, "k3s", "k3s|containerd", "before k3s")
        # Stand-in listeners on every probed port of both nodes (k3s is not running yet).
        for m in [worker, ingress]:
            for port in ${builtins.toJSON probeTCP}:
                m.succeed(f"systemd-run --unit=tcp{port} socat TCP4-LISTEN:{port},fork,reuseaddr SYSTEM:'echo open'")
            for port in ${builtins.toJSON probeUDP}:
                m.succeed(f"systemd-run --unit=udp{port} socat -u UDP4-RECVFROM:{port},fork OPEN:/tmp/udp{port},creat,append")
        for m, ip in [(worker, "${workerIP}"), (ingress, "${ingressIP}")]:
            for port in ${builtins.toJSON probeTCP}:
                m.wait_for_open_port(port, addr=ip)
        # Expected per direction: (proto, port) -> passes.
        expect = {
            (ingress, worker, "${workerIP}"): {
                ("tcp", 6443): True, ("udp", 51820): True,       # k3s
                ("tcp", 8000): True, ("tcp", 9925): True,         # restic, metrics (already)
                ("tcp", 22): False, ("tcp", 10250): False, ("tcp", 9999): False,
                ("tcp", 51820): False, ("udp", 9998): False,
            },
            (worker, ingress, "${ingressIP}"): {
                ("udp", 51820): True,                             # k3s, the only one
                ("tcp", 6443): False, ("tcp", 10250): False, ("tcp", 22): False,
                ("tcp", 8000): False, ("tcp", 9925): False, ("tcp", 9999): False,
                ("tcp", 51820): False, ("udp", 9998): False,
            },
        }
        for (src, dst, ip), table in expect.items():
            for (proto, port), passes in sorted(table.items()):
                what = f"{src.name} -> {dst.name} {proto}/{port}"
                if proto == "tcp":
                    # Control: open from the node itself on its tailnet address.
                    dst.succeed(f"timeout 5 bash -c '</dev/tcp/{ip}/{port}'")
                    status, out = tcp_open(src, ip, port)
                    print(f"K3S0-ACL {what}: {'pass' if status == 0 else 'blocked'}")
                    if passes:
                        t.assertEqual(status, 0, f"{what} should pass: {out}")
                    else:
                        dropped(status, out, what)
                else:
                    marker = f"from-{src.name}-{port}"
                    # Control: the listener records a datagram from the node itself.
                    dst.succeed(f"echo self-{port} | socat -u - UDP4-SENDTO:{ip}:{port}")
                    dst.wait_until_succeeds(f"grep -q self-{port} /tmp/udp{port}", timeout=10)
                    for _ in range(3):
                        src.succeed(f"echo {marker} | socat -u - UDP4-SENDTO:{ip}:{port}")
                    time.sleep(3)
                    got = dst.execute(f"grep -q {marker} /tmp/udp{port}")[0] == 0
                    print(f"K3S0-ACL {what}: {'pass' if got else 'blocked'}")
                    t.assertEqual(got, passes, what)
        for m in [worker, ingress]:
            m.succeed("systemctl stop " + " ".join([f"tcp{p}" for p in ${builtins.toJSON probeTCP}]
                                                    + [f"udp{p}" for p in ${builtins.toJSON probeUDP}]))

    with subtest("(2) the cluster forms over tailscale0 with wireguard-native"):
        worker.succeed("systemctl start k3s")
        worker.wait_until_succeeds("kubectl get node worker", timeout=900)
        ingress.succeed("systemctl start k3s")
        worker.wait_until_succeeds(
            "[ $(kubectl get nodes -o json | jq '[.items[] | select(.status.conditions[] | select(.type==\"Ready\" and .status==\"True\"))] | length') -eq 2 ]",
            timeout=900)
        print("K3S0-NODES " + kubectl("get nodes -o wide").strip().replace("\n", " | "))
        ips = kubectl("get nodes -o jsonpath='{.items[*].status.addresses[?(@.type==\"InternalIP\")].address}'").split()
        t.assertEqual(sorted(ips), ["${ingressIP}", "${workerIP}"])
        backend = worker.wait_until_succeeds(
            "kubectl get node ingress -o jsonpath='{.metadata.annotations.flannel\\.alpha\\.coreos\\.com/backend-type}' | grep .",
            timeout=300).strip()
        print(f"K3S0-FLANNEL backend-type={backend}")
        t.assertNotEqual(backend, "vxlan")
        for m in [worker, ingress]:
            m.wait_until_succeeds("wg show flannel-wg latest-handshakes | awk '$2 > 0' | grep -q .", timeout=300)
            wg = m.succeed("wg show flannel-wg").strip()
            print(f"K3S0-WG {m.name}: " + wg.replace("\n", " | "))
            t.assertIn("listening port: 51820", wg)
            mtu = m.succeed("cat /sys/class/net/flannel-wg/mtu").strip()
            print(f"K3S0-FLANNEL {m.name} tailscale0-mtu={m.succeed('cat /sys/class/net/tailscale0/mtu').strip()} flannel-wg-mtu={mtu}")
            t.assertFalse(m.succeed("ip -o link show").count("flannel.1"), "no VXLAN interface")
        cidrs = {n: kubectl(f"get node {n} -o jsonpath='{{.spec.podCIDR}}'").strip() for n in ["worker", "ingress"]}
        print(f"K3S0-CIDR {cidrs}")
        # Each node accepts from the other only that node's Pod range.
        allowed = ingress.succeed("wg show flannel-wg allowed-ips").split()[1:]
        t.assertEqual(allowed, [cidrs["worker"]])
        allowed = worker.succeed("wg show flannel-wg allowed-ips").split()[1:]
        t.assertEqual(allowed, [cidrs["ingress"]])
        # The WireGuard endpoint is the peer's tailnet address, so the outer
        # packets ride tailscale0.
        t.assertIn("${ingressIP}:51820", worker.succeed("wg show flannel-wg endpoints"))
        t.assertIn("${workerIP}:51820", ingress.succeed("wg show flannel-wg endpoints"))
        worker.succeed("ip route get ${ingressIP} | grep -q 'dev tailscale0'")

        worker.wait_until_succeeds(
            "[ \"$(kubectl -n kube-system get deploy coredns -o jsonpath='{.status.readyReplicas}')\" = 2 ]", timeout=900)
        worker.wait_until_succeeds("kubectl get serviceaccount default", timeout=120)
        kubectl("apply -f ${workloads}")
        kubectl("-n apps wait --for=condition=Available deploy --all --timeout=900s")
        kubectl("-n probe wait --for=condition=Available deploy --all --timeout=900s")
        mtu = in_pod("web-a", "cat /sys/class/net/eth0/mtu")[1].strip()
        print(f"K3S0-FLANNEL pod eth0 mtu={mtu}")
        # Server -> agent kubelet without 10250 in the ACL: exec and logs on ingress.
        t.assertEqual(kubectl("get po -n apps -l app=web-a -o jsonpath='{.items[0].spec.nodeName}'").strip(), "ingress")
        t.assertEqual(in_pod("web-a", "echo exec-ok")[1].strip(), "exec-ok")
        kubectl(f"-n apps logs {pod('web-a')}")
        print("K3S0-KUBELET exec and logs on ingress work without 10250 in the ACL")

    with subtest("(3) WireGuard allowed-ips: no spoofed Pod address from the worker"):
        probe_i = pod_ip("probe-i", "probe")
        own = worker.succeed("ip -4 -o addr show cni0 | awk '{print $4}' | cut -d/ -f1").strip()
        spoof = probe_i.rsplit(".", 1)[0] + ".250"
        # A root on the worker controls its own NAT: keep flannel's masquerade
        # from rewriting the chosen source addresses.
        for src in [own, spoof]:
            worker.succeed(f"iptables -w -t nat -I POSTROUTING 1 -s {src} -d {probe_i} -j RETURN")
        # Control: the worker host, from its own Pod range, reaches a Pod on
        # ingress, and the Pod sees that address unchanged.
        out = worker.succeed(f"socat -T5 TCP:{probe_i}:8000,bind={own},connect-timeout=3 - </dev/null")
        print(f"K3S0-SPOOF control worker as {own} -> {probe_i}: {out.strip().splitlines()[-1:]}")
        t.assertIn(f"from {own}", out)
        # The same from an address in ingress's own Pod range.
        worker.succeed(f"ip addr add {spoof}/32 dev lo")
        status, out = worker.execute(f"socat -T5 TCP:{probe_i}:8000,bind={spoof},connect-timeout=3 - </dev/null 2>&1")
        print(f"K3S0-SPOOF worker as {spoof} -> {probe_i}: status={status} {out.strip().splitlines()[-1:]}")
        dropped(status, out, "spoofed source")
        worker.succeed(f"ip addr del {spoof}/32 dev lo")
        # 2 MB through WireGuard in WireGuard, both ways.
        for src, dst in [("web-a", "api-b"), ("api-b", "db-c")]:
            size = in_pod(src, f"bash -c 'socat -T10 -u TCP:{dst}:8001 - | wc -c'")[1].strip()
            print(f"K3S0-BULK {src} -> {dst}: {size}")
            t.assertEqual(size, "2000000")

    with subtest("(4) CoreDNS: cluster names and outside names on both nodes"):
        print("K3S0-COREDNS " + kubectl("-n kube-system get configmap coredns -o jsonpath='{.data.Corefile}'").replace("\n", " "))
        dns_nodes = kubectl("-n kube-system get po -l k8s-app=kube-dns -o jsonpath='{.items[*].spec.nodeName}'").split()
        t.assertEqual(sorted(dns_nodes), ["ingress", "worker"])
        for app in ["probe-w", "probe-i"]:
            worker.wait_until_succeeds(f"kubectl -n probe exec {pod(app, 'probe')} -- getent hosts api-b.apps.svc.cluster.local", timeout=120)
            out = worker.wait_until_succeeds(f"kubectl -n probe exec {pod(app, 'probe')} -- getent hosts upstream.test", timeout=120)
            print(f"K3S0-COREDNS {app}: upstream.test -> {out.strip()}")
            t.assertIn("${internetIP}", out)
        # No forwarding loop (the loop plugin would have stopped CoreDNS).
        for p in kubectl("-n kube-system get po -l k8s-app=kube-dns -o jsonpath='{.items[*].metadata.name}'").split():
            logs = kubectl(f"-n kube-system logs {p}")
            t.assertNotIn("Loop", logs)

    with subtest("(5) IPv6 on ingress: none on the Pod side"):
        t.assertEqual(ingress.succeed("cat /proc/sys/net/ipv6/conf/all/disable_ipv6").strip(), "0")
        print("K3S0-IPV6 ingress global: " + ingress.succeed("ip -6 -o addr show scope global | awk '{print $2, $4}'").strip().replace("\n", "; "))
        print("K3S0-IPV6 worker: all.disable_ipv6=" + worker.succeed("cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo absent").strip())
        probe_i_pod = pod("probe-i", "probe")
        for where, run in [("ingress", ingress.execute),
                           ("probe-i", lambda c: worker.execute(f"kubectl -n probe exec {probe_i_pod} -- {c}"))]:
            ifaces = ["flannel-wg", "cni0"] if where == "ingress" else ["eth0"]
            for iface in ifaces:
                attached = run(f"test -d /proc/sys/net/ipv6/conf/{iface}")[0] == 0
                mtu = run(f"cat /sys/class/net/{iface}/mtu")[1].strip()
                addrs = [l.split()[0] for l in run("cat /proc/net/if_inet6")[1].splitlines() if l.split()[-1:] == [iface]]
                print(f"K3S0-IPV6 {where} {iface}: mtu={mtu} ipv6-attached={attached} addresses={addrs}")
                t.assertEqual(addrs, [], f"{where} {iface}")
                t.assertFalse(attached, f"{where} {iface}")
        rules = ingress.succeed("ip6tables -w -S nixos-fw")
        for iface in ["flannel-wg", "cni0"]:
            t.assertIn(f"-i {iface} -m conntrack --ctstate NEW -j nixos-fw-log-refuse", rules)
        # Single stack: the nodes and Services are IPv4 only.
        t.assertNotIn(":", kubectl("get nodes -o jsonpath='{.items[*].spec.podCIDRs}'"))

    with subtest("(6) no port of the ingress host from the worker through the tunnel"):
        wg_ip = ingress.succeed("ip -4 -o addr show flannel-wg | awk '{print $4}' | cut -d/ -f1").strip()
        cni_ip = ingress.succeed("ip -4 -o addr show cni0 | awk '{print $4}' | cut -d/ -f1").strip()
        print(f"K3S0-HOSTPORT ingress flannel-wg={wg_ip} cni0={cni_ip}")
        ingress.succeed("systemd-run --unit=probe9999 socat TCP4-LISTEN:9999,fork,reuseaddr SYSTEM:'echo open'")
        ingress.wait_for_open_port(9999)
        probe_w = pod("probe-w", "probe")
        for addr in [wg_ip, cni_ip]:
            for port in [9999, 22, 10250]:
                ingress.succeed(f"timeout 5 bash -c '</dev/tcp/{addr}/{port}'")  # control
                dropped(*tcp_open(worker, addr, port), f"worker host -> {addr}:{port}")
                status, out = worker.execute(f"kubectl -n probe exec {probe_w} -- socat -T3 TCP:{addr}:{port},connect-timeout=3 - 2>&1")
                dropped(status, out, f"worker Pod -> {addr}:{port}")
        print("K3S0-HOSTPORT 12 probes dropped")
        ingress.succeed("systemctl stop probe9999")

    with subtest("(7) Caddy on the host to Pods under default deny"):
        def get(host):
            status, code = internet.execute(
                f"curl -s -o /tmp/body -w '%{{http_code}}' --max-time 15 -H 'Host: {host}' http://${ingressPublic}/")
            body = internet.execute("cat /tmp/body")[1].strip() if status == 0 else ""
            return (code.strip() if status == 0 else "000"), body
        ingress.wait_for_unit("caddy")
        seen = {}
        for host in ${builtins.toJSON (builtins.attrNames caddyHosts)}:
            code, body = get(host)
            internet.wait_until_succeeds(f"curl -sf -o /dev/null --max-time 10 -H 'Host: {host}' http://${ingressPublic}/", timeout=120)
            code, body = get(host)
            seen[host] = body.split()[-1]
            print(f"K3S0-CADDY before policies {host}: {code} {body}")
            t.assertEqual(code, "200", host)
        kubectl("apply -f ${policies}")
        # The default deny is programmed on both nodes.
        worker.wait_until_fails(f"kubectl -n apps exec {pod('other-d')} -- socat -T3 TCP:db-c:8000,connect-timeout=2 -", timeout=120)
        worker.wait_until_fails(f"kubectl -n apps exec {pod('web-a')} -- socat -T3 TCP:db-c:8000,connect-timeout=2 -", timeout=120)
        time.sleep(5)
        after_deny = {h: get(h)[0] for h in ${builtins.toJSON (builtins.attrNames caddyHosts)}}
        print(f"K3S0-CADDY default deny only: {after_deny}")
        # A finding, pinned so that a change shows up: kube-router accepts
        # anything from the Pod's own node (addrtype LOCAL), so the host Caddy
        # reaches every Pod on ingress whatever the policies say. Across nodes
        # it arrives from ingress's flannel-wg address and the deny holds.
        t.assertEqual(after_deny, {"a.test": "200", "b.test": "502", "c.test": "200", "d.test": "502"})
        t.assertEqual(seen["b.test"], seen["d.test"])
        # Allow the host Caddy to the published ones, by the address each one saw it from.
        for host, app in [("a.test", "web-a"), ("b.test", "api-b")]:
            policy = {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
                      "metadata": {"name": f"host-caddy-to-{app}", "namespace": "apps"},
                      "spec": {"podSelector": {"matchLabels": {"app": app}}, "policyTypes": ["Ingress"],
                               "ingress": [{"from": [{"ipBlock": {"cidr": f"{seen[host]}/32"}}],
                                            "ports": [{"protocol": "TCP", "port": 8000}]}]}}
            worker.succeed(f"echo '{json.dumps(policy)}' | kubectl apply -f -")
        internet.wait_until_succeeds("curl -sf -o /dev/null --max-time 10 -H 'Host: b.test' http://${ingressPublic}/", timeout=120)
        time.sleep(5)
        results = {h: get(h)[0] for h in ${builtins.toJSON (builtins.attrNames caddyHosts)}}
        print(f"K3S0-CADDY with ipBlock allows for a.test, b.test: {results}")
        t.assertEqual(results["a.test"], "200")
        t.assertEqual(results["b.test"], "200")
        t.assertEqual(results["d.test"], "502", "other-d on the worker must stay private")
        t.assertEqual(results["c.test"], "200", "same-node Pods stay open to the host (see above)")
        # The allow for the host's address does not let ingress Pods in.
        status, out = in_pod("probe-i", "socat -T3 TCP:${clusterIPs.api-b}:8000,connect-timeout=3 -", ns="probe")
        print(f"K3S0-CADDY probe-i (Pod on ingress) -> api-b: status={status} {out.strip().splitlines()[-1:]}")
        t.assertNotEqual(status, 0)
        t.assertIn("Connection refused", out)

    with subtest("(8) Node authorizer, NodeRestriction, secrets at rest"):
        kubectl("-n apps create secret generic stage0 --from-literal=v=plaintext-marker-k3s0")
        kc = "k3s kubectl --kubeconfig /var/lib/rancher/k3s/agent/kubelet.kubeconfig"
        ingress.succeed(f"{kc} get node ingress -o name")  # control: the agent's own identity works
        for cmd, what in [("-n apps get secret stage0", "read a Secret no Pod on ingress uses"),
                          ("label node worker k3s0=x", "label another node"),
                          ("delete node worker", "delete another node")]:
            status, out = ingress.execute(f"{kc} {cmd} 2>&1")
            print(f"K3S0-NODEAUTH ingress kubelet: {what}: status={status} {out.strip().splitlines()[-1:]}")
            t.assertNotEqual(status, 0, what)
            t.assertIn("orbidden", out)
        print("K3S0-SECRETS " + worker.succeed("k3s secrets-encrypt status").strip().replace("\n", "; "))
        worker.succeed("sync")
        t.assertEqual(worker.execute("grep -a -c plaintext-marker-k3s0 /var/lib/rancher/k3s/server/db/state.db*")[0], 1,
                      "the secret's value must not be in the datastore in plain text")
        t.assertEqual(kubectl("-n apps get secret stage0 -o jsonpath='{.data.v}' | base64 -d").strip(), "plaintext-marker-k3s0")

    with subtest("(9) the worker's egress filter with k3s"):
        # Pods on the worker reach the public internet through the uplink...
        out = in_pod("probe-w", "socat -T5 TCP:${internetIP}:80,connect-timeout=3 -", ns="probe")
        print(f"K3S0-EGRESS probe-w -> ${internetIP}:80: status={out[0]}")
        t.assertEqual(out[0], 0, f"a Pod on the worker reaches a public address: {out[1]}")
        # ... and an ingress Pod (no filter there) reaches the blocked address: the control.
        st, _ = worker.execute(f"kubectl -n probe exec {pod('probe-i', 'probe')} -- socat -T5 TCP:${blockedAddr}:80,connect-timeout=3 - </dev/null")
        t.assertEqual(st, 0, "the blocked address answers when nothing filters")
        st, out2 = in_pod("probe-w", "socat -T5 TCP:${blockedAddr}:80,connect-timeout=3 -", ns="probe")
        print(f"K3S0-EGRESS probe-w -> ${blockedAddr}:80: status={st} {out2.strip().splitlines()[-1:]}")
        if has_egress:
            t.assertNotEqual(st, 0, "a Pod on the worker must not reach a private address on the uplink")
            counters = worker.succeed("iptables -w -t mangle -L oriom-egress -n -v -x")
            print("K3S0-EGRESS counters: " + " | ".join(l for l in counters.splitlines() if "oriom-egress-drop" in l))
            for line in counters.splitlines():
                f = line.split()
                if len(f) >= 9 and f[2] == "oriom-egress-drop" and f[8] == "100.64.0.0/10":
                    t.assertEqual(int(f[0]), 0, "tailnet traffic (k3s, flannel) must not leave by the uplink")
            klog = worker.succeed("journalctl -k --no-pager --grep oriom-egress-drop || true")
            print("K3S0-EGRESS dropped: " + " | ".join(sorted(set(
                " ".join(x for x in l.split() if x.startswith(("DST=", "PROTO=", "DPT="))) for l in klog.splitlines() if "DST=" in l))))
            for bad in ["DST=100.64.", "DPT=6443", "DPT=51820", "DST=10.42.", "DST=10.43."]:
                t.assertNotIn(bad, klog)
        else:
            print("K3S0-EGRESS nodes/_base/egress.nix not in this tree; filter not tested")

    with subtest("(10) memory"):
        time.sleep(30)
        mem(worker, "k3s", "k3s|containerd", "server, steady")
        mem(ingress, "k3s", "k3s|containerd", "agent, steady")
        for n in ["worker", "ingress"]:
            print(f"K3S0-MEM pods on {n}: " + kubectl(f"get po -A --field-selector spec.nodeName={n} -o jsonpath='{{range .items[*]}}{{.metadata.namespace}}/{{.metadata.name}} {{end}}'"))
  '';
}
