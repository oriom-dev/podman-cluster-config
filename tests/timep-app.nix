# timep-app: the real containers/timep-app and containers/timep-ingest modules on the
# pinned Podman, behind Caddy.
#
#   nix build .#vmTests.timep-app -L
#
# The VMs have no Internet. Caddy serves timep.oriom.dev with its internal CA
# (`local_certs`) instead of ACME, otherwise the site is the production one
# (`public = true`). Two nodes:
# - `bare`: no secrets (as on the first deploy). The app and the collector start, the
#   app is healthy, warns that the internal port answers 503, and the collector has no
#   TIMEP_INGEST_URL (it keeps statistics in its outbox, as before).
# - `full`: the internal key from a sops file encrypted at build time with a
#   throwaway age key and a fake value. The collector sends a statistics file from
#   its outbox to http://timep-app:8081/internal/ingest and the app applies it.
# Both: 8081 is not published, /internal/ is unreachable on 8080 and through Caddy,
# and the address Caddy's connections come from inside the container is the
# network gateway, i.e. TIMEP_TRUSTED_PROXIES.
{ pkgs, lib, inputs, ... }:
let
  # Throwaway key, fake value. Never used outside this test.
  fixture = pkgs.runCommand "timep-app-test-secrets"
    { nativeBuildInputs = [ pkgs.age pkgs.sops ]; } ''
    mkdir -p $out
    age-keygen -o $out/key.txt 2> /dev/null
    echo 'timep-internal-key: test-internal-key-0123456789abcdef0123456789abcdef' > plain.yaml
    sops --encrypt --age "$(age-keygen -y $out/key.txt)" \
      --input-type yaml --output-type yaml plain.yaml > $out/secrets.yaml
  '';

  node = extra: { config, ... }: {
    imports = [
      ../hosts/common
      inputs.sops-nix.nixosModules.sops
      ../containers/timep-ingest
      ../containers/timep-app
      extra
    ];
    _module.args.inputs = inputs;
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    environment.systemPackages = [ pkgs.sqlite pkgs.curl ];
    services.timep-ingest.enable = true;
    services.timep-app.enable = true;
    services.timep-app.public = true;
    # Production Caddy site, but certificates from Caddy's internal CA (no ACME).
    services.caddy.enable = true;
    services.caddy.globalConfig = ''
      local_certs
      skip_install_trust
    '';
    # The VM has no Internet: keep the collector from waiting on its sources.
    virtualisation.oci-containers.containers.timep-ingest.environment = {
      BUS_ENABLED = "0";
      DOKOTRAIN_ENABLED = "0";
      WEATHER_ENABLED = "0";
      JREAST_ENABLED = "0";
      GTFS_STATIC_ENABLED = "0";
    };
  };

  # A client container for the reachability checks (curl and a shell only).
  probe = pkgs.dockerTools.buildLayeredImage {
    name = "localhost/probe";
    tag = "1";
    contents = [ pkgs.curl pkgs.busybox ];
    config.Entrypoint = [ "${pkgs.busybox}/bin/sh" ];
  };

  podman = "${pkgs.podman}/bin/podman";
  caddyCurl = "curl -sk --resolve timep.oriom.dev:443:127.0.0.1";
  local = "curl -s -H 'Host: timep.oriom.dev'";
