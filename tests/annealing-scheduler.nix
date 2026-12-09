# annealing-scheduler on the k3s test cluster of tests/net-isolation.nix
# (QEMU VMs; needs KVM).
#
#   nix build .#checks.x86_64-linux.annealing-scheduler -L
#
# Same three VMs and the same k3s over the Headscale tailnet as net-isolation
# (worker = k3s server / home-desktop, ingress = k3s agent / kagoya-vps), without
# the Caddy and NetworkPolicy parts. The scheduler from scheduler/ runs on worker
# as a systemd unit in place of the dummy scheduler. Checks, in order:
#  a. RBAC: the service account may list nodes and pods and create bindings
#     and events, and nothing else we probe;
#  b. Pods with schedulerName annealing-scheduler stay Pending without it;
#  c. a dry run through `kubectl proxy`: it reads node allocatable and the
#     requests of running Pods from the cluster (compared with the API), plans
#     the whole batch, and binds nothing;
#  d. the real run with the service-account token: the batch is solved as one
#     QUBO and bound; memory and CPU requests per node stay within allocatable,
#     and the capacity limits are what splits the latency-sensitive Pods; a Pod
#     too big for any node stays Pending with a FailedScheduling event;
#  e. the 30 s loop: a later batch is picked up at the next tick, and the
#     records (one JSON per batch with a pending Pod) are 30 s apart;
#  f. the records hold the QUBO and the SA result; they are copied to the
#     test output (annealing-records/).
# Lines starting with ANNEAL- are the measurements for the report.
{ pkgs, lib, ... }:
let
  k3s = pkgs.k3s;
  w = import ./lib/net-k3s-workload.nix { inherit pkgs lib; };
  tokenFile = pkgs.writeText "k3s-token" "annealing-scheduler-token";

  scheduler = pkgs.buildGoModule {
    pname = "annealing-scheduler";
    version = "0.1.0";
    src = lib.fileset.toSource {
      root = ../scheduler;
      fileset = lib.fileset.unions [ ../scheduler/go.mod ../scheduler/cmd ../scheduler/internal ];
    };
    vendorHash = null; # standard library only
    subPackages = [ "cmd/annealing-scheduler" ];
    # Unit tests run in the build; -short keeps the SA comparison small.
    checkFlags = [ "-short" ];
    env.CGO_ENABLED = "0";
  };

  rbac = ../scheduler/deploy/rbac.yaml;

  toYAML = docs: lib.concatMapStringsSep "\n---\n" builtins.toJSON docs;

  pod = { name, batch, cpu, mem, latency ? "low", talksTo ? null, fits ? "yes" }: {
    apiVersion = "v1";
    kind = "Pod";
    metadata = {
      inherit name;
      namespace = "sched";
      labels = { app = name; inherit batch fits; };
      annotations = { "scheduling.oriom.dev/latency" = latency; }
        // lib.optionalAttrs (talksTo != null) { "scheduling.oriom.dev/talks-to" = talksTo; };
    };
    spec = {
      schedulerName = "annealing-scheduler";
      containers = [{
        name = "app";
        image = w.imageRef; # its entrypoint sleeps
        imagePullPolicy = "Never";
        resources = {
          requests = { cpu = cpu; memory = mem; };
          limits.memory = mem;
        };
      }];
    };
  };

  # Each VM has 1 vCPU. With 200m CPU units, ingress has 5 free units and worker
  # about 4 (CoreDNS asks for 100m). Three 300m web Pods (2 units each) want
  # ingress (latency high) but only two fit there by CPU; two 700Mi caches also
  # want ingress, but only one fits in its memory (~1.4 GiB allocatable).
  # `huge` fits on no node.
  batch1 = pkgs.writeText "batch1.yaml" (toYAML ([
    { apiVersion = "v1"; kind = "Namespace"; metadata.name = "sched"; }
    (pod { name = "web-1"; batch = "1"; cpu = "300m"; mem = "64Mi"; latency = "high"; talksTo = "cache-1=2"; })
    (pod { name = "web-2"; batch = "1"; cpu = "300m"; mem = "64Mi"; latency = "high"; })
    (pod { name = "web-3"; batch = "1"; cpu = "300m"; mem = "64Mi"; latency = "high"; })
    (pod { name = "cache-1"; batch = "1"; cpu = "100m"; mem = "700Mi"; latency = "high"; })
    (pod { name = "cache-2"; batch = "1"; cpu = "100m"; mem = "700Mi"; latency = "high"; })
    (pod { name = "huge"; batch = "1"; cpu = "100m"; mem = "4Gi"; fits = "no"; })
  ]));
  batch2 = pkgs.writeText "batch2.yaml" (toYAML [
    (pod { name = "late-1"; batch = "2"; cpu = "50m"; mem = "32Mi"; })
    (pod { name = "late-2"; batch = "2"; cpu = "50m"; mem = "32Mi"; talksTo = "late-1=1"; })
  ]);

  tls = pkgs.runCommand "headscale-test-tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
      -out cert.pem -keyout key.pem -subj '/CN=headscale' \
      -addext "subjectAltName=DNS:headscale"
    mkdir -p $out && cp cert.pem key.pem $out
  '';

  # As in net-isolation.
  policy = pkgs.writeText "acl.hujson" (builtins.toJSON {
    tagOwners = { "tag:ingress" = [ ]; "tag:worker" = [ ]; };
    acls = [
      { action = "accept"; src = [ "tag:ingress" ]; dst = [ "tag:worker:6443" ]; }
      { action = "accept"; proto = "udp"; src = [ "tag:ingress" ]; dst = [ "tag:worker:8472" ]; }
      { action = "accept"; proto = "udp"; src = [ "tag:worker" ]; dst = [ "tag:ingress:8472" ]; }
    ];
  });

  ingressIP = "100.64.0.1";
  workerIP = "100.64.0.2";

  node = role: ip: { ... }: {
    virtualisation = {
      memorySize = if role == "server" then 2048 else 1536;
      diskSize = 4096;
    };
    environment.systemPackages = with pkgs; [ kubectl jq ];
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
      images = [ w.image w.corednsImage ];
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
    systemd.services.k3s.wantedBy = lib.mkForce [ ];
    networking.dhcpcd.denyInterfaces = [ "flannel*" "cni*" "veth*" ];
    networking.firewall = {
      enable = true;
      checkReversePath = "loose";
      interfaces.tailscale0 = {
        allowedTCPPorts = [ 10250 ] ++ lib.optionals (role == "server") [ 6443 ];
        allowedUDPPorts = [ 8472 ];
      };
      trustedInterfaces = [ "cni0" "flannel.1" ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "annealing-scheduler";

  nodes = {
    headscale = {
      virtualisation.memorySize = 512;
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
      environment.systemPackages = [ pkgs.headscale pkgs.jq ];
    };

    ingress = node "agent" ingressIP;

    worker = { ... }: {
      imports = [ (node "server" workerIP) ];
      environment.systemPackages = [ scheduler ];
      # Runs with the service account's token, as it would in a Pod. The test
      # writes the token and starts the unit.
      systemd.services.annealing-scheduler = {
        serviceConfig = {
          ExecStart = lib.concatStringsSep " " [
            "${scheduler}/bin/annealing-scheduler"
            "-server https://127.0.0.1:6443"
            "-token-file /run/annealing-scheduler/token"
            "-ca-file /var/lib/rancher/k3s/server/tls/server-ca.crt"
            "-solver go-sa -fallback none"
            "-interval 30s"
            "-records /var/lib/annealing-scheduler/records"
          ];
          StateDirectory = "annealing-scheduler";
        };
      };
    };
  };

  testScript = ''
    import json, re, time

    start_all()
    headscale.wait_for_unit("headscale")
    headscale.wait_for_open_port(443)

    def enroll(m, ip, tag):
        key = headscale.wait_until_succeeds(
            f"headscale preauthkeys create --tags {tag} --expiration 10m -o json | jq -er .key", timeout=300).strip()
        m.wait_for_unit("tailscaled")
        m.succeed(f"tailscale up --login-server=https://headscale --auth-key={key} "
                  f"--hostname={m.name} --accept-dns=false --netfilter-mode=off --timeout=60s")
        t.assertEqual(m.succeed("tailscale ip -4").strip(), ip)

    def kubectl(cmd):
        return worker.succeed(f"kubectl {cmd}")

    def kjson(cmd):
        return json.loads(kubectl(f"{cmd} -o json"))

    def qty(s, milli=False):
        # Kubernetes quantities used in this test (no exponents).
        m = re.fullmatch(r"([0-9.]+)([a-zA-Z]*)", s)
        v, suf = float(m.group(1)), m.group(2)
        mult = {"": 1, "m": 1e-3, "k": 1e3, "M": 1e6, "G": 1e9, "Ki": 1024, "Mi": 1024**2, "Gi": 1024**3}[suf]
        v *= mult
        return round(v * 1000) if milli else round(v)

    def requests_by_node():
        # Σ requests of non-terminal Pods per node, from the API.
        used = {}
        for p in kjson("get po -A")["items"]:
            n = p["spec"].get("nodeName")
            if not n or p["status"].get("phase") in ("Succeeded", "Failed"):
                continue
            cpu = mem = 0
            for c in p["spec"]["containers"]:
                r = c.get("resources", {}).get("requests", {})
                cpu += qty(r.get("cpu", "0"), milli=True)
                mem += qty(r.get("memory", "0"))
            u = used.setdefault(n, [0, 0])
            u[0] += cpu; u[1] += mem
        return used

    def allocatable():
        return {n["metadata"]["name"]: (qty(n["status"]["allocatable"]["cpu"], milli=True),
                                        qty(n["status"]["allocatable"]["memory"]))
                for n in kjson("get nodes")["items"]}

    def placement(sel):
        return {p["metadata"]["name"]: p["spec"].get("nodeName", "")
                for p in kjson(f"-n sched get po -l {sel}")["items"]}

    with subtest("cluster: k3s over the tailnet, as in net-isolation"):
        enroll(ingress, "${ingressIP}", "tag:ingress")
        enroll(worker, "${workerIP}", "tag:worker")
        ingress.wait_until_succeeds("tailscale ping -c 1 ${workerIP}", timeout=60)
        worker.succeed("systemctl start k3s")
        worker.wait_until_succeeds("kubectl get node worker", timeout=900)
        ingress.succeed("systemctl start k3s")
        worker.wait_until_succeeds(
            "[ $(kubectl get nodes -o json | jq '[.items[] | select(.status.conditions[] | select(.type==\"Ready\" and .status==\"True\"))] | length') -eq 2 ]",
            timeout=900,
        )
        kubectl("wait --for=condition=Available -n kube-system deploy/coredns --timeout=900s")
        kubectl("label node ingress node-role.oriom.dev/ingress=true")
        print(f"ANNEAL-NODES allocatable={allocatable()} requests={requests_by_node()}")

    with subtest("(a) RBAC for the scheduler's service account"):
        worker.wait_until_succeeds("kubectl get serviceaccount default", timeout=120)
        kubectl("apply -f ${rbac}")
        sa = "--as=system:serviceaccount:kube-system:annealing-scheduler"
        for verb, res in [("list", "nodes"), ("list", "pods"), ("create", "pods --subresource=binding"), ("create", "events")]:
            t.assertEqual(kubectl(f"auth can-i {verb} {res} {sa} --all-namespaces").strip(), "yes", f"{verb} {res}")
        for verb, res in [("delete", "pods"), ("create", "pods"), ("get", "secrets"), ("patch", "nodes")]:
            worker.fail(f"kubectl auth can-i {verb} {res} {sa} --all-namespaces")

    with subtest("(b) Pods for annealing-scheduler stay Pending without it"):
        kubectl("apply -f ${batch1}")
        time.sleep(10)
        got = placement("batch=1")
        t.assertEqual(len(got), 6)
        t.assertTrue(all(n == "" for n in got.values()), f"the default scheduler must leave them alone: {got}")

    with subtest("(c) dry run through kubectl proxy reads the cluster and binds nothing"):
        worker.succeed("systemd-run --unit=kproxy --setenv=KUBECONFIG=/etc/rancher/k3s/k3s.yaml "
                       "$(command -v kubectl) proxy --port=8001")
        worker.wait_for_open_port(8001)
        out = worker.succeed("annealing-scheduler -server http://127.0.0.1:8001 -once -dry-run "
                             "-solver go-sa -fallback none -records /tmp/dry 2>&1")
        print("ANNEAL-DRYRUN " + out.strip().splitlines()[-1])
        got = placement("batch=1")
        t.assertTrue(all(n == "" for n in got.values()), f"dry run must not bind: {got}")
        rec = json.loads(worker.succeed("cat /tmp/dry/*.json"))
        t.assertEqual(sorted(p["key"] for p in rec["problem"]["pods"]),
                      sorted(f"sched/{n}" for n in got))
        # Node resources as the scheduler read them == as the API reports them.
        alloc, used = allocatable(), requests_by_node()
        for n in rec["problem"]["nodes"]:
            name = n["name"]
            t.assertEqual((n["allocatable"]["milli_cpu"], n["allocatable"]["mem_bytes"]), alloc[name], name)
            t.assertEqual([n["used"]["milli_cpu"], n["used"]["mem_bytes"]], used.get(name, [0, 0]), name)
            t.assertEqual(n["ingress"], name == "ingress")
        planned = rec["placement"]["assignment"]
        t.assertEqual(planned["sched/huge"], "")
        t.assertTrue(all(planned[k] for k in planned if k != "sched/huge"), planned)
        print(f"ANNEAL-DRYRUN plan={planned}")

    with subtest("(d) real run: one batch, one QUBO, bindings within capacity"):
        worker.succeed("mkdir -p /run/annealing-scheduler && "
                       "kubectl -n kube-system create token annealing-scheduler --duration=2h > /run/annealing-scheduler/token")
        started = time.time()
        worker.succeed("systemctl start annealing-scheduler")
        worker.wait_until_succeeds(
            "[ $(kubectl -n sched get po -l fits=yes -o jsonpath='{range .items[*]}{.spec.nodeName}{\"\\n\"}{end}' | grep -c .) -eq 5 ]",
            timeout=120)
        print(f"ANNEAL-BIND batch 1 bound {time.time() - started:.1f}s after start")
        kubectl("-n sched wait --for=condition=Ready pod -l fits=yes --timeout=600s")
        got = placement("batch=1")
        print(f"ANNEAL-BIND placement={got}")
        t.assertEqual(got["huge"], "", "a Pod that fits nowhere stays Pending")

        alloc, used = allocatable(), requests_by_node()
        for name, (cpu, mem) in alloc.items():
            u = used.get(name, [0, 0])
            print(f"ANNEAL-CAPACITY {name}: cpu {u[0]}/{cpu}m mem {u[1] // 2**20}/{mem // 2**20}Mi")
            t.assertLessEqual(u[0], cpu, f"{name} cpu")
            t.assertLessEqual(u[1], mem, f"{name} memory")
        # All five want ingress (latency high); capacity splits them.
        webs = [got[f"web-{i}"] for i in (1, 2, 3)]
        caches = [got["cache-1"], got["cache-2"]]
        t.assertIn("ingress", webs)
        t.assertIn("worker", webs, "only two 300m Pods fit in ingress's 1 vCPU")
        t.assertEqual(sorted(caches), ["ingress", "worker"], "only one 700Mi cache fits in ingress's memory")

        # One batch: the first record holds all six Pods and the five bindings.
        worker.wait_until_succeeds("ls /var/lib/annealing-scheduler/records/*.json", timeout=60)
        first = json.loads(worker.succeed("ls /var/lib/annealing-scheduler/records/*.json | head -1 | xargs cat"))
        t.assertEqual(len(first["problem"]["pods"]), 6)
        t.assertEqual({k.split("/")[1]: v for k, v in first["placement"]["assignment"].items()}, got)
        events = kubectl("-n sched get events --field-selector reason=Scheduled -o jsonpath='{range .items[*]}{.source.component} {end}'").split()
        t.assertEqual(events.count("annealing-scheduler"), 5)
        worker.wait_until_succeeds("kubectl -n sched get events --field-selector reason=FailedScheduling,involvedObject.name=huge -o name | grep -q .", timeout=60)
        # The cluster scheduler and ours agree on resources: every Pod we bound is admitted by its kubelet.
        t.assertEqual(kubectl("-n sched get po -l fits=yes -o jsonpath='{.items[*].status.phase}'").split(), ["Running"] * 5)

    with subtest("(e) the loop: a later batch is picked up at the next tick"):
        kubectl("apply -f ${batch2}")
        created = time.time()
        worker.wait_until_succeeds(
            "[ $(kubectl -n sched get po -l batch=2 -o jsonpath='{range .items[*]}{.spec.nodeName}{\"\\n\"}{end}' | grep -c .) -eq 2 ]",
            timeout=90)
        waited = time.time() - created
        print(f"ANNEAL-LOOP batch 2 bound {waited:.1f}s after it was created; placement={placement('batch=2')}")
        t.assertLess(waited, 45)
        # `huge` keeps every tick busy, so each tick writes a record.
        time.sleep(65)
        stamps = [int(s) for s in worker.succeed(
            "stat -c %Y /var/lib/annealing-scheduler/records/*.json | sort -n").split()]
        gaps = [b - a for a, b in zip(stamps, stamps[1:])]
        print(f"ANNEAL-LOOP {len(stamps)} records, gaps between them (s): {gaps}")
        t.assertGreaterEqual(len(gaps), 3)
        for g in gaps:
            t.assertTrue(28 <= g <= 32, f"records should be 30 s apart: {gaps}")
        journal = worker.succeed("journalctl -u annealing-scheduler -o cat | grep 'batch done' | tail -n 3")
        print("ANNEAL-LOOP journal:\n" + journal)

    with subtest("(f) records hold the QUBO and the SA result"):
        rec = json.loads(worker.succeed("ls /var/lib/annealing-scheduler/records/*.json | head -1 | xargs cat"))
        q, s, pen = rec["qubo"], rec["solver"], rec["penalties"]
        t.assertEqual(q["stats"]["num_vars"], q["num_assign_vars"] + q["num_slack_vars"])
        t.assertEqual(q["matrix"]["n"], q["stats"]["num_vars"])
        t.assertGreater(len(q["matrix"]["entries"]), 0)
        t.assertEqual(s["name"], "go-sa")
        t.assertEqual(s["num_reads"], 100)
        t.assertEqual(len(s["energies"]["all"]), 100)
        t.assertGreater(pen["one_hot"], 0)
        t.assertEqual(rec["placement"]["raw_one_hot_violations"], 0)
        t.assertEqual(rec["placement"]["raw_capacity_violations"], [])
        print(f"ANNEAL-QUBO vars={q['stats']['num_vars']} (x={q['num_assign_vars']} slack={q['num_slack_vars']}) "
              f"quadratic={q['stats']['num_quadratic_nonzero']} dynamic_range={q['stats']['dynamic_range']:.1f} "
              f"constraints={q['capacity_constraints']} penalties A={pen['one_hot']:.2f} B={pen['capacity']:.2f}")
        print(f"ANNEAL-SA best_energy={s['best_energy']:.4f} reads={s['num_reads']} frac_at_best={s['energies']['frac_at_best']} "
              f"sampling={s['solver_time_ms']:.1f}ms raw_objective={rec['placement']['raw_objective']:.4f} "
              f"final_objective={rec['placement']['final_objective']:.4f} repair_moves={rec['placement']['repair_moves']}")
        mem = worker.succeed("systemctl show annealing-scheduler -p MemoryCurrent --value").strip()
        print(f"ANNEAL-MEM scheduler unit memory={int(mem) // 2**20}MiB" if mem.isdigit() else f"ANNEAL-MEM {mem}")
        worker.succeed("systemctl stop annealing-scheduler")
        worker.succeed("cp -r /tmp/dry /var/lib/annealing-scheduler/records/dry-run")
        worker.copy_from_vm("/var/lib/annealing-scheduler/records", "annealing-records")
  '';
}
