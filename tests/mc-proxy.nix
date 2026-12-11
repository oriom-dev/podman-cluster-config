# mc-proxy: Velocity with the gate plugin (containers/mc-velocity) on "kagoya-vps",
# the real sign-in service behind it, and one Paper server (containers/mc-paper) on
# "home-desktop", with the real tenant registry cut down to that server.
#
#   nix build .#vmTests.mc-proxy -L
#
# Three VMs: client (VLAN 2 only), kagoya-vps (VLANs 1 and 2), home-desktop (VLANs 1
# and 2). VLAN 1 stands in for the tailnet (backendInterface = eth1); the client can
# reach home-desktop only on VLAN 2, where the game port must be closed. No Internet:
# Velocity runs in offline mode (online mode needs Mojang) and Paper's jars come from
# the Nix store. tests/lib/mc-client.py speaks the login phase of the protocol.
#
# Checked: a player without a grant is disconnected with the one-time sign-in URL of
# the tenant of the host they typed (and an unknown host is refused); a granted player
# gets in and lands on the tenant's server through modern forwarding (Paper sees the
# player's UUID); the same player is refused under another tenant's host; revoking the
# grant disconnects the connected player within the recheck interval; Paper refuses a
# direct connection that does not come through Velocity, and its port is closed on the
# non-tailnet interface; the status ping sees Velocity and the server; Velocity listens
# on IPv4 and IPv6.
{ pkgs, lib, inputs, ... }:
let
  fixture = pkgs.runCommand "mc-proxy-test-secrets"
    { nativeBuildInputs = [ pkgs.age pkgs.sops ]; } ''
    mkdir -p $out
    age-keygen -o $out/key.txt 2> /dev/null
    cat > plain.yaml <<'EOF'
    mc-whitelist-db_env: POSTGRES_PASSWORD=test-db-password
    mc-whitelist-auth_env: DB_URL=postgresql://whitelist_auth:test-db-password@mc-whitelist-db.ts.home.arpa:5432/defaultdb?sslmode=disable
    mc-auth-authz-token: test-authz-token-0123456789abcdef
    mc-velocity-forwarding-secret: testforwardingsecret0123456789abcdef
    EOF
    sops --encrypt --age "$(age-keygen -y $out/key.txt)" \
      --input-type yaml --output-type yaml plain.yaml > $out/secrets.yaml
  '';

  postgres = pkgs.dockerTools.pullImage {
    imageName = "docker.io/library/postgres";
    imageDigest = "sha256:3540c0362c809df084ffac0ae69fe794515f9de92692f02178bcdce0ef0302ac";
    hash = "sha256-Iijm2LpnCPxmUyeSax9jidnjfTqMmPDfEEjfTjgM9Ps=";
    finalImageName = "localhost/postgres-test";
    finalImageTag = "17";
  };

  vlan1 = { home-desktop = "192.168.1.2"; kagoya-vps = "192.168.1.3"; };

  common = { lib, ... }: {
    imports = [ ../hosts/common inputs.sops-nix.nixosModules.sops ];
    system.activationScripts.mcProxyTestAgeKey.text =
      "install -D -m 0400 ${fixture}/key.txt /var/lib/sops-test/key.txt";
    system.activationScripts.setupSecrets.deps = [ "mcProxyTestAgeKey" ];
    sops.age.keyFile = "/var/lib/sops-test/key.txt";
    sops.age.sshKeyPaths = [ ];
    sops.gnupg.sshKeyPaths = [ ];
    oriom.minecraft = {
      servers = lib.mkForce {
        oriom-lobby = {
          tenants = [ "oriom" ];
          role = "lobby";
          node = "home-desktop";
          port = 25601;
          memory = "768m";
          properties = {
            level-type = "minecraft:flat";
            generator-settings = builtins.toJSON {
              layers = [
                { block = "minecraft:bedrock"; height = 1; }
                { block = "minecraft:dirt"; height = 2; }
                { block = "minecraft:grass_block"; height = 1; }
              ];
              biome = "minecraft:plains";
            };
            generate-structures = false;
            view-distance = 2;
            simulation-distance = 2;
          };
        };
      };
      # tompedia's server is not part of this test.
      tenants.tompedia.defaultServer = lib.mkForce null;
      nodeAddresses = lib.mkForce vlan1;
      backendInterface = "eth1";
      acceptEula = true; # test only
      proxy = {
        onlineMode = false; # no Mojang in the VM
        openFirewall = lib.mkForce false; # refused with onlineMode = false; opened below
        recheckSeconds = 5;
      };
    };
    environment.systemPackages = [ pkgs.python3 ];
  };

  secret = name: { sopsFile = lib.mkForce "${fixture}/secrets.yaml"; };
