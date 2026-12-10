# timep-ingest: the real containers/timep-ingest module on the pinned Podman.
#
#   nix build .#vmTests.timep-ingest -L
#
# The VMs have no Internet, so the collector cannot reach its sources. Two nodes:
# - `bare`: the production settings with no secrets (as on the first deploy, before
#   the owner has added any). The container runs as 65532 with a read-only root,
#   writes /data, and the exec healthcheck runs in the shell-less image and reports
#   the missing sources as unhealthy without the container being restarted.
# - `full`: every secret listed, from a sops file encrypted at build time with a
#   throwaway age key and fake values (nothing real is involved), and the sources
#   switched off so that nothing "major" is expected. The healthcheck must then turn
#   healthy, and the collector must see the ODPT key, the stats token and a usable
#   client certificate.
{ pkgs, lib, inputs, ... }:
let
  # Throwaway key, fake values. Never used outside this test.
  fixture = pkgs.runCommand "timep-ingest-test-secrets"
    { nativeBuildInputs = [ pkgs.age pkgs.sops pkgs.openssl ]; } ''
    mkdir -p $out
    age-keygen -o $out/key.txt 2> /dev/null
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout client.key -out client.pem -days 3650 -subj /CN=timep-ingest-test 2> /dev/null
    {
      echo 'ODPT_CONSUMER_KEY: test-odpt-consumer-key'
      echo 'CF_STATS_TOKEN: test-stats-token-0123456789abcdef0123456789abcdef'
      echo 'timep-client-cert: |'
      sed 's/^/  /' client.pem
      echo 'timep-client-key: |'
      sed 's/^/  /' client.key
    } > plain.yaml
    sops --encrypt --age "$(age-keygen -y $out/key.txt)" \
      --input-type yaml --output-type yaml plain.yaml > $out/secrets.yaml
  '';

  node = extra: { config, ... }: {
    imports = [
      ../hosts/common
      inputs.sops-nix.nixosModules.sops
      ../containers/timep-ingest
      extra
    ];
    _module.args.inputs = inputs;
    virtualisation.memorySize = 1536;
    virtualisation.diskSize = 3072;
    services.timep-ingest.enable = true;
  };

  podman = "${pkgs.podman}/bin/podman";