in
pkgs.testers.runNixOSTest {
  name = "timep-app";

  nodes.bare = node { };

  nodes.full = node ({ lib, ... }: {
    services.timep-app.secrets = [ "timep-internal-key" ];
    # sops-nix refuses a key file in the Nix store; copy it out before it runs.
    system.activationScripts.timepTestAgeKey.text =
      "install -D -m 0400 ${fixture}/key.txt /var/lib/sops-test/key.txt";
    system.activationScripts.setupSecrets.deps = [ "timepTestAgeKey" ];
    sops.age.keyFile = "/var/lib/sops-test/key.txt";
    sops.age.sshKeyPaths = [ ];
    sops.gnupg.sshKeyPaths = [ ];
    sops.secrets.timep-internal-key.sopsFile = lib.mkForce "${fixture}/secrets.yaml";
  });

  testScript = ''
    import json
    LOCAL = "${local}"
    CADDY = "${caddyCurl}"
    # A same-origin JSON POST, as the app's UI would send it.
    POST = ("-H 'Origin: https://timep.oriom.dev' -H 'Sec-Fetch-Site: same-origin' "
            "-H 'Content-Type: application/json' -d '{}'")
    start_all()

    def inspect(m, name, fmt):
        return m.succeed(f"${podman} inspect {name} --format '{fmt}'").strip()

    def env(m, name):
        return json.loads(m.succeed(f"${podman} inspect {name} --format '{{{{json .Config.Env}}}}'"))

    for m in [bare, full]:
        m.wait_for_unit("podman-timep-network.service")
        m.wait_for_unit("podman-timep-app.service")
        m.wait_for_unit("podman-timep-ingest.service")
        m.wait_for_unit("caddy.service")

        with subtest(f"{m.name}: app container settings"):
            assert inspect(m, "timep-app", "{{.State.Running}}") == "true"
            assert inspect(m, "timep-app", "{{.Config.User}}") == "65532:65532"
            assert inspect(m, "timep-app", "{{.HostConfig.ReadonlyRootfs}}") == "true"
            caps = inspect(m, "timep-app", "{{.EffectiveCaps}}")
            assert caps in ("[]", "<no value>", ""), f"capabilities left: {caps}"
            assert "no-new-privileges" in inspect(m, "timep-app", "{{.HostConfig.SecurityOpt}}")
            assert inspect(m, "timep-app", "{{.HostConfig.PidsLimit}}") == "256"
            assert inspect(m, "timep-app", "{{.HostConfig.Memory}}") == str(512 * 1024 * 1024)
            assert inspect(m, "timep-app", "{{.HostConfig.NanoCpus}}") == str(10**9)
            assert inspect(m, "timep-app", "{{.HostConfig.LogConfig.Type}}") == "journald"
            assert "timep-app health" in inspect(m, "timep-app", "{{.Config.Healthcheck.Test}}")
            # Only 8080, only on loopback.
            ports = m.succeed("${podman} port timep-app").strip()
            assert ports == "8080/tcp -> 127.0.0.1:3030", ports
            rw = inspect(m, "timep-app", "{{range .Mounts}}{{if .RW}}{{.Destination}} {{end}}{{end}}").split()
            assert rw == ["/var/lib/timep"], f"writable volumes: {rw}"
            tmpfs = inspect(m, "timep-app", "{{json .HostConfig.Tmpfs}}")
            assert "/tmp" in tmpfs and "/run" not in tmpfs and "/var/tmp" not in tmpfs, tmpfs
            e = env(m, "timep-app")
            assert "TIMEP_PUBLIC_ORIGIN=https://timep.oriom.dev" in e, e
            assert "TIMEP_TRUSTED_PROXIES=10.89.200.1" in e, e
            assert "TIMEP_CONTACT=timep@oriom.dev" in e, e

        with subtest(f"{m.name}: network and name resolution"):
            for c in ["timep-app", "timep-ingest"]:
                nets = inspect(m, c, "{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}").split()
                assert nets == ["timep"], (c, nets)
                resolv = m.succeed(f"cat \"$(${podman} inspect {c} --format '{{{{.ResolvConfPath}}}}')\"")
                print(resolv)
                search = [l for l in resolv.splitlines() if l.startswith("search")]
                assert search == ["search dns.podman"], (c, search)
            m.succeed("test \"$(${podman} network inspect timep --format '{{(index .Subnets 0).Gateway}}')\" = 10.89.200.1")

        with subtest(f"{m.name}: data directories"):
            m.succeed("test \"$(stat -c '%u:%g %a' /var/lib/timep)\" = '65532:65532 750'")
            m.succeed("test \"$(stat -c '%u:%g %a' /var/lib/timep/backup)\" = '65532:65532 750'")
            m.succeed("test \"$(stat -c '%u:%g %a' /var/lib/timep/network)\" = '65532:65532 750'")
            m.succeed("test \"$(stat -c '%u:%g %a' /var/lib/timep/timetable)\" = '0:0 755'")
            m.wait_until_succeeds("test -f /var/lib/timep/timep.db", timeout=120)
            m.succeed("test \"$(stat -c %u /var/lib/timep/timep.db)\" = 65532")

        with subtest(f"{m.name}: /health and the healthcheck"):
            m.wait_until_succeeds(f"{LOCAL} -f http://127.0.0.1:3030/health", timeout=120)
            m.wait_until_succeeds(
                "test \"$(${podman} inspect timep-app --format '{{.State.Health.Status}}')\" = healthy",
                timeout=300)

        with subtest(f"{m.name}: 8081 is not published, /internal/ not on 8080"):
            m.fail("curl -s --max-time 5 http://127.0.0.1:8081/")
            m.fail("ss -ltnH | grep -E ':8081\\b'")
            # The public router has no /internal/ route (its fallback answers 404). A
            # POST needs the app's Origin, or the CSRF check answers 403 first.
            for args in ["", f"-X POST {POST}"]:
                code = m.succeed(
                    f"{LOCAL} -o /dev/null -w '%{{http_code}}' {args} http://127.0.0.1:3030/internal/ingest").strip()
                assert code == "404", (args, code)
            assert m.succeed(
                f"{LOCAL} -o /dev/null -w '%{{http_code}}' -X POST -H 'Content-Type: application/json' -d '{{}}' "
                "http://127.0.0.1:3030/internal/ingest").strip() == "403"
            # The UI is embedded in the binary.
            assert "<html" in m.succeed(f"{LOCAL} -f http://127.0.0.1:3030/").lower()

        with subtest(f"{m.name}: through Caddy"):
            m.wait_until_succeeds(f"{CADDY} -f https://timep.oriom.dev/health", timeout=120)
            for path in ["/internal/ingest", "/%69nternal/ingest", "//internal/ingest"]:
                code = m.succeed(
                    f"{CADDY} -o /dev/null -w '%{{http_code}}' -X POST {POST} 'https://timep.oriom.dev{path}'").strip()
                assert code == "404", (path, code)
            # /internal/* is answered by Caddy itself (no app headers on the response).
            blocked = m.succeed(f"{CADDY} -D - -o /dev/null -X POST {POST} https://timep.oriom.dev/internal/ingest").lower()
            print(blocked)
            assert "content-security-policy" not in blocked, blocked
            m.fail("${caddyCurl} --max-time 5 https://timep.oriom.dev:8081/")
            m.fail("curl -s --max-time 5 --resolve timep.oriom.dev:8081:127.0.0.1 http://timep.oriom.dev:8081/")
            headers = m.succeed("${caddyCurl} -D - -o /dev/null https://timep.oriom.dev/").lower()
            print(headers)
            assert headers.count("strict-transport-security:") == 1, headers
            assert headers.count("x-frame-options:") == 1, headers
            assert headers.count("content-security-policy:") == 1, headers

        with subtest(f"{m.name}: Caddy's connections reach the app from the network gateway"):
            # Caddy keeps its upstream connections open; read their peer inside the
            # app's network namespace.
            m.succeed("${caddyCurl} -f https://timep.oriom.dev/health")
            pid = inspect(m, "timep-app", "{{.State.Pid}}")
            peers = m.succeed(f"nsenter -t {pid} -n ss -tnH state established '( sport = :8080 )'")
            print(peers)
            srcs = {l.split()[-1].rsplit(":", 1)[0] for l in peers.splitlines() if l.strip()}
            assert srcs == {"10.89.200.1"}, srcs
            # A plain client on the host's loopback is seen the same way.
            m.succeed("(exec 3<>/dev/tcp/127.0.0.1/3030; sleep 15) >/dev/null 2>&1 &")
            m.sleep(2)
            peers = m.succeed(f"nsenter -t {pid} -n ss -tnH state established '( sport = :8080 )'")
            print(peers)
            srcs = {l.split()[-1].rsplit(":", 1)[0] for l in peers.splitlines() if l.strip()}
            assert srcs == {"10.89.200.1"}, srcs

        with subtest(f"{m.name}: other containers on the network reach timep-app:8081 by name"):
            image = inspect(m, "timep-app", "{{.ImageName}}")
            rc, out = m.execute(
                f"${podman} run --rm --network=timep --dns-search=dns.podman --read-only {image} "
                "health --url http://timep-app:8081/internal/ingest 2>&1")
            print(rc, out)
            assert out.startswith("HTTP/1."), out

        with subtest(f"{m.name}: containers on other Podman networks reach neither 8080 nor 8081"):
            # The trust in TIMEP_TRUSTED_PROXIES (the gateway) relies on this: from
            # another network a connection could otherwise appear from the gateway.
            m.succeed("${podman} image exists localhost/probe:1 || ${podman} load -i ${probe}")
            m.succeed("${podman} network exists other || ${podman} network create other")
            app_ip = inspect(m, "timep-app", "{{(index .NetworkSettings.Networks \"timep\").IPAddress}}")
            assert app_ip.startswith("10.89.200."), app_ip
            for net in ["podman", "other"]:
                for port in [8080, 8081]:
                    rc, out = m.execute(
                        f"${podman} run --rm --network={net} localhost/probe:1 -c "
                        f"'curl -s -m 5 -o /dev/null -w %{{http_code}} http://{app_ip}:{port}/health'")
                    print(net, port, rc, out)
                    assert rc != 0 and out.strip() in ("", "000"), (net, port, rc, out)
            # The probe itself works: it reaches the app from the timep network.
            out = m.succeed(
                f"${podman} run --rm --network=timep localhost/probe:1 -c "
                f"'curl -s -m 5 -o /dev/null -w %{{http_code}} -H \"Host: timep.oriom.dev\" http://{app_ip}:8080/health'")
            assert out.strip() == "200", out

        with subtest(f"{m.name}: backup keeps the two newest snapshots"):
            m.succeed("install -o 65532 -g 65532 -m 0640 /dev/null /var/lib/timep/backup/timep-2026-01-01.db")
            m.succeed("install -o 65532 -g 65532 -m 0640 /dev/null /var/lib/timep/backup/timep-2026-01-02.db")
            m.succeed("touch -d '2 days ago' /var/lib/timep/backup/timep-2026-01-01.db")
            m.succeed("touch -d '1 day ago' /var/lib/timep/backup/timep-2026-01-02.db")
            m.succeed("systemctl start timep-backup.service")
            files = sorted(m.succeed("ls /var/lib/timep/backup").split())
            print(files)
            assert len(files) == 2 and "timep-2026-01-02.db" in files, files
            new = [f for f in files if f != "timep-2026-01-02.db"][0]
            assert m.succeed(f"sqlite3 /var/lib/timep/backup/{new} 'PRAGMA integrity_check'").strip() == "ok"
            m.succeed(f"test \"$(stat -c %u /var/lib/timep/backup/{new})\" = 65532")

        with subtest(f"{m.name}: build-network runs as a one-off container"):
            m.succeed("systemctl list-timers --all | grep -F timep-build-network.timer")
            m.succeed("systemctl list-timers --all | grep -F timep-backup.timer")
            # No data in the VM: build-network exits 1 ("no trips"). That is a
            # journal warning, and the unit must not be left failed (it would stop
            # the next deployment's `systemctl --failed` check).
            m.succeed("systemctl start timep-build-network.service")
            print(m.succeed("journalctl -u timep-build-network -o cat"))
            m.fail("systemctl is-failed --quiet timep-build-network.service")
            m.succeed("journalctl -u timep-build-network -p warning -o cat "
                      "| grep -F 'warning: build-network did not switch the route index (exit 1)'")
            m.fail("journalctl -u timep-build-network -p err -o cat | grep -F 'error:'")
            m.fail("${podman} container exists timep-build-network")

        with subtest(f"{m.name}: a failed backup does not leave the unit failed"):
            m.succeed("systemctl stop podman-timep-app.service")
            m.succeed("systemctl start timep-backup.service")
            m.fail("systemctl is-failed --quiet timep-backup.service")
            m.succeed("journalctl -u timep-backup -p err -o cat | grep -F 'error: timep-app backup failed'")
            assert len(m.succeed("ls /var/lib/timep/backup").split()) == 2
            m.succeed("systemctl start podman-timep-app.service")
            m.wait_until_succeeds(f"{LOCAL} -f http://127.0.0.1:3030/health", timeout=120)

    with subtest("bare: no key -> the app warns that 8081 answers 503, the collector is as before"):
        bare.succeed("journalctl -u podman-timep-app -o cat | grep -F 'TIMEP_INTERNAL_KEY_FILE が無い'")
        e = env(bare, "timep-ingest")
        assert not any(v.startswith(("TIMEP_INGEST_URL=", "TIMEP_INTERNAL_KEY_FILE=", "TIMEP_WORKER_URL=")) for v in e), e
        assert not any(v.startswith("TIMEP_INTERNAL_KEY_FILE=") for v in env(bare, "timep-app"))

    with subtest("full: the key reaches both containers"):
        full.succeed("test \"$(stat -L -c '%u %a' /run/secrets/timep-internal-key)\" = '65532 400'")
        for c in ["timep-app", "timep-ingest"]:
            assert "TIMEP_INTERNAL_KEY_FILE=/run/secrets/timep-internal-key" in env(full, c)
        assert "TIMEP_INGEST_URL=http://timep-app:8081/internal/ingest" in env(full, "timep-ingest")
        full.fail("journalctl -u podman-timep-app -o cat | grep -F 'TIMEP_INTERNAL_KEY_FILE が無い'")

    with subtest("full: the collector sends its outbox to the app's internal port"):
        full.succeed("install -d -o 65532 -g 65532 -m 0750 /var/lib/timep-ingest/outbox")
        full.succeed(
            "echo '{\"kind\":\"stats\",\"table\":\"bus_passage#0\",\"date\":\"2026-12-09\",\"hist\":[],\"censored\":[]}' "
            "| install -o 65532 -g 65532 -m 0640 /dev/stdin /var/lib/timep-ingest/outbox/2026-12-09_bus_passage_0.json")
        collector = inspect(full, "timep-ingest", "{{index .Config.Entrypoint 0}}")
        print(full.succeed(f"${podman} exec timep-ingest {collector} once flush 2>&1"))
        full.wait_until_succeeds("test ! -e /var/lib/timep-ingest/outbox/2026-12-09_bus_passage_0.json", timeout=60)
        full.succeed("test -z \"$(ls -A /var/lib/timep-ingest/outbox/rejected 2>/dev/null)\"")
        applied = full.succeed(
            "sqlite3 /var/lib/timep/timep.db \"SELECT table_name || ' ' || service_date FROM stats_applied\"")
        print(applied)
        assert "2026-12-09" in applied, applied
  '';
}
