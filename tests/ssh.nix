# modules/ssh.nix: post-quantum key exchanges only, on sshd and on the ssh client.
#
#   nix build .#vmTests.ssh -L
#
# Two VMs. `server` takes the module with NixOS's default host keys, as kagoya-vps
# does (RSA, Ed25519 and ML-DSA-44 + Ed25519, made by sshd-keygen). `legacy`
# is an sshd that offers only classical exchanges, as a third-party server would.
# Checks:
#   - a client offering ML-KEM-768 + X25519, or only sntrup761 + X25519 under either
#     name (OpenSSH 8.5-9.8 knows only the @openssh.com one), logs in
#   - a client offering only classical exchanges (curve25519, ECDH, DH) is refused
#     with "no matching key exchange method found", as Windows' bundled
#     System32 ssh.exe 9.5p2 is (Program Files' Win32-OpenSSH 10.4p1 gets in)
#   - the server presents the ML-DSA-44 + Ed25519 host key to a client that asks for
#     it, and still the Ed25519 key to a client that pinned that one
#   - the server's own ssh client refuses a server without a post-quantum exchange
{ pkgs, lib, ... }:
let
  userKey = pkgs.runCommand "ssh-test-user-key" { nativeBuildInputs = [ pkgs.openssh ]; } ''
    mkdir $out
    ssh-keygen -q -t ed25519 -N "" -C ssh-test -f $out/id
  '';

  user = {
    isNormalUser = true;
    openssh.authorizedKeys.keyFiles = [ "${userKey}/id.pub" ];
  };
in
pkgs.testers.runNixOSTest {
  name = "ssh";

  nodes = {
    server = {
      imports = [ ../modules/ssh.nix ];
      services.openssh.enable = true;
      users.users.operator = user;
    };

    legacy = {
      services.openssh = {
        enable = true;
        settings.KexAlgorithms = [ "curve25519-sha256" "ecdh-sha2-nistp256" "diffie-hellman-group14-sha256" ];
      };
      users.users.operator = user;
    };
  };

  testScript = ''
    import unittest
    t = unittest.TestCase()

    start_all()
    server.wait_for_unit("sshd.service")
    legacy.wait_for_unit("sshd.service")
    server.wait_for_open_port(22)
    legacy.wait_for_open_port(22)
    for m in (server, legacy):
        m.succeed("install -m 0600 ${userKey}/id /root/id")

    base = "-i /root/id -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
    # The VM's /etc/ssh/ssh_config is the module's on `server`, NixOS's default on
    # `legacy`: -F /dev/null takes it out when `legacy` plays a client.
    def login(kex, extra=""):
        return legacy.execute(
            f"ssh -F /dev/null -v {base} -o KexAlgorithms={kex} {extra} operator@server true 2>&1")

    with subtest("post-quantum exchanges get in"):
        for kex in ("mlkem768x25519-sha256", "sntrup761x25519-sha512",
                    "sntrup761x25519-sha512@openssh.com",
                    # An OpenSSH 8.5-9.8 client's offer: sntrup761 under the old name first.
                    "sntrup761x25519-sha512@openssh.com,curve25519-sha256"):
            code, out = login(kex)
            t.assertEqual(code, 0, out)
            t.assertIn(f"kex: algorithm: {kex.split(',')[0]}", out)

    with subtest("classical-only clients are refused"):
        for kex in ("curve25519-sha256", "curve25519-sha256@libssh.org",
                    "ecdh-sha2-nistp256", "diffie-hellman-group14-sha256",
                    "diffie-hellman-group-exchange-sha256"):
            code, out = login(kex)
            t.assertNotEqual(code, 0, out)
            t.assertIn("no matching key exchange method found", out)
        # The refusal is logged on the server, with the client's offer.
        server.succeed("journalctl -u sshd.service | grep -q 'no matching key exchange method found'")

    with subtest("ML-DSA-44 + Ed25519 host key next to the Ed25519 one"):
        server.succeed("test -s /etc/ssh/ssh_host_mldsa44_ed25519_key")
        server.succeed("test \"$(stat -c %a /etc/ssh/ssh_host_mldsa44_ed25519_key)\" = 600")
        pq = server.succeed("cut -d ' ' -f 1,2 /etc/ssh/ssh_host_mldsa44_ed25519_key.pub").strip()
        t.assertTrue(pq.startswith("ssh-mldsa44-ed25519 "), pq)
        legacy.succeed(f"echo 'server {pq}' > /root/pq_known_hosts")
        code, out = login("mlkem768x25519-sha256",
            "-o HostKeyAlgorithms=ssh-mldsa44-ed25519 -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/pq_known_hosts")
        t.assertEqual(code, 0, out)
        t.assertIn("kex: host key algorithm: ssh-mldsa44-ed25519", out)
        # A client that pinned the Ed25519 key keeps getting it.
        ed = server.succeed("cut -d ' ' -f 1,2 /etc/ssh/ssh_host_ed25519_key.pub").strip()
        legacy.succeed(f"echo 'server {ed}' > /root/ed_known_hosts")
        code, out = login("mlkem768x25519-sha256",
            "-o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/ed_known_hosts")
        t.assertEqual(code, 0, out)
        t.assertIn("kex: host key algorithm: ssh-ed25519", out)

    with subtest("the module's ssh client refuses a classical-only server"):
        server.succeed("ssh -G legacy | grep -qx 'kexalgorithms mlkem768x25519-sha256,sntrup761x25519-sha512,sntrup761x25519-sha512@openssh.com'")
        code, out = server.execute(f"ssh -v {base} operator@legacy true 2>&1")
        t.assertNotEqual(code, 0, out)
        t.assertIn("no matching key exchange method found", out)
        # The same client gets into the post-quantum server.
        server.succeed(f"ssh {base} operator@server true")
  '';
}