in
pkgs.testers.runNixOSTest {
  name = "timep-ingest";

  nodes.bare = node { };

  nodes.full = node ({ lib, ... }: {
    services.timep-ingest.secrets = [
      "ODPT_CONSUMER_KEY"
      "CF_STATS_TOKEN"
      "timep-client-cert"
      "timep-client-key"
    ];
    # sops-nix refuses a key file in the Nix store; copy it out before it runs.
    system.activationScripts.timepTestAgeKey.text =
      "install -D -m 0400 ${fixture}/key.txt /var/lib/sops-test/key.txt";
    system.activationScripts.setupSecrets.deps = [ "timepTestAgeKey" ];
    sops.age.keyFile = "/var/lib/sops-test/key.txt";
    sops.age.sshKeyPaths = [ ];
    sops.gnupg.sshKeyPaths = [ ];
    sops.secrets = lib.genAttrs
      [ "ODPT_CONSUMER_KEY" "CF_STATS_TOKEN" "timep-client-cert" "timep-client-key" ]
      (_: { sopsFile = lib.mkForce "${fixture}/secrets.yaml"; });
    # No source is "major" with these off, so health depends only on status.json.
    virtualisation.oci-containers.containers.timep-ingest.environment = {
      BUS_ENABLED = "0";
      DOKOTRAIN_ENABLED = "0";
      WEATHER_ENABLED = "0";
      JREAST_ENABLED = "0";
      GTFS_STATIC_ENABLED = "0";
    };
  });

  testScript = ''
    start_all()

    def start_line(m):
        return m.wait_until_succeeds(
            "journalctl -u podman-timep-ingest -o cat | grep -m1 '^start version='", timeout=180)

    for m in [bare, full]:
        m.wait_for_unit("podman-timep-ingest.service")

        with subtest(f"{m.name}: container settings"):
            m.succeed("test \"$(${podman} inspect timep-ingest --format '{{.State.Running}}')\" = true")
            m.succeed("test \"$(${podman} inspect timep-ingest --format '{{.Config.User}}')\" = 65532:65532")
            m.succeed("test \"$(${podman} inspect timep-ingest --format '{{.HostConfig.ReadonlyRootfs}}')\" = true")
            caps = m.succeed("${podman} inspect timep-ingest --format '{{.EffectiveCaps}}'").strip()
            assert caps in ("[]", "<no value>", ""), f"capabilities left: {caps}"
            m.succeed("${podman} inspect timep-ingest --format '{{.HostConfig.SecurityOpt}}' | grep -F no-new-privileges")
            m.succeed("test \"$(${podman} inspect timep-ingest --format '{{.HostConfig.PidsLimit}}')\" = 64")
            m.succeed("test \"$(${podman} inspect timep-ingest --format '{{.HostConfig.Memory}}')\" = $((640*1024*1024))")
            m.succeed("${podman} inspect timep-ingest --format '{{.Config.Healthcheck.Test}}' | grep -F 'timep-collector health'")
            # Nothing listens and nothing is published.
            m.succeed("test -z \"$(${podman} port timep-ingest)\"")
            # Writable mounts are exactly /data (volume) and /tmp (tmpfs).
            rw = m.succeed(
                "${podman} inspect timep-ingest --format '{{range .Mounts}}{{if .RW}}{{.Destination}} {{end}}{{end}}'").split()
            assert rw == ["/data"], f"writable volumes: {rw}"
            tmpfs = m.succeed("${podman} inspect timep-ingest --format '{{json .HostConfig.Tmpfs}}'")
            print(tmpfs)
            assert "/tmp" in tmpfs and "/run" not in tmpfs and "/var/tmp" not in tmpfs, tmpfs

        with subtest(f"{m.name}: data directory"):
            m.succeed("test \"$(stat -c '%u:%g %a' /var/lib/timep-ingest)\" = '65532:65532 750'")
            m.wait_until_succeeds("test -f /var/lib/timep-ingest/status.json", timeout=180)
            m.succeed("test \"$(stat -c %u /var/lib/timep-ingest/status.json)\" = 65532")
            # Read-only root: podman diff shows only the mount points Podman created
            # (/data, /tmp, the secret files and their parents, and /etc, whose
            # metadata changes when Podman mounts hosts, hostname and resolv.conf).
            mountpoints = {"/data", "/tmp", "/etc", "/run", "/run/secrets", "/run/secrets/timep",
                           "/run/secrets/timep/client.pem", "/run/secrets/timep/client.key"}
            diff = m.succeed("${podman} diff timep-ingest").split("\n")
            print(diff)
            other = [l for l in diff if l.strip() and l.split(None, 1)[1] not in mountpoints]
            assert other == [], f"root filesystem changed: {other}"

    with subtest("bare: no secrets, sources unreachable -> unhealthy but still running"):
        line = start_line(bare)
        print(line)
        assert "odpt_key=unset" in line and "worker=unset" in line and "client_cert=unset" in line, line
        out = bare.fail("${podman} healthcheck run timep-ingest 2>&1")
        print(out)
        rc, out = bare.execute(
            "${podman} exec timep-ingest \"$(${podman} inspect timep-ingest --format '{{index .Config.Entrypoint 0}}')\" health")
        print(out)
        assert rc == 1 and "unhealthy" in out, (rc, out)
        bare.succeed("test \"$(${podman} inspect timep-ingest --format '{{.RestartCount}}')\" = 0")
        bare.succeed("test \"$(${podman} inspect timep-ingest --format '{{.State.Running}}')\" = true")

    with subtest("full: secrets reach the collector"):
        full.succeed("test \"$(stat -L -c '%u %a' /run/secrets/timep-client-cert)\" = '65532 400'")
        full.succeed("test \"$(stat -L -c '%u %a' /run/secrets/timep-client-key)\" = '65532 400'")
        full.succeed("test \"$(stat -L -c '%u %a' /run/secrets/rendered/timep-ingest.env)\" = '0 400'")
        line = start_line(full)
        print(line)
        assert "odpt_key=set" in line and "worker=set" in line and "client_cert=set" in line, line

    with subtest("full: healthcheck turns healthy"):
        full.wait_until_succeeds(
            "test \"$(${podman} inspect timep-ingest --format '{{.State.Health.Status}}')\" = healthy",
            timeout=300)

    for m in [bare, full]:
        # Offline, the collector's threads sit in DNS/connect timeouts and see the
        # stop request only after them, so Podman may fall back to SIGKILL here; with
        # a network it stops in about 2 s (upstream review). Data files are written to
        # a temporary name and renamed, so a kill loses at most the current minute.
        with subtest(f"{m.name}: stop"):
            out = m.succeed(
                "s=$(date +%s); systemctl stop podman-timep-ingest.service; echo $(( $(date +%s) - s ))")
            killed = m.execute("journalctl -u podman-timep-ingest -o cat | grep -qF 'resorting to SIGKILL'")[0] == 0
            print(f"{m.name}: stopped in {out.strip()} s, {'SIGKILL' if killed else 'graceful'}")
            if not killed:
                m.succeed("journalctl -u podman-timep-ingest -o cat | grep -m1 '^stop'")
            m.succeed("test \"$(stat -c %u /var/lib/timep-ingest/status.json)\" = 65532")
  '';
}