in
pkgs.testers.runNixOSTest {
  name = "mc-proxy";

  nodes.client = { ... }: {
    virtualisation.vlans = [ 2 ];
    environment.systemPackages = [ pkgs.python3 ];
  };

  nodes.vps = { config, lib, ... }: {
    imports = [ common ../containers/mc-whitelist-auth ../containers/mc-velocity ../containers/mc-paper ];
    networking.hostName = lib.mkForce "kagoya-vps";
    virtualisation.vlans = [ 1 2 ];
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    virtualisation.cores = 2;
    # The client on VLAN 2 must reach 25565. proxy.openFirewall is refused together with
    # onlineMode = false (the assertion this test also relies on), so open it here.
    networking.firewall.allowedTCPPorts = [ 25565 ];

    services.mc-whitelist-auth = {
      enable = true;
      secrets = [ "mc-auth-authz-token" ];
    };
    virtualisation.oci-containers.containers.mc-whitelist-db = {
      image = lib.mkForce "localhost/postgres-test:17";
      imageFile = postgres;
    };
    services.mc-velocity = {
      enable = true;
      secrets = [ "mc-velocity-forwarding-secret" "mc-auth-authz-token" ];
    };
    sops.secrets = {
      mc-whitelist-db_env = secret "db";
      mc-whitelist-auth_env = secret "auth";
      mc-auth-authz-token = secret "authz";
      mc-velocity-authz-token = secret "velocity-authz";
      mc-velocity-forwarding-secret = secret "forwarding";
    };
  };

  nodes.desktop = { lib, ... }: {
    imports = [ common ../containers/mc-paper ];
    networking.hostName = lib.mkForce "home-desktop";
    virtualisation.vlans = [ 1 2 ];
    virtualisation.memorySize = 2048;
    virtualisation.diskSize = 4096;
    virtualisation.cores = 2;
    services.mc-paper = {
      enable = true;
      secrets = [ "mc-velocity-forwarding-secret" ];
    };
    sops.secrets.mc-velocity-forwarding-secret = secret "forwarding";
  };

  testScript = ''
    import hashlib, json, re, uuid

    CLIENT = "timeout 60 python3 ${./lib/mc-client.py}"
    PROXY = "192.168.2.3 25565"            # kagoya-vps on VLAN 2 (the Internet side)
    BACKEND_TAILNET = "${vlan1.home-desktop} 25601"
    BACKEND_OTHER = "192.168.2.2 25601"    # home-desktop on VLAN 2: must be closed

    def offline_uuid(name):
        h = bytearray(hashlib.md5(b"OfflinePlayer:" + name.encode()).digest())
        h[6] = (h[6] & 0x0F) | 0x30
        h[8] = (h[8] & 0x3F) | 0x80
        return str(uuid.UUID(bytes=bytes(h)))

    ALICE = offline_uuid("Alice")

    def psql(sql):
        return vps.succeed(
            "timeout 60 podman exec mc-whitelist-db psql -U whitelist_auth -d defaultdb -Atc "
            + json.dumps(sql)).strip()

    def login(vhost, name="Alice", extra=""):
        # Velocity's login-ratelimit (3 s per address) silently drops back-to-back logins.
        client.succeed("sleep 3.5")
        return client.succeed(f"{CLIENT} login {PROXY} {vhost} {name} {proto} {extra}").strip()

    def journal(machine, unit):
        return machine.succeed(f"journalctl -u {unit} --no-pager")

    start_all()
    desktop.wait_for_unit("podman-mc-oriom-lobby.service", timeout=1200)
    desktop.wait_until_succeeds(
        "journalctl -u podman-mc-oriom-lobby | grep -q 'Done ('", timeout=1200)
    vps.wait_for_unit("podman-mc-velocity.service", timeout=1200)
    vps.wait_until_succeeds("journalctl -u podman-mc-velocity | grep -q 'Done ('", timeout=600)
    vps.wait_until_succeeds("timeout 10 curl -sf http://127.0.0.1:3003/healthz", timeout=300)

    # The protocol version Paper speaks (status pings are allowed without forwarding).
    proto = json.loads(vps.succeed(f"{CLIENT} status {BACKEND_TAILNET}"))["version"]["protocol"]
    print(f"protocol {proto}")

    with subtest("the backend accepts only Velocity"):
        # Closed outside the tailnet interface: the packet is dropped.
        client.fail(f"timeout 15 python3 ${./lib/mc-client.py} status {BACKEND_OTHER}")
        # Reachable on the tailnet, but a login without Velocity's forwarding is refused.
        out = vps.succeed(f"{CLIENT} login {BACKEND_TAILNET} mc.oriom.dev Mallory {proto}")
        assert out.startswith("disconnect") and "Velocity" in out, out

    with subtest("Velocity listens on IPv4 and IPv6"):
        listening = vps.succeed("ss -ltnH 'sport = :25565'")
        assert "[::]:25565" in listening or "*:25565" in listening, listening

    with subtest("a player without a grant gets the tenant's one-time sign-in URL"):
        out = login("mc.oriom.dev")
        assert out.startswith("disconnect"), out
        m = re.search(r"https://mc\.oriom\.dev/([A-Za-z0-9]{6})", out)
        assert m, out
        assert psql(f"SELECT tenant_id FROM mca_challenge WHERE code = '{m.group(1)}'") == "oriom"
        out = login("unknown.example")
        assert out.startswith("disconnect") and "このアドレスでは参加できません" in out, out

    with subtest("a granted player gets in and lands on the tenant's server"):
        psql(
            "WITH u AS (INSERT INTO mca_user (tenant_id, kind, subject, display_name) "
            "VALUES ('oriom', 'passkey', 'vm-test', 'Alice') RETURNING id) "
            f"INSERT INTO mca_link (tenant_id, mc_uuid, mc_name, user_id) SELECT 'oriom', '{ALICE}', 'Alice', id FROM u")
        out = login("mc.oriom.dev", extra="--hold 5")
        assert out.startswith(f"success {ALICE}"), out
        vps.wait_until_succeeds(
            f"journalctl -u podman-mc-velocity | grep -q 'allowed Alice {ALICE} at mc.oriom.dev (tenant oriom)'")
        # Paper got the player through modern forwarding, with the proxy's UUID.
        desktop.wait_until_succeeds(
            f"journalctl -u podman-mc-oriom-lobby | grep -q 'UUID of player Alice is {ALICE}'", timeout=60)

    with subtest("the same player is refused under another tenant's host"):
        out = login("mc.tompedia.jp")
        assert out.startswith("disconnect") and "https://mc.tompedia.jp/" in out, out

    with subtest("revoking the grant disconnects a connected player"):
        client.succeed("sleep 3.5")
        client.succeed(
            f"systemd-run --unit held --collect sh -c '${pkgs.coreutils}/bin/timeout 150 ${pkgs.python3.interpreter} ${./lib/mc-client.py} login {PROXY} mc.oriom.dev Alice {proto} --hold 120 > /tmp/held.log 2>&1'")
        client.wait_until_succeeds("grep -q '^success' /tmp/held.log", timeout=60)
        before = journal(vps, "podman-mc-velocity").count("recheck refused Alice")
        psql(f"UPDATE mca_link SET revoked_at = now(), revoke_reason = 'admin' WHERE mc_uuid = '{ALICE}'")
        vps.wait_until_succeeds(
            f"[ $(journalctl -u podman-mc-velocity | grep -c 'recheck refused Alice {ALICE}: not_linked') -gt {before} ]",
            timeout=30)
        client.wait_until_succeeds("grep -q '^closed' /tmp/held.log", timeout=30)
        out = login("mc.oriom.dev")
        assert out.startswith("disconnect") and "https://mc.oriom.dev/" in out, out

    with subtest("status ping"):
        vps.succeed("systemctl start mc-status.service")
        status = vps.succeed("cat /run/mc-status/status")
        assert "velocity=up" in status and "oriom-lobby=up" in status, status

    with subtest("memory"):
        print(vps.execute("timeout 60 podman stats --no-stream --format '{{.Name}} {{.MemUsage}}'")[1])
        print(desktop.execute("timeout 60 podman stats --no-stream --format '{{.Name}} {{.MemUsage}}'")[1])
  '';
}
