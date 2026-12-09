# Network isolation, stage 0 of the k3s migration (QEMU VMs; needs KVM).
#
#   nix build .#vmTests.net-isolation -L
#
# Not a flake check on purpose; see tests/net-isolation.md. All keys and tokens
# here are made up for the test.
#
# Two nodes on a Headscale tailnet, shaped like production: `worker` (home-desktop)
# runs the k3s server, `ingress` (kagoya-vps) runs a k3s agent and the entry point.
# k3s uses tailscale0 as its only underlay. Checks, in the order they run:
#  1. the cluster forms over the tailnet; flannel backend and MTU; our own
#     CoreDNS runs one replica per node; the Headscale ACL still guards the
#     node ports, and neither the worker host nor a worker Pod reaches any
#     port of the ingress host through VXLAN either;
#  2. default-deny NetworkPolicies (built-in kube-router controller) with
#     explicit edges generated from one declaration; Services by name, without
#     caring which node a Pod is on; the source Pod IP is preserved; a denial
#     is the policy's REJECT, and the receiving side denies on its own;
#     a 2 MB cross-node transfer;
#  3. Caddy runs as a Pod on ingress (hostPort 80) and reaches only the
#     Services that have an edge from it;
#  6. a second scheduler (schedulerName, a dummy that binds to a fixed node)
#     places Pods the default scheduler leaves alone;
#  5. memory used by the k3s agent on ingress;
#  4. the entry point keeps serving when the k3s server stops, and when the
#     server's VM is gone.
# Lines starting with NETK3S- are the measurements for the report.
{ pkgs, lib, ... }:
let
  k3s = pkgs.k3s;
  w = import ./lib/net-k3s-workload.nix { inherit pkgs lib; };
  tokenFile = pkgs.writeText "k3s-token" "net-isolation-token";

  tls = pkgs.runCommand "headscale-test-tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
      -out cert.pem -keyout key.pem -subj '/CN=headscale' \
      -addext "subjectAltName=DNS:headscale"
    mkdir -p $out && cp cert.pem key.pem $out
  '';

  # Node-level rules only. Which service may talk to which is the NetworkPolicies'
  # job: Pod traffic crosses the tailnet inside VXLAN between node IPs, where the
  # ACL cannot see services. The worker gets no TCP port on ingress: the k3s
  # server reaches the agent's kubelet through the tunnel the agent opens
  # (egress-selector-mode "agent"). 9999/tcp is open in the node firewalls but
  # not here, to show that the ACL still bites.
  policy = pkgs.writeText "acl.hujson" (builtins.toJSON {
    tagOwners = { "tag:ingress" = [ ]; "tag:worker" = [ ]; };
    acls = [
      { action = "accept"; src = [ "tag:ingress" ]; dst = [ "tag:worker:6443" ]; }
      { action = "accept"; proto = "udp"; src = [ "tag:ingress" ]; dst = [ "tag:worker:8472" ]; }
      { action = "accept"; proto = "udp"; src = [ "tag:worker" ]; dst = [ "tag:ingress:8472" ]; }
    ];
  });

  # Sequential allocation; ingress enrolls first, as kagoya-vps did in production.
  ingressIP = "100.64.0.1";
  workerIP = "100.64.0.2";

  node = role: ip: { ... }: {
    virtualisation = {
      memorySize = if role == "server" then 2048 else 1536;
      diskSize = 4096;
    };
    environment.systemPackages = with pkgs; [ kubectl jq socat procps tcpdump ];
    environment.sessionVariables.KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";
    security.pki.certificateFiles = [ "${tls}/cert.pem" ];

    services.tailscale = {
      enable = true;
      openFirewall = true;
    };

    # Reachable from the test network only (eth1), never from tailscale0, cni0
    # or flannel.1: the target the isolation checks aim at.
    services.openssh = { enable = true; openFirewall = false; };

    services.k3s = {
      enable = true;
      package = k3s;
      inherit role tokenFile;
      images = [ w.image w.caddyImage w.corednsImage ];
      nodeIP = ip;
      extraFlags = [
        "--pause-image ${w.imageRef}"
        "--flannel-iface tailscale0"
      ] ++ lib.optionals (role == "server") [
        "--disable coredns" # ours: tests/lib/net-k3s-workload.nix
        "--disable traefik"
        "--disable servicelb"
        "--disable local-storage"
        "--disable metrics-server"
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

    # Keep dhcpcd off the interfaces k3s creates.
    networking.dhcpcd.denyInterfaces = [ "flannel*" "cni*" "veth*" ];

    # The host firewall (INPUT only). Pod traffic is forwarded and never meets
    # it: Pod to Pod, Service DNAT to a Pod, and hostPort (CNI portmap DNATs in
    # PREROUTING). What is left for INPUT from the Pod interfaces is
    #  - cni0: local Pods talking to the host itself. Only the server needs it,
    #    for Pods reaching the API server (the kubernetes Service DNATs to the
    #    server's own 6443);
    #  - flannel.1: Pods and hosts of the other nodes, with their source
    #    address inside VXLAN. Nothing needs it.
    # New connections from both are dropped before the per-interface and global
    # allow rules, so a port opened for everyone (e.g. sshd's openFirewall, or
    # 80/443) does not become reachable from Pods or from the other node's root
    # through VXLAN. Replies to connections the host opened (kubelet probes)
    # are not NEW and pass.
    networking.firewall = {
      enable = true;
      checkReversePath = "loose"; # as in hosts/common
      interfaces.tailscale0 = {
        allowedTCPPorts = [ 10250 9999 ] ++ lib.optionals (role == "server") [ 6443 ];
        allowedUDPPorts = [ 8472 ];
      };
      interfaces.eth1.allowedTCPPorts = [ 22 ];
      # ip46tables (the firewall's helper) applies each rule to IPv4 and IPv6:
      # both interfaces carry IPv6 link-local addresses, and a host may have
      # global IPv6 too. Each -I 1 lands above the previous one, so the
      # server's accept ends up first. (ICMPv6 neighbour discovery is not
      # tracked by conntrack, so it is never NEW and still works.)
      extraCommands = ''
        ip46tables -I nixos-fw 1 -i flannel.1 -m conntrack --ctstate NEW -j nixos-fw-log-refuse
        ip46tables -I nixos-fw 1 -i cni0 -m conntrack --ctstate NEW -j nixos-fw-log-refuse
      '' + lib.optionalString (role == "server") ''
        ip46tables -I nixos-fw 1 -i cni0 -p tcp --dport 6443 -m conntrack --ctstate NEW -j nixos-fw-accept
      '';
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "net-isolation";

  nodes = {
    headscale = {
      virtualisation.memorySize = 512; # keep the host footprint small
      services.headscale = {
        enable = true;
        port = 8080;
        settings = {
          server_url = "https://headscale";
          prefixes.v4 = "100.64.0.0/10";
          prefixes.allocation = "sequential";
          derp = {
            server = {
              enabled = true;
              region_id = 999;
              stun_listen_addr = "0.0.0.0:3478";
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
        virtualHosts.headscale = {
          addSSL = true;
          sslCertificate = "${tls}/cert.pem";
          sslCertificateKey = "${tls}/key.pem";
          locations."/" = {
            proxyPass = "http://127.0.0.1:8080";
            proxyWebsockets = true;
          };
        };
      };
      networking.firewall = {
        allowedTCPPorts = [ 80 443 ];
        allowedUDPPorts = [ 3478 ];
      };
      # Also the outside client of the entry point.
      environment.systemPackages = [ pkgs.headscale pkgs.jq pkgs.curl ];
    };

    ingress = node "agent" ingressIP;

    worker = { pkgs, ... }: {
      imports = [ (node "server" workerIP) ];
      # Stand-in for a scheduler plugin: binds every Pending Pod that asks for
      # schedulerName "dummy-scheduler" to one fixed node, through the Binding API.
      systemd.services.dummy-scheduler = {
        path = [ pkgs.kubectl pkgs.coreutils ];
        environment = {
          KUBECONFIG = "/etc/rancher/k3s/k3s.yaml";
          TARGET = "ingress";
        };
        script = ''
          while true; do
            kubectl get pods -A \
              --field-selector=spec.schedulerName=dummy-scheduler,spec.nodeName= \
              -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name}{"\n"}{end}' |
            while read -r ns name; do
              [ -n "$name" ] || continue
              echo "binding $ns/$name to $TARGET"
              printf '{"apiVersion":"v1","kind":"Binding","metadata":{"name":"%s"},"target":{"apiVersion":"v1","kind":"Node","name":"%s"}}' \
                "$name" "$TARGET" |
                kubectl create --raw "/api/v1/namespaces/$ns/pods/$name/binding" -f - || true
            done
            sleep 1
          done
        '';
      };
    };
  };

  testScript = ''
    import time

    start_all()
    headscale.wait_for_unit("headscale")
    headscale.wait_for_open_port(443)

    def enroll(m, ip, tag):
        # The CLI talks to the daemon's socket, which can lag the unit on a slow host.
        # Reusable: tailscaled retries a register request whose connection broke
        # after Headscale had already consumed a one-time key ("authkey already used").
        key = headscale.wait_until_succeeds(
            f"headscale preauthkeys create --reusable --tags {tag} --expiration 10m -o json | jq -er .key", timeout=300).strip()
        m.wait_for_unit("tailscaled")
        m.succeed(f"tailscale up --login-server=https://headscale --auth-key={key} "
                  f"--hostname={m.name} --accept-dns=false --netfilter-mode=off --timeout=60s")
        t.assertEqual(m.succeed("tailscale ip -4").strip(), ip)

    def kubectl(cmd):
        return worker.succeed(f"kubectl {cmd}")

    def pod(app, ns="apps"):
        return kubectl(f"-n {ns} get po -l app={app} -o jsonpath='{{.items[0].metadata.name}}'").strip()

    def pod_ip(app, ns="apps"):
        return kubectl(f"-n {ns} get po -l app={app} -o jsonpath='{{.items[0].status.podIP}}'").strip()

    def connect(src, dst, port=8000, ns="apps"):
        # (exit status, stdout and stderr). Pods have no stdin, so socat sends EOF at once.
        return worker.execute(
            f"kubectl -n {ns} exec {pod(src, ns)} -- socat -T5 TCP:{dst}:{port},connect-timeout=3 - 2>&1")

    def allowed(src, dst, port=8000, ns="apps"):
        status, out = connect(src, dst, port, ns)
        t.assertEqual(status, 0, f"{src} -> {dst}:{port} should pass: {out}")
        return out.strip().splitlines()[-1]

    def denied(src, dst, port=8000):
        # Only a denial by the policy counts: the name resolves, and the
        # connection is refused (kube-router REJECTs), not failing for some
        # other reason such as DNS or a missing Pod.
        if not dst[0].isdigit():
            kubectl(f"-n apps exec {pod(src)} -- getent hosts {dst}")
        status, out = connect(src, dst, port)
        t.assertNotEqual(status, 0, f"{src} -> {dst}:{port} should be denied: {out}")
        t.assertIn("Connection refused", out, f"{src} -> {dst}:{port} failed, but not by the policy")

    def blocked(m, cmd, what):
        # A host-level block: the packet is dropped (no answer at all), not
        # refused by a closed port. Each target is shown open by a control.
        status, out = m.execute(f"{cmd} 2>&1")
        print(f"NETK3S-HOSTPORT {what}: status={status} {out.strip().splitlines()[-1:]}")
        t.assertNotEqual(status, 0, f"{what} should be blocked: {out}")
        # socat reports its own connect-timeout as "Operation now in progress".
        t.assertRegex(out, "timed out|Operation now in progress", f"{what} must be dropped: {out}")
        t.assertNotIn("Connection refused", out)

    def unreachable(m, cmd, what):
        # No connection, whatever the reason (no IPv6 route, no neighbour,
        # dropped), as long as no listener answered.
        status, out = m.execute(f"{cmd} 2>&1")
        print(f"NETK3S-HOSTPORT6 {what}: status={status} {out.strip().splitlines()[-1:]}")
        t.assertNotEqual(status, 0, f"{what} should not connect: {out}")
        t.assertNotIn("Connection refused", out)
        t.assertNotIn("open", out)

    def get(host):
        # ("000", "") when curl gets no HTTP answer at all.
        status, code = headscale.execute(
            f"curl -s -o /tmp/body -w '%{{http_code}}' --max-time 20 -H 'Host: {host}' http://ingress/")
        body = headscale.execute("cat /tmp/body")[1].strip() if status == 0 else ""
        return (code.strip() if status == 0 else "000"), body

    def ingress_mem(label):
        cur = ingress.succeed("systemctl show k3s -p MemoryCurrent --value").strip()
        cur = int(cur) if cur.isdigit() else 0
        pods = ingress.succeed("cat /sys/fs/cgroup/kubepods.slice/memory.current 2>/dev/null || echo 0").strip()
        rss = ingress.succeed("ps -eo rss=,comm= | awk '$2 ~ /^(k3s|containerd)/ {s[$2]+=$1} END {for (k in s) printf \"%s=%dMiB \", k, s[k]/1024}'").strip()
        used = ingress.succeed("free -m | awk '/^Mem:/ {print $3}'").strip()
        print(f"NETK3S-MEM {label}: k3s.service={cur // 1048576}MiB kubepods={int(pods) // 1048576}MiB rss[{rss}] free-used={used}MiB")

    with subtest("(1) nodes join the tailnet; k3s forms over tailscale0 only"):
        enroll(ingress, "${ingressIP}", "tag:ingress")
        enroll(worker, "${workerIP}", "tag:worker")
        ingress.wait_until_succeeds("tailscale ping -c 1 ${workerIP}", timeout=60)
        ingress_mem("before k3s")

        worker.succeed("systemctl start k3s")
        worker.wait_until_succeeds("kubectl get node worker", timeout=900)
        ingress.succeed("systemctl start k3s")
        worker.wait_until_succeeds(
            "[ $(kubectl get nodes -o json | jq '[.items[] | select(.status.conditions[] | select(.type==\"Ready\" and .status==\"True\"))] | length') -eq 2 ]",
            timeout=900,
        )
        ips = kubectl("get nodes -o jsonpath='{.items[*].status.addresses[?(@.type==\"InternalIP\")].address}'").split()
        t.assertEqual(sorted(ips), sorted(["${ingressIP}", "${workerIP}"]))
        # flannel writes its annotations a little after the node turns Ready.
        backend = worker.wait_until_succeeds(
            "kubectl get node ingress -o jsonpath='{.metadata.annotations.flannel\\.alpha\\.coreos\\.com/backend-type}' | grep .",
            timeout=300).strip()
        public_ip = kubectl("get node ingress -o jsonpath='{.metadata.annotations.flannel\\.alpha\\.coreos\\.com/public-ip}'").strip()
        ts_mtu = ingress.succeed("cat /sys/class/net/tailscale0/mtu").strip()
        fl_mtu = ingress.wait_until_succeeds("cat /sys/class/net/flannel.1/mtu", timeout=120).strip()
        print(f"NETK3S-FLANNEL backend={backend} public-ip={public_ip} tailscale0-mtu={ts_mtu} flannel.1-mtu={fl_mtu}")
        t.assertEqual(backend, "vxlan")
        t.assertEqual(public_ip, "${ingressIP}")
        t.assertEqual(ts_mtu, "1280")
        t.assertEqual(fl_mtu, "1230")
        # Our CoreDNS (${w.corednsVersion}): one replica on each node.
        worker.wait_until_succeeds(
            "[ \"$(kubectl -n kube-system get deploy coredns -o jsonpath='{.status.readyReplicas}')\" = 2 ]", timeout=900)
        dns_nodes = kubectl("-n kube-system get po -l k8s-app=kube-dns -o jsonpath='{.items[*].spec.nodeName}'").split()
        print(f"NETK3S-COREDNS ${w.corednsVersion} on {dns_nodes}")
        t.assertEqual(sorted(dns_nodes), ["ingress", "worker"])

    with subtest("(1) the Headscale ACL still guards node ports"):
        # On every address; the node firewall opens 9999 on tailscale0.
        ingress.succeed("systemd-run --unit=probe9999 socat TCP4-LISTEN:9999,fork,reuseaddr SYSTEM:'echo open'")
        ingress.wait_for_open_port(9999, addr="${ingressIP}")
        ingress.wait_for_unit("sshd")
        # Controls: sshd answers on the test network, and 9999 from the host itself.
        headscale.succeed("timeout 5 bash -c 'exec 3<>/dev/tcp/ingress/22; head -c 7 <&3' | grep -q SSH-2.0")
        ingress.succeed("timeout 5 bash -c '</dev/tcp/${ingressIP}/9999'")
        for port in [9999, 22, 10250]:
            blocked(worker, f"socat -T3 TCP:${ingressIP}:{port},connect-timeout=3 -", f"worker host -> ${ingressIP}:{port}")

    with subtest("(2) workloads come up; without policies every path is open"):
        worker.wait_until_succeeds("kubectl get serviceaccount default", timeout=120)
        kubectl("apply -f ${w.workloads}")
        kubectl("-n apps wait --for=condition=Available deploy --all --timeout=900s")
        for app, where in [("web-a", "ingress"), ("api-b", "worker"), ("db-c", "ingress"), ("other-d", "worker"), ("caddy", "ingress")]:
            got = kubectl(f"-n apps get po -l app={app} -o jsonpath='{{.items[0].spec.nodeName}}'").strip()
            t.assertEqual(got, where, app)
        mtu = kubectl(f"-n apps exec {pod('web-a')} -- cat /sys/class/net/eth0/mtu").strip()
        print(f"NETK3S-FLANNEL pod eth0 mtu={mtu}")
        t.assertEqual(mtu, "1230")
        # Cluster DNS must answer in every Pod before anything is judged.
        for app in ["web-a", "api-b", "db-c", "other-d"]:
            for name in ["web-a", "api-b", "db-c", "other-d"]:
                worker.wait_until_succeeds(f"kubectl -n apps exec {pod(app)} -- getent hosts {name}", timeout=300)
        # Controls for the denials below: the same paths work before the policies.
        allowed("other-d", "db-c")
        allowed("web-a", "db-c")
        allowed("db-c", "api-b")
        allowed("api-b", "web-a")
        for host in ["a.test", "a-ip.test", "b.test", "c.test", "d.test"]:
            headscale.wait_until_succeeds(
                f"curl -sf -o /dev/null --max-time 10 -H 'Host: {host}' http://ingress/", timeout=300)
        print("NETK3S-CADDY before policies: all five hosts 200")

    with subtest("(1) no port of the ingress host is reachable from the worker through VXLAN"):
        # Pods and the host of the worker can send to ingress's flannel.1 and
        # cni0 addresses inside VXLAN, where the ACL sees only 8472/udp.
        fl_ip = ingress.succeed("ip -4 -o addr show flannel.1 | awk '{print $4}' | cut -d/ -f1").strip()
        cni_ip = ingress.succeed("ip -4 -o addr show cni0 | awk '{print $4}' | cut -d/ -f1").strip()
        print(f"NETK3S-HOSTPORT ingress flannel.1={fl_ip} cni0={cni_ip}")
        targets = [(a, p) for a in ["${ingressIP}", fl_ip, cni_ip] for p in [9999, 22, 10250]]
        # Controls: every target is open from the ingress host itself, and the
        # policy-free probe namespace reaches a Pod on ingress across nodes.
        for addr, port in targets:
            ingress.succeed(f"timeout 5 bash -c '</dev/tcp/{addr}/{port}'")
        allowed("probe-w", pod_ip("probe-i", "probe"), ns="probe")
        for addr, port in targets:
            blocked(worker, f"socat -T3 TCP:{addr}:{port},connect-timeout=3 -", f"worker host -> {addr}:{port}")
            blocked(worker, f"kubectl -n probe exec {pod('probe-w', 'probe')} -- socat -T3 TCP:{addr}:{port},connect-timeout=3 -",
                    f"worker Pod -> {addr}:{port}")

    with subtest("(1) ... and none over IPv6 either"):
        # IPv6 is on (as on the production VPS, which has a global address).
        t.assertEqual(ingress.succeed("cat /proc/sys/net/ipv6/conf/all/disable_ipv6").strip(), "0")
        # cni0, flannel.1 and the Pods' eth0 have MTU 1230 (tailscale0's 1280
        # minus VXLAN), below IPv6's minimum of 1280, so the kernel does not
        # attach IPv6 to them at all: no address, and IPv6 arriving on them is
        # dropped before the firewall. The ip6tables rules stay as the second
        # line in case that ever changes (a larger MTU, or a dual-stack CIDR).
        def v6_state(m, iface, ns=None):
            run = (lambda c: worker.execute(f"kubectl -n probe exec {ns} -- {c}")) if ns else m.execute
            attached = run(f"test -d /proc/sys/net/ipv6/conf/{iface}")[0] == 0
            mtu = run(f"cat /sys/class/net/{iface}/mtu")[1].strip()
            inet6 = run("cat /proc/net/if_inet6")[1].splitlines()
            addrs = "; ".join(l.split()[0] for l in inet6 if l.split()[-1:] == [iface])
            where = ns or m.name
            print(f"NETK3S-HOSTPORT6 {where} {iface}: mtu={mtu} ipv6-attached={attached} addresses={addrs!r}")
            return attached, mtu, addrs
        pod_ifaces = [(m, i, None) for m in [ingress, worker] for i in ["cni0", "flannel.1"]]
        pod_ifaces += [(worker, "eth0", pod("probe-w", "probe")), (worker, "eth0", pod("probe-i", "probe"))]
        for m, iface, ns in pod_ifaces:
            attached, mtu, addrs = v6_state(m, iface, ns)
            t.assertEqual(addrs, "", f"{ns or m.name} {iface} has an IPv6 address; extend this test to probe it")
            if attached:
                t.fail(f"IPv6 is attached to {ns or m.name} {iface}; extend this test to probe it")
            t.assertLess(int(mtu), 1280)

        # The same rules are in ip6tables on both nodes.
        for m in [ingress, worker]:
            rules = m.succeed("ip6tables -w -S nixos-fw")
            for iface in ["flannel.1", "cni0"]:
                t.assertIn(f"-i {iface} -m conntrack --ctstate NEW -j nixos-fw-log-refuse", rules, m.name)

        ingress.succeed("systemd-run --unit=probe9999v6 socat TCP6-LISTEN:9999,ipv6only=1,fork,reuseaddr SYSTEM:'echo open'")
        ingress.wait_until_succeeds("ss -6 -ltn | grep -q ':9999 '")
        # Every IPv6 address of ingress except lo, the Pod veths and eth0 (the
        # test driver's own QEMU user network, absent in production).
        lines = ingress.succeed("ip -6 -o addr show | awk '$2 != \"lo\" && $2 != \"eth0\" && $2 !~ /^veth/ {print $2, $4}'").strip().splitlines()
        targets6 = [(i, a.split("/")[0]) for i, a in (l.split() for l in lines)]
        print(f"NETK3S-HOSTPORT6 ingress IPv6 addresses: {targets6}")
        t.assertTrue(targets6, "ingress has IPv6 addresses to test")

        def sock(addr, zone, port):
            scoped = f"{addr}%{zone}" if zone else addr
            return f"socat -T3 TCP6:[{scoped}]:{port},connect-timeout=3 -"

        checks = []
        for iface, addr in targets6:
            ll = addr.startswith("fe80:")
            # eth1 is the test network (the internet in production), where sshd is open on purpose.
            ports = [9999, 10250] if iface == "eth1" else [9999, 22, 10250]
            for port in ports:
                # Control: open from the ingress host itself.
                status, out = ingress.execute(f"{sock(addr, iface if ll else None, port)} </dev/null 2>&1")
                if status != 0:
                    t.assertEqual(port, 10250, f"{iface} [{addr}]:{port} must be open locally: {out}")
                    print(f"NETK3S-HOSTPORT6 {iface} [{addr}]:{port} not listening on IPv6; skipped")
                    continue
                checks.append((iface, addr, ll, port))
        t.assertTrue(checks)

        # The worker host: global addresses by its own routing (tailnet or the
        # test network), link-local ones on the shared link. A tailnet
        # link-local address is not routed between peers, so it is only
        # required to stay closed.
        for iface, addr, ll, port in checks:
            what = f"worker host -> {iface} [{addr}]:{port}"
            if ll and iface == "eth1":
                blocked(worker, sock(addr, "eth1", port), what)
            elif ll:
                unreachable(worker, sock(addr, iface, port), what)
            else:
                blocked(worker, sock(addr, None, port), what)
        # A worker Pod.
        probe_w = pod("probe-w", "probe")
        for iface, addr, ll, port in checks:
            unreachable(worker, f"kubectl -n probe exec {probe_w} -- {sock(addr, 'eth0' if ll else None, port)}",
                        f"worker Pod -> {iface} [{addr}]:{port}")

    with subtest("(2) default deny, explicit edges only, Services by name"):
        kubectl("apply -f ${w.policies}")
        # Wait until the controller has programmed the default deny on both nodes.
        worker.wait_until_fails(f"kubectl -n apps exec {pod('other-d')} -- socat -T3 TCP:db-c:8000,connect-timeout=2 -", timeout=120)
        worker.wait_until_fails(f"kubectl -n apps exec {pod('web-a')} -- socat -T3 TCP:db-c:8000,connect-timeout=2 -", timeout=120)

        a_ip, b_ip, db_c_ip = pod_ip("web-a"), pod_ip("api-b"), pod_ip("db-c")
        # ingress -> worker by Service name; the server sees the client Pod's own address.
        line = allowed("web-a", "api-b")
        print(f"NETK3S-EDGE web-a -> api-b: {line}")
        t.assertEqual(line.split()[1:], ["worker", "from", a_ip])
        # worker -> ingress, a service-level edge (no node-level ban any more).
        line = allowed("api-b", "db-c")
        print(f"NETK3S-EDGE api-b -> db-c: {line}")
        t.assertEqual(line.split()[1:], ["ingress", "from", b_ip])
        # Full name works the same.
        allowed("web-a", "api-b.apps.svc.cluster.local")
        # 2 MB through VXLAN over WireGuard (MTU).
        size = kubectl(f"-n apps exec {pod('web-a')} -- bash -c 'socat -T10 -u TCP:api-b:8001 - | wc -c'").strip()
        t.assertEqual(size, "2000000")

        denied("other-d", "api-b")   # same node (worker), no edge
        denied("other-d", "db-c")    # worker -> ingress, no edge
        denied("web-a", "db-c")      # same node (ingress), no edge
        denied("db-c", "web-a")      # reverse of nothing
        denied("api-b", "web-a")     # reverse of an edge is not an edge
        denied("db-c", "api-b")      # reverse of an edge, cross node
        denied("api-b", "db-c", 8001)  # edge covers 8000 only
        # Names still resolve (cluster DNS is not the access control).
        kubectl(f"-n apps exec {pod('other-d')} -- getent hosts api-b.apps.svc.cluster.local")

        # The receiving side denies on its own: let other-d send anywhere, and
        # api-b's ingress policy still refuses it.
        worker.succeed("kubectl apply -f - <<'EOF'\n"
                       '{"apiVersion":"networking.k8s.io/v1","kind":"NetworkPolicy",'
                       '"metadata":{"name":"tmp-other-d-egress-any","namespace":"apps"},'
                       '"spec":{"podSelector":{"matchLabels":{"app":"other-d"}},"policyTypes":["Egress"],"egress":[{}]}}\n'
                       "EOF")
        # Control: the new egress is in effect (a policy-free Pod on ingress answers).
        probe_i_ip = pod_ip("probe-i", "probe")
        worker.wait_until_succeeds(
            f"kubectl -n apps exec {pod('other-d')} -- socat -T3 TCP:{probe_i_ip}:8000,connect-timeout=2 -", timeout=120)
        denied("other-d", "api-b")   # same node
        denied("other-d", "db-c")    # cross node
        kubectl("-n apps delete networkpolicy tmp-other-d-egress-any")

    with subtest("(3) Caddy on ingress publishes only what it has an edge to"):
        code, body = get("a.test")
        t.assertEqual(code, "200", body)
        t.assertEqual(body.split()[1:3], ["ingress", "from"], body)
        code, body = get("a-ip.test")
        t.assertEqual(code, "200", body)
        code, body = get("b.test")
        t.assertEqual(code, "200", body)
        t.assertEqual(body.split()[1:], ["worker", "from", pod_ip("caddy")], body)
        for host in ["c.test", "d.test"]:
            code, body = get(host)
            print(f"NETK3S-CADDY {host}: {code}")
            t.assertEqual(code, "502", f"{host} must stay private: {body}")

    with subtest("(6) a second scheduler places Pods by schedulerName"):
        kubectl("apply -f ${w.placed}")
        time.sleep(10)
        pending = kubectl("-n apps get po -l app=placed -o jsonpath='{range .items[*]}{.status.phase}/{.spec.nodeName}{\" \"}{end}'").split()
        t.assertEqual(pending, ["Pending/", "Pending/"], "the default scheduler must leave them alone")
        worker.succeed("systemctl start dummy-scheduler")
        kubectl("-n apps wait --for=condition=Available deploy/placed --timeout=180s")
        nodes = kubectl("-n apps get po -l app=placed -o jsonpath='{.items[*].spec.nodeName}'").split()
        t.assertEqual(nodes, ["ingress", "ingress"])
        events = kubectl("-n apps get events --field-selector reason=Scheduled -o jsonpath='{range .items[*]}{.source.component}{\" \"}{end}'")
        print(f"NETK3S-SCHED placed on {nodes}; Scheduled events from: {events}")

    with subtest("(5) memory of the k3s agent on ingress"):
        time.sleep(30)
        ingress_mem("steady (agent + caddy, web-a, db-c, 2x placed)")
        print("NETK3S-MEM pods on ingress: " + kubectl("get po -A --field-selector spec.nodeName=ingress -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} {end}'"))

    with subtest("(4a) the entry point keeps serving while the k3s server is stopped"):
        worker.succeed("systemctl stop k3s")
        time.sleep(45)
        results = {h: get(h)[0] for h in ["a.test", "a-ip.test", "b.test"]}
        print(f"NETK3S-SERVER-STOPPED {results}")
        t.assertEqual(results["a.test"], "200")
        t.assertEqual(results["a-ip.test"], "200")
        ingress.succeed("k3s crictl ps --name caddy -q | grep -q .")

    with subtest("(4b) ... and when the server's VM is gone"):
        worker.crash()
        time.sleep(45)
        results = {h: get(h)[0] for h in ["a.test", "a-ip.test", "b.test"]}
        print(f"NETK3S-SERVER-GONE {results}")
        # Names still resolve on ingress: its own CoreDNS replica answers from
        # what it last synced. b.test's upstream is on the dead node.
        t.assertEqual(results["a.test"], "200")
        t.assertEqual(results["a-ip.test"], "200")
        t.assertEqual(results["b.test"], "502")
        running = ingress.succeed("k3s crictl ps -q | wc -l").strip()
        print(f"NETK3S-SERVER-GONE containers still running on ingress: {running}")
        # Policies stay enforced on the agent without the server: web-a still
        # cannot open db-c (Pod IP, so DNS plays no part).
        sandboxes = ingress.succeed("k3s crictl pods --label app=web-a --state ready -q").split()
        t.assertEqual(len(sandboxes), 1, sandboxes)
        containers = ingress.succeed(f"k3s crictl ps --pod {sandboxes[0]} -q").split()
        t.assertEqual(len(containers), 1, containers)
        web_a = containers[0]
        ingress.succeed(f"k3s crictl exec {web_a} socat -V")  # control: exec works
        status, out = ingress.execute(f"k3s crictl exec {web_a} socat -T3 TCP:{db_c_ip}:8000,connect-timeout=3 - 2>&1")
        print(f"NETK3S-SERVER-GONE web-a -> db-c: status={status} {out.strip().splitlines()[-1:]}")
        t.assertNotEqual(status, 0)
        t.assertIn("Connection refused", out)
  '';
}
