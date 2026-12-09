# Network isolation, stage 0 of the k3s migration (QEMU VMs; needs KVM).
#
#   nix build .#checks.x86_64-linux.net-isolation -L
#
# Two nodes on a Headscale tailnet, shaped like production: `worker` (home-desktop)
# runs the k3s server, `ingress` (kagoya-vps) runs a k3s agent and the entry point.
# k3s uses tailscale0 as its only underlay. Checks, in order:
#  1. the cluster forms over the tailnet; flannel backend and MTU; a 2 MB
#     cross-node transfer; the Headscale ACL still guards the node ports;
#  2. default-deny NetworkPolicies (built-in kube-router controller) with
#     explicit edges generated from one declaration; Services by name, without
#     caring which node a Pod is on; the source Pod IP is preserved;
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
        "--disable traefik"
        "--disable servicelb"
        "--disable local-storage"
        "--disable metrics-server"
        "--write-kubeconfig-mode 0600"
        "--tls-san ${ip}"
      ];
    } // lib.optionalAttrs (role == "agent") {
      serverAddr = "https://${workerIP}:6443";
    };
    # Started by the test once the node is on the tailnet.
    systemd.services.k3s.wantedBy = lib.mkForce [ ];

    # Keep dhcpcd off the interfaces k3s creates.
    networking.dhcpcd.denyInterfaces = [ "flannel*" "cni*" "veth*" ];

    networking.firewall = {
      enable = true;
      checkReversePath = "loose"; # as in hosts/common
      interfaces.tailscale0 = {
        allowedTCPPorts = [ 10250 9999 ] ++ lib.optionals (role == "server") [ 6443 ];
        allowedUDPPorts = [ 8472 ];
      };
      trustedInterfaces = [ "cni0" "flannel.1" ];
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
        key = headscale.wait_until_succeeds(
            f"headscale preauthkeys create --tags {tag} --expiration 10m -o json | jq -er .key", timeout=300).strip()
        m.wait_for_unit("tailscaled")
        m.succeed(f"tailscale up --login-server=https://headscale --auth-key={key} "
                  f"--hostname={m.name} --accept-dns=false --netfilter-mode=off --timeout=60s")
        t.assertEqual(m.succeed("tailscale ip -4").strip(), ip)

    def kubectl(cmd):
        return worker.succeed(f"kubectl {cmd}")

    def pod(app):
        return kubectl(f"-n apps get po -l app={app} -o jsonpath='{{.items[0].metadata.name}}'").strip()

    def pod_ip(app):
        return kubectl(f"-n apps get po -l app={app} -o jsonpath='{{.items[0].status.podIP}}'").strip()

    def probe(src, dst, port=8000):
        # Returns (exit status, output). Pods have no stdin, so socat sends EOF at once.
        return worker.execute(f"kubectl -n apps exec {pod(src)} -- socat -T5 TCP:{dst}:{port},connect-timeout=3 -")

    def allowed(src, dst, port=8000):
        status, out = probe(src, dst, port)
        t.assertEqual(status, 0, f"{src} -> {dst}:{port} should pass: {out}")
        return out.strip().splitlines()[-1]

    def denied(src, dst, port=8000):
        status, out = probe(src, dst, port)
        t.assertNotEqual(status, 0, f"{src} -> {dst}:{port} should be dropped: {out}")

    def get(host, ok=True):
        cmd = f"curl -s -o /tmp/body -w '%{{http_code}}' --max-time 20 -H 'Host: {host}' http://ingress/"
        code = headscale.succeed(cmd).strip()
        body = headscale.succeed("cat /tmp/body").strip()
        return code, body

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
        kubectl("wait --for=condition=Available -n kube-system deploy/coredns --timeout=900s")
        print("NETK3S-COREDNS on " + kubectl("-n kube-system get po -l k8s-app=kube-dns -o jsonpath='{.items[*].spec.nodeName}'"))

    with subtest("(1) the Headscale ACL still guards node ports"):
        ingress.succeed("systemd-run --unit=probe9999 socat TCP4-LISTEN:9999,bind=${ingressIP},fork SYSTEM:'echo open'")
        ingress.wait_for_open_port(9999, addr="${ingressIP}")
        worker.fail("socat -T3 TCP:${ingressIP}:9999,connect-timeout=3 -")
        worker.fail("socat -T3 TCP:${ingressIP}:22,connect-timeout=3 -")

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
        # Control for the denials below: the same paths work before the policies.
        allowed("other-d", "db-c")
        allowed("web-a", "db-c")

    with subtest("(2) default deny, explicit edges only, Services by name"):
        kubectl("apply -f ${w.policies}")
        # Wait until the controller has programmed the default deny on both nodes.
        worker.wait_until_fails(f"kubectl -n apps exec {pod('other-d')} -- socat -T3 TCP:db-c:8000,connect-timeout=2 -", timeout=120)
        worker.wait_until_fails(f"kubectl -n apps exec {pod('web-a')} -- socat -T3 TCP:db-c:8000,connect-timeout=2 -", timeout=120)

        a_ip, b_ip, db_c_ip = pod_ip("web-a"), pod_ip("api-b"), pod_ip("db-c")
        # ingress -> worker by Service name; the server sees the client Pod's own address.
        line = allowed("web-a", "api-b")
        print(f"NETK3S-EDGE web-a -> api-b: {line}")
        t.assertIn(" worker from " + a_ip, line)
        # worker -> ingress, a service-level edge (no node-level ban any more).
        line = allowed("api-b", "db-c")
        print(f"NETK3S-EDGE api-b -> db-c: {line}")
        t.assertIn(" ingress from " + b_ip, line)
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

    with subtest("(3) Caddy on ingress publishes only what it has an edge to"):
        code, body = get("a.test")
        t.assertEqual(code, "200", body)
        t.assertIn(" ingress from ", body)
        code, body = get("a-ip.test")
        t.assertEqual(code, "200", body)
        code, body = get("b.test")
        t.assertEqual(code, "200", body)
        t.assertIn(" worker from " + pod_ip("caddy"), body)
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
        # Without cluster DNS (CoreDNS ran on the server), only the fixed ClusterIP
        # is guaranteed; see the report.
        t.assertEqual(results["a-ip.test"], "200")
        running = ingress.succeed("k3s crictl ps -q | wc -l").strip()
        print(f"NETK3S-SERVER-GONE containers still running on ingress: {running}")
        # Policies stay enforced on the agent without the server: web-a still
        # cannot open db-c (Pod IP, so DNS plays no part).
        sandbox = ingress.succeed("k3s crictl pods --label app=web-a -q").strip()
        web_a = ingress.succeed(f"k3s crictl ps --pod {sandbox} -q").strip()
        ingress.fail(f"k3s crictl exec {web_a} socat -T3 TCP:{db_c_ip}:8000,connect-timeout=3 -")
  '';
}
