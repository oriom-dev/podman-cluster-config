# mc-whitelist-auth: the real containers/mc-whitelist-auth and mc-whitelist-db modules
# and the real tenant registry (hosts/common/minecraft.nix) on the pinned Podman,
# behind Caddy.
#
#   nix build .#vmTests.mc-whitelist-auth -L
#
# The VM has no Internet: Caddy uses its internal CA, and PostgreSQL is the production
# image (same digest) loaded from the Nix store. Secrets come from a sops file encrypted
# at build time with a throwaway age key and fake values.
# Checked: container hardening and health; mc.oriom.dev is served and mc.tompedia.jp is
# not (publicTenants); the admin and authorization ports are not reachable through
# Caddy; the authorization port is not published on the host and answers only with the
# token from the mc-whitelist network (as Velocity will); a challenge page does not use
# its code up; admin sign-in and invite issuance; the deny list kept on the admin page
# (stored per tenant and audited); the app connects as the non-superuser
# role mca_app that owns its tables; restart keeps the data (migrations
# are idempotent). Passkey and Google sign-in need a browser and Google; their server
# side is covered by app/src/test/flows.test.ts, which runs in the package build.
{ pkgs, lib, inputs, ... }:
let
  fixture = pkgs.runCommand "mc-auth-test-secrets"
    { nativeBuildInputs = [ pkgs.age pkgs.sops ]; } ''
    mkdir -p $out
    age-keygen -o $out/key.txt 2> /dev/null
    cat > plain.yaml <<'EOF'
    mc-whitelist-db_env: POSTGRES_PASSWORD=test-db-password
    mc-whitelist-auth_env: DB_URL=postgresql://whitelist_auth:test-db-password@mc-whitelist-db.ts.home.arpa:5432/defaultdb?sslmode=disable
    mc-auth-authz-token: test-authz-token-0123456789abcdef
    mc-auth-admin-token: test-admin-token-0123456789abcdef
    mc-auth-db-password: 0123456789abcdef0123456789abcdef
    EOF
    sops --encrypt --age "$(age-keygen -y $out/key.txt)" \
      --input-type yaml --output-type yaml plain.yaml > $out/secrets.yaml
  '';

  # The production PostgreSQL image (same digest as containers/mc-whitelist-db).
  postgres = pkgs.dockerTools.pullImage {
    imageName = "docker.io/library/postgres";
    imageDigest = "sha256:3540c0362c809df084ffac0ae69fe794515f9de92692f02178bcdce0ef0302ac";
    hash = "sha256-Iijm2LpnCPxmUyeSax9jidnjfTqMmPDfEEjfTjgM9Ps=";
    finalImageName = "localhost/postgres-test";
    finalImageTag = "17";
  };

  # Stands in for Velocity on the mc-whitelist network (curl and a shell only).
  probe = pkgs.dockerTools.buildLayeredImage {
    name = "localhost/probe";
    tag = "1";
    contents = [ pkgs.curl pkgs.busybox ];
    config.Entrypoint = [ "${pkgs.busybox}/bin/sh" ];
  };

  podman = "${pkgs.podman}/bin/podman";
