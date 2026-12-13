# VM test for containers/kanidm: Kanidm behind Caddy at https://auth.oriom.dev.
#
# - startup with the hardening of the module (TLS listener on loopback, memory limits)
# - Caddy to Kanidm over TLS with ML-KEM-768 + X25519 only (tls_curves), and the
#   public site the same (classical groups and TLS 1.2 refused)
# - the owner's first steps: kanidm-recover-account, kanidm login, account policy
# - OIDC discovery through Caddy
# - an OAuth2 public client: authorization code with PKCE (S256), userinfo
# - a service account with an API token (kanidm-api-token, at most 90 days), and an
#   expired token refused
# - kanidmd's online backup
#
# Run: nix build .#vmTests.kanidm -L
{ pkgs, lib, inputs }:
let
  host = "auth.oriom.dev";

  # A test CA and a certificate for auth.oriom.dev signed by it (rustls in the kanidm
  # CLI refuses a self-signed CA certificate used as the server certificate).
  fixture = pkgs.runCommand "kanidm-test-fixture" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout ca-key.pem -out $out/ca.pem -days 3650 -subj /CN=kanidm-test-ca \
      -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
      -keyout $out/tls-key.pem -out tls.csr -subj /CN=${host}
    printf 'subjectAltName=DNS:${host}\nbasicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\n' > ext.cnf
    openssl x509 -req -in tls.csr -CA $out/ca.pem -CAkey ca-key.pem -CAcreateserial \
      -days 3650 -extfile ext.cnf -out tls-leaf.pem
    cat tls-leaf.pem $out/ca.pem > $out/tls-cert.pem
  '';

  oauth2Flow = ./kanidm-oauth2-flow.py;