in
pkgs.testers.runNixOSTest {
  name = "mc-whitelist-auth";

  nodes.vps = { config, ... }: {
    imports = [
      ../hosts/common
      inputs.sops-nix.nixosModules.sops
      ../containers/mc-whitelist-auth
    ];
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    environment.systemPackages = [ pkgs.curl ];

    services.mc-whitelist-auth = {
      enable = true;
      publicTenants = [ "oriom" ];
      secrets = [ "mc-auth-authz-token" "mc-auth-admin-token" "mc-auth-db-password" ];
    };
    virtualisation.oci-containers.containers.mc-whitelist-db = {
      image = lib.mkForce "localhost/postgres-test:17";
      imageFile = postgres;
    };

    services.caddy.enable = true;
    services.caddy.globalConfig = ''
      local_certs
      skip_install_trust
    '';

    system.activationScripts.mcAuthTestAgeKey.text =
      "install -D -m 0400 ${fixture}/key.txt /var/lib/sops-test/key.txt";
    system.activationScripts.setupSecrets.deps = [ "mcAuthTestAgeKey" ];
    sops.age.keyFile = "/var/lib/sops-test/key.txt";
    sops.age.sshKeyPaths = [ ];
    sops.gnupg.sshKeyPaths = [ ];
    sops.secrets = lib.genAttrs
      [ "mc-whitelist-db_env" "mc-whitelist-auth_env" "mc-auth-authz-token" "mc-auth-admin-token" "mc-auth-db-password" ]
      (_: { sopsFile = lib.mkForce "${fixture}/secrets.yaml"; });
  };

  testScript = ''
    import json, re, shlex
    from datetime import timedelta
    CADDY = "curl -sk --resolve mc.oriom.dev:443:127.0.0.1 --resolve mc.tompedia.jp:443:127.0.0.1"
    TOKEN = "test-authz-token-0123456789abcdef"
    PLAYER = "11111111-1111-4111-8111-111111111111"

    def inspect(fmt):
        return vps.succeed(f"timeout 30 ${podman} inspect mc-whitelist-auth --format '{fmt}'").strip()

    def authz(body, token=TOKEN):
        # From a container on the mc-whitelist network, as Velocity will call it.
        inner = ("curl -s -w '\\n%{http_code}' -X POST http://mc-whitelist-auth:3001/v1/authorize "
                 f"-H {shlex.quote('authorization: Bearer ' + token)} -H 'content-type: application/json' "
                 f"-d {shlex.quote(json.dumps(body))}")
        cmd = f"timeout 120 ${podman} run --rm --network=mc-whitelist localhost/probe:1 -c {shlex.quote(inner)}"
        out = vps.succeed(cmd).strip().rsplit("\n", 1)
        return int(out[1]), (json.loads(out[0]) if out[0].startswith("{") else out[0])

    def psql(sql):
        return vps.succeed(f"timeout 60 ${podman} exec mc-whitelist-db psql -U whitelist_auth -d defaultdb -Atc \"{sql}\"").strip()

    def wait_ready():
        # Every command is bounded: wait_until_succeeds only checks its timeout between
        # attempts, so one hung command would stall the whole test.
        try:
            vps.wait_until_succeeds("timeout 10 curl -sf http://127.0.0.1:3003/healthz", timeout=timedelta(minutes=5))
        except Exception:
            print(vps.execute("timeout 20 ${podman} ps -a; timeout 20 journalctl -u podman-mc-whitelist-auth --no-pager | tail -50")[1])
            raise

    start_all()
    vps.wait_for_unit("podman-mc-whitelist-db.service")
    vps.wait_for_unit("podman-mc-whitelist-auth.service")
    vps.wait_for_unit("caddy.service")
    vps.succeed("${podman} load -i ${probe}")
    wait_ready()

    with subtest("container settings"):
        assert inspect("{{.Config.User}}") == "65532:65532"
        assert inspect("{{.HostConfig.ReadonlyRootfs}}") == "true"
        caps = inspect("{{.EffectiveCaps}}")
        assert caps in ("[]", "<no value>", ""), f"capabilities left: {caps}"
        assert "no-new-privileges" in inspect("{{.HostConfig.SecurityOpt}}")
        assert inspect("{{.HostConfig.Memory}}") == str(192 * 1024 * 1024)
        # Podman's own healthcheck (the systemd timer runs it every 30 s) reports healthy.
        # Read with inspect: `podman healthcheck run` from the test can leave a process
        # holding the driver's output pipe open.
        vps.wait_until_succeeds(
            "timeout 30 ${podman} inspect mc-whitelist-auth --format '{{.State.Health.Status}}' | grep -qx healthy",
            timeout=timedelta(minutes=3))
        journal = vps.succeed("journalctl -u podman-mc-whitelist-auth --no-pager")
        assert "tenants oriom(mc.oriom.dev), tompedia(mc.tompedia.jp)" in journal, journal
        assert "not configured: google client id/secret of tompedia" in journal

    with subtest("ports: public through Caddy, admin on loopback, authz unpublished"):
        page = vps.succeed(f"{CADDY} https://mc.oriom.dev/")
        assert "Oriom" in page and "mc.oriom.dev" in page
        # Caddy also answers on IPv6.
        assert "Oriom" in vps.succeed("curl -sk --resolve 'mc.oriom.dev:443:[::1]' https://mc.oriom.dev/")
        headers = vps.succeed(f"{CADDY} -D - -o /dev/null https://mc.oriom.dev/")
        assert "content-security-policy" in headers.lower() and "referrer-policy: no-referrer" in headers.lower(), headers
        # mc.tompedia.jp is not in publicTenants: Caddy has no site for it.
        vps.fail(f"{CADDY} --fail https://mc.tompedia.jp/")
        # Neither the admin nor the authorization API exists on the public port.
        assert vps.succeed(f"{CADDY} -o /dev/null -w '%{{http_code}}' https://mc.oriom.dev/login") == "404"
        assert vps.succeed(f"{CADDY} -o /dev/null -w '%{{http_code}}' -X POST https://mc.oriom.dev/v1/authorize") == "404"
        vps.fail("curl -s --max-time 3 http://127.0.0.1:3001/healthz")
        assert vps.succeed("curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:3004/login") == "200"
        # Netavark forwards published ports with DNAT (no listening socket), so check the
        # bindings and that the VM's own address does not reach them.
        bindings = vps.succeed("timeout 30 ${podman} port mc-whitelist-auth")
        assert sorted(bindings.split()) == sorted(
            ["3000/tcp", "->", "127.0.0.1:3003", "3002/tcp", "->", "127.0.0.1:3004"]), bindings
        addr = vps.succeed("ip -4 -o addr show dev eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        assert addr, "no eth1 address"
        for p in ["3003", "3004"]:
            vps.fail(f"curl -s --max-time 3 http://{addr}:{p}/healthz")

    with subtest("authorization API"):
        status, _ = authz({"uuid": PLAYER, "username": "Alice", "host": "mc.oriom.dev"}, token="wrong")
        assert status == 401
        status, r = authz({"uuid": PLAYER, "username": "Alice", "host": "unknown.example"})
        assert status == 200 and r["allowed"] is False and r["reason"] == "unknown_host", r
        status, r = authz({"uuid": PLAYER, "username": "Alice", "host": "mc.oriom.dev"})
        assert r["reason"] == "not_linked" and re.fullmatch(r"https://mc\.oriom\.dev/[A-Za-z0-9]{6}", r["url"]), r
        code = r["code"]
        _, again = authz({"uuid": PLAYER, "username": "Alice", "host": "mc.oriom.dev"})
        assert again["code"] == code

    with subtest("the challenge page shows the player and does not use the code up"):
        page = vps.succeed(f"{CADDY} https://mc.oriom.dev/{code}")
        assert "Alice" in page and PLAYER in page and "招待コード" in page, page
        assert psql(f"SELECT consumed_at IS NULL FROM mca_challenge WHERE code = '{code}'") == "t"
        # A POST without the CSRF cookie and token is refused.
        status = vps.succeed(
            f"{CADDY} -o /dev/null -w '%{{http_code}}' -X POST -H 'Origin: https://mc.oriom.dev' "
            f"-H 'Content-Type: application/json' -d '{{}}' https://mc.oriom.dev/{code}/passkey/login/options")
        assert status == "403", status

    with subtest("admin sign-in and invite"):
        A = "curl -s -b /tmp/admin -c /tmp/admin -H 'Origin: http://127.0.0.1:3004'"
        assert vps.succeed(f"{A} -o /dev/null -w '%{{http_code}}' -d token=wrong http://127.0.0.1:3004/login") == "401"
        assert vps.succeed(f"{A} -o /dev/null -w '%{{http_code}}' -d token=test-admin-token-0123456789abcdef http://127.0.0.1:3004/login") == "303"
        t = vps.succeed(f"{A} http://127.0.0.1:3004/t/oriom")
        m = re.search(r'name="csrf" value="([^"]+)"', t)
        assert m, t
        csrf = m.group(1)
        issued = vps.succeed(f"{A} -d csrf={csrf} -d note=vm-test http://127.0.0.1:3004/t/oriom/invites")
        assert re.search(r'class="big">[2-9A-Z]{4}-[2-9A-Z]{4}-[2-9A-Z]{4}<', issued), issued
        assert psql("SELECT count(*) FROM mca_invite WHERE note = 'vm-test' AND used_at IS NULL") == "1"
        # Admin pages are not reachable through Caddy under any site.
        assert vps.succeed(f"{CADDY} -o /dev/null -w '%{{http_code}}' https://mc.oriom.dev/t/oriom") == "404"

    with subtest("deny list on the admin page"):
        deny = vps.succeed(f"{A} -o /dev/null -w '%{{http_code}} %{{redirect_url}}' -d csrf={csrf} -d email=Shared@tompedia.jp -d note=vm-test http://127.0.0.1:3004/t/tompedia/deny")
        assert deny.startswith("303 "), deny
        assert psql("SELECT tenant_id || ' ' || email || ' ' || created_by FROM mca_deny_email") == "tompedia shared@tompedia.jp admin"
        assert psql("SELECT detail->>'email' FROM mca_audit WHERE action = 'deny_email_added'") == "shared@tompedia.jp"
        assert "shared@tompedia.jp" in vps.succeed(f"{A} http://127.0.0.1:3004/t/tompedia")
        # Only addresses of the tenant's domain; oriom (no Google) has no deny list.
        vps.succeed(f"{A} -d csrf={csrf} -d email=x@gmail.com http://127.0.0.1:3004/t/tompedia/deny")
        assert psql("SELECT count(*) FROM mca_deny_email") == "1"
        assert vps.succeed(f"{A} -o /dev/null -w '%{{http_code}}' -d csrf={csrf} -d email=x@tompedia.jp http://127.0.0.1:3004/t/oriom/deny") == "404"
        # Without the session's CSRF token nothing changes.
        assert vps.succeed(f"{A} -o /dev/null -w '%{{http_code}}' -d csrf=wrong -d email=y@tompedia.jp http://127.0.0.1:3004/t/tompedia/deny") == "403"
        assert psql("SELECT count(*) FROM mca_deny_email") == "1"

    with subtest("the app uses its own non-superuser database role"):
        # The superuser's DB_URL (and its password) is not in the app container (review A1).
        env = vps.succeed("timeout 60 podman inspect mc-whitelist-auth --format '{{range .Config.Env}}{{println .}}{{end}}'")
        assert "test-db-password" not in env and "whitelist_auth" not in env, env
        assert "DB_URL=postgresql://mca_app@mc-whitelist-db.ts.home.arpa:5432/defaultdb?sslmode=disable" in env, env
        assert psql("SELECT rolsuper OR rolcreatedb OR rolcreaterole FROM pg_roles WHERE rolname = 'mca_app'") == "f"
        owners = psql("SELECT DISTINCT pg_get_userbyid(relowner) FROM pg_class WHERE relname LIKE 'mca%' AND relkind = 'r'")
        assert owners == "mca_app", owners
        users = psql("SELECT DISTINCT usename FROM pg_stat_activity WHERE datname = 'defaultdb' AND usename <> 'whitelist_auth'")
        assert users == "mca_app", users

    with subtest("restart keeps data"):
        vps.succeed("systemctl restart podman-mc-whitelist-auth.service")
        wait_ready()
        assert psql("SELECT max(version) FROM mca_schema_version") == "2"
        assert psql("SELECT count(*) FROM mca_deny_email") == "1"
        _, r = authz({"uuid": PLAYER, "username": "Alice", "host": "mc.oriom.dev"})
        assert r["code"] == code

    with subtest("memory"):
        print(vps.execute("timeout 60 ${podman} stats --no-stream --format '{{.Name}} {{.MemUsage}}'")[1])
  '';
}