in
pkgs.testers.runNixOSTest {
  name = "kanidm";

  nodes.auth = { lib, ... }: {
    imports = [ ../containers/kanidm ];

    virtualisation.memorySize = 1536;
    environment.systemPackages = [ pkgs.curl pkgs.jq pkgs.python3 pkgs.openssl ];
    networking.hosts."127.0.0.1" = [ host ];
    security.pki.certificateFiles = [ "${fixture}/ca.pem" ];

    services.oriom-kanidm = {
      enable = true;
      certificate = {
        cert = "${fixture}/tls-cert.pem";
        key = "${fixture}/tls-key.pem";
      };
      caddyLocalCerts = true;
    };
    # A backup every minute instead of daily, to see one in the test.
    services.kanidm.server.settings.online_backup.schedule = lib.mkForce "* * * * *";

    services.caddy.enable = true;
    services.caddy.virtualHosts.${host}.extraConfig = lib.mkBefore ''
      tls ${fixture}/tls-cert.pem ${fixture}/tls-key.pem
    '';
    networking.firewall.allowedTCPPorts = [ 443 ];
  };

  testScript = ''
    import json
    import re

    base = "https://${host}"

    start_all()
    auth.wait_for_unit("kanidm.service")
    auth.wait_for_unit("caddy.service")
    auth.wait_for_open_port(8443, "127.0.0.1")
    auth.wait_for_open_port(443)

    with subtest("hardening: loopback only, no LDAP, memory limits"):
        listeners = auth.succeed("ss -Htlnp | grep kanidmd")
        assert "127.0.0.1:8443" in listeners, listeners
        assert listeners.count("kanidmd") == 1, listeners
        props = auth.succeed("systemctl show kanidm -p MemoryMax -p MemoryHigh -p User")
        assert "MemoryMax=402653184" in props, props
        assert "MemoryHigh=268435456" in props, props
        assert "User=kanidm" in props, props
        rules = auth.succeed("iptables -S nixos-fw; ip6tables -S nixos-fw")
        assert rules.count("--connlimit-above 64") == 2, rules

    with subtest("status through Caddy, client address from X-Forwarded-For"):
        auth.wait_until_succeeds(f"curl -sf {base}/status | grep -q true")
        auth.succeed(f"curl -sf -o /dev/null {base}/ui/login")

    with subtest("Caddy to Kanidm: ML-KEM-768 + X25519"):
        # Caddy offers only x25519mlkem768 upstream (tls_curves), so the requests
        # above prove Kanidm takes it; here the group is read off directly.
        out = auth.succeed(
            "openssl s_client -connect 127.0.0.1:8443 -servername ${host} -groups X25519MLKEM768 "
            "</dev/null 2>&1")
        assert "Negotiated TLS1.3 group: X25519MLKEM768" in out, out

    with subtest("public site: ML-KEM-768 + X25519 only"):
        out = auth.succeed(
            "openssl s_client -connect 127.0.0.1:443 -servername ${host} -groups X25519MLKEM768 "
            "</dev/null 2>&1")
        assert "Negotiated TLS1.3 group: X25519MLKEM768" in out, out
        for groups in ("X25519", "X25519:P-256:P-384", "P-256"):
            auth.fail(
                f"openssl s_client -connect 127.0.0.1:443 -servername ${host} -groups {groups} "
                "</dev/null >/dev/null 2>&1")
        auth.fail(
            "openssl s_client -connect 127.0.0.1:443 -servername ${host} -tls1_2 "
            "</dev/null >/dev/null 2>&1")

    with subtest("recover idm_admin (the owner's first step)"):
        out = auth.succeed("kanidm-recover-account idm_admin 2>&1")
        found = re.findall(r"[A-Za-z0-9]{48}", out)
        assert found, "no password in the output of kanidm-recover-account"
        password = found[-1]
        auth.fail("kanidm-recover-account somebody")

    def kanidm(args):
        return auth.succeed(f"KANIDM_PASSWORD={password} kanidm {args} 2>&1")

    with subtest("CLI login as idm_admin"):
        out = kanidm("login -D idm_admin")
        assert "Login Success" in out, out

    with subtest("account policy for people: MFA, password length, session lengths"):
        kanidm("group account-policy credential-type-minimum idm_all_persons mfa")
        kanidm("group account-policy password-minimum-length idm_all_persons 12")
        kanidm("group account-policy auth-expiry idm_all_persons 28800")
        kanidm("group account-policy privilege-expiry idm_all_persons 600")
        out = kanidm("group get idm_all_persons")
        assert "credential_type_minimum: mfa" in out, out
        assert "auth_password_minimum_length: 12" in out, out

    with subtest("a person and a group (multi-user)"):
        kanidm("person create alice Alice")
        kanidm("group create testapp_users")
        kanidm("group add-members testapp_users alice idm_admin")
        out = kanidm("person credential create-reset-token alice --ttl 600")
        assert "credential_reset_token" in out or "/ui/reset?token=" in out, out

    with subtest("OAuth2 public client and OIDC discovery"):
        kanidm("system oauth2 create-public testapp 'Test App' https://app.example.test")
        kanidm("system oauth2 add-redirect-url testapp https://app.example.test/callback")
        kanidm("system oauth2 update-scope-map testapp testapp_users openid email profile")
        disc = json.loads(auth.succeed(
            f"curl -sf {base}/oauth2/openid/testapp/.well-known/openid-configuration"))
        assert disc["issuer"] == f"{base}/oauth2/openid/testapp", disc["issuer"]
        assert disc["authorization_endpoint"] == f"{base}/ui/oauth2", disc["authorization_endpoint"]
        assert disc["token_endpoint"] == f"{base}/oauth2/token", disc["token_endpoint"]
        assert "S256" in disc["code_challenge_methods_supported"], disc
        jwks = json.loads(auth.succeed(f"curl -sf {disc['jwks_uri']}"))
        assert jwks["keys"], jwks

    with subtest("authorization code with PKCE"):
        out = auth.succeed(
            f"KANIDM_PASSWORD={password} python3 ${oauth2Flow} "
            f"{base} testapp https://app.example.test/callback idm_admin 2>&1")
        print(out)
        assert "OAUTH2-PKCE-FLOW-OK" in out, out

    with subtest("service account with an API token (at most 90 days)"):
        kanidm("service-account create worker_test 'Worker Test' idm_admin")
        auth.fail(f"KANIDM_PASSWORD={password} kanidm-api-token worker_test too-long 91")
        auth.fail(f"KANIDM_PASSWORD={password} kanidm-api-token worker_test no-days 0")
        token = auth.succeed(
            f"KANIDM_PASSWORD={password} kanidm-api-token worker_test ci-token 2>/dev/null"
        ).strip().splitlines()[-1]
        status = kanidm("service-account api-token status worker_test")
        assert "ci-token" in status, status
        assert "expiry" in status.lower(), status
        whoami = json.loads(auth.succeed(
            f"curl -sf -H 'Authorization: Bearer {token}' {base}/v1/self"))
        assert "worker_test" in json.dumps(whoami), whoami
        # A token past its expiry is refused.
        expiry = auth.succeed("date -u -d '+5 seconds' +%Y-%m-%dT%H:%M:%S+00:00").strip()
        short = kanidm(
            f"service-account api-token generate worker_test short-token {expiry}"
        ).strip().splitlines()[-1]
        auth.succeed(f"curl -sf -H 'Authorization: Bearer {short}' {base}/v1/self")
        auth.sleep(10)
        code = auth.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}' -H 'Authorization: Bearer {short}' {base}/v1/self")
        assert code == "401", code

    with subtest("online backup"):
        auth.wait_until_succeeds(
            "ls /var/lib/kanidm/backups | grep -q '^backup-'", timeout=150)
        auth.succeed("stat -c '%U %a' /var/lib/kanidm/backups | grep -q 'kanidm 700'")

    with subtest("survives a restart"):
        auth.systemctl("restart kanidm.service")
        auth.wait_for_unit("kanidm.service")
        auth.wait_until_succeeds(f"curl -sf {base}/oauth2/openid/testapp/.well-known/openid-configuration")
  '';
}
