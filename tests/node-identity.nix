# The generic node (nodes/_base) from first boot to a pending tailnet member.
#
#   nix build .#vmTests.node-identity -L
#
# Three VMs: `headscale`, `node` (nodes/_base/node.nix with test overrides) and
# `admin` (the management terminal, tag:admin). The test plays desktop-1: it writes
# the Hyper-V KVP pool the way hv_kvp_daemon would after provision.ps1. Checks:
#   - first boot waits for the KVP name, then makes the SSH host key (0600), a
#     post-quantum age identity (0400, secrets holders only) and a public bundle
#     whose fingerprint matches lib/node-bundle.nix and the console (issue.d)
#   - the IPv4 address comes from KVP
#   - the node joins with the one-time key from KVP as tag:pending, refuses nothing
#     else, and a reboot keeps keys, fingerprint and tailnet membership
#   - admin (tag:admin) logs in over the tailnet with an ML-DSA-44+Ed25519 key and
#     ML-KEM key exchange, sees the node's ML-DSA-44+Ed25519 host key when it asks,
#     and a classical key exchange is refused; the node (tag:pending) cannot reach admin; SSH is closed
#     outside the tailnet
#   - the blank data disk becomes btrfs, is not reformatted later, and snapper keeps
#     restorable snapshots within the configured limits
#   - sops-nix decrypts a secret encrypted to the node's PQ age recipient
{ pkgs, lib, inputs, ... }:
let
  nodeBundle = import ../lib/node-bundle.nix { inherit lib; };

  tls = pkgs.runCommand "headscale-test-tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    openssl req -x509 -newkey rsa:2048 -sha256 -days 365 -nodes \
      -out cert.pem -keyout key.pem -subj '/CN=headscale' \
      -addext "subjectAltName=DNS:headscale"
    mkdir -p $out && cp cert.pem key.pem $out
  '';

  # The production policy, so the committed tag:admin and tag:pending rules are
  # what is tested.
  policy = ../containers/headscale/acl.hujson;

  # Test-only management key (OpenSSH >= 10.6 name for the PQ hybrid type).
  adminKey = pkgs.runCommand "admin-mldsa-key" { nativeBuildInputs = [ pkgs.openssh ]; } ''
    mkdir $out
    ssh-keygen -q -t mldsa44-ed25519 -N "" -C admin-test -f $out/id
  '';

  secretValue = "pq-sealed-test-value";
in
pkgs.testers.runNixOSTest {
  name = "node-identity";

  nodes = {
    headscale = {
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

    node = { config, lib, ... }: {
      imports = [
        ../nodes/_base/node.nix
        inputs.sops-nix.nixosModules.sops
      ];
      virtualisation = {
        memorySize = 1536;
        # vdb: the blank data disk (found, as on Hyper-V: the largest blank disk);
        # vdc: stands in for the old ext4 `data` disk, blank until the test formats it.
        emptyDiskImages = [ 1024 256 ];
        # The test VM replaces fileSystems with its own; add the data mount back.
        fileSystems."/srv/data" = config.oriom.node.dataDisk.fileSystem;
      };
      security.pki.certificateFiles = [ "${tls}/cert.pem" ];

      oriom.node = {
        loginServer = "https://headscale";
        kvp.pool = "/var/lib/test-kvp/pool0";
        # The KVP address goes on a dummy NIC; eth1 carries the test network.
        interface = "kvp0";
        dataDisk = {
          keep = { hourly = 2; };
          minAgeSeconds = 0;
        };
      };
      boot.kernelModules = [ "dummy" ];
      systemd.services.test-kvp0 = {
        wantedBy = [ "node-kvp-network.service" ];
        before = [ "node-kvp-network.service" ];
        serviceConfig = { Type = "oneshot"; RemainAfterExit = true; };
        path = [ pkgs.iproute2 ];
        script = "ip link show kvp0 || ip link add kvp0 type dummy";
      };

      users.users.operator.openssh.authorizedKeys.keyFiles = [ "${adminKey}/id.pub" ];

      # A secret the test encrypts to the node's own PQ age recipient at run time.
      sops = {
        validateSopsFiles = false;
        useSystemdActivation = true;
        age = { keyFile = "/var/lib/sops-nix/key.txt"; sshKeyPaths = [ ]; generateKey = false; };
        gnupg.sshKeyPaths = [ ];
        secrets.pq-test = {
          sopsFile = "/var/lib/test-secrets/pq.yaml";
          format = "yaml";
          key = "value";
        };
      };
      environment.systemPackages = [ pkgs.btrfs-progs pkgs.jq ];
    };

    admin = {
      security.pki.certificateFiles = [ "${tls}/cert.pem" ];
      services.tailscale.enable = true;
      environment.systemPackages = with pkgs; [ openssh socat sops jq netcat ];
    };
  };

  testScript = ''
    import base64, hashlib, json

    def kvp_pool(items):
        data = b""
        for k, v in items.items():
            data += k.encode().ljust(512, b"\0") + v.encode().ljust(2048, b"\0")
        return base64.b64encode(data).decode()

    def write_kvp(items):
        node.succeed("install -d -m 0700 /var/lib/test-kvp")
        node.succeed(f"echo {kvp_pool(items)} | base64 -d > /var/lib/test-kvp/pool0.tmp && mv /var/lib/test-kvp/pool0.tmp /var/lib/test-kvp/pool0")

    def fingerprint(b):
        canonical = f"oriom-node-bundle-v1\nname={b['name']}\nssh={b['ssh_host_key']}\nage={b['age_recipient']}\n"
        h = hashlib.sha256(canonical.encode()).hexdigest()[:24]
        return "-".join(h[i:i + 4] for i in range(0, 24, 4))

    # The Python fingerprint above is the one lib/node-bundle.nix computes.
    sample = {"name": "n", "ssh_host_key": "ssh-ed25519 AAAA", "age_recipient": "age1pq1x"}
    t.assertEqual(fingerprint(sample), "${nodeBundle.fingerprint { name = "n"; ssh_host_key = "ssh-ed25519 AAAA"; age_recipient = "age1pq1x"; }}")

    start_all()
    headscale.wait_for_unit("headscale")
    headscale.wait_for_open_port(443)

    with subtest("first boot waits for the KVP items before making keys"):
        # Network (network-online.target, hence tailscaled) and keys wait for KVP.
        node.wait_until_succeeds("journalctl -u node-identity.service | grep -q 'waiting for the KVP item oriom-node-name'", timeout=300)
        node.fail("test -e /etc/ssh/ssh_host_ed25519_key")
        # Nothing else waits for the name: the console logs in and says why, and the
        # blank data disk is already formatted and mounted (the largest blank disk).
        node.wait_for_unit("getty@tty1.service")
        node.succeed("grep -q 'waiting for its name' /run/issue.d/50-node-identity.issue")
        node.wait_for_unit("srv-data.mount")
        t.assertEqual(node.succeed("blkid -p -o value -s LABEL /dev/vdb").strip(), "node-data")
        t.assertEqual(node.succeed("blkid -p -o value -s TYPE /dev/vdc || true").strip(), "")
        node.succeed("systemctl show -p ActiveState --value node-identity.service | grep -qx activating")
        items = {
            "oriom-node-name": "node-test",
            "oriom-ipv4": "10.250.0.3/24",
            "oriom-gateway": "10.250.0.1",
            "oriom-secrets-holder": "1",
        }
        write_kvp(items)
        node.wait_for_unit("node-identity.service", timeout=120)
        node.wait_for_unit("sshd.service")

    with subtest("keys: modes, PQ age identity, a public bundle"):
        t.assertEqual(node.succeed("stat -c %a /etc/ssh/ssh_host_ed25519_key").strip(), "600")
        t.assertEqual(node.succeed("stat -c %a /var/lib/sops-nix/key.txt").strip(), "400")
        node.succeed("grep -q '^AGE-SECRET-KEY-PQ-1' /var/lib/sops-nix/key.txt")
        bundle = json.loads(node.succeed("cat /var/lib/node-identity/bundle.json"))
        print(json.dumps(bundle, indent=2))
        t.assertEqual(bundle["name"], "node-test")
        t.assertTrue(bundle["age_recipient"].startswith("age1pq1"), bundle["age_recipient"])
        t.assertTrue(bundle["ssh_host_key"].startswith("ssh-ed25519 "))
        raw = node.succeed("cat /var/lib/node-identity/bundle.json")
        for secret_marker in ["PRIVATE", "AGE-SECRET-KEY"]:
            t.assertNotIn(secret_marker, raw)
        t.assertEqual(bundle["fingerprint"], fingerprint(bundle))
        node.succeed(f"grep -q '{bundle['fingerprint']}' /run/issue.d/50-node-identity.issue")
        t.assertEqual(node.succeed("stat -c %a /var/lib/node-identity/bundle.json").strip(), "644")

    with subtest("the IPv4 address comes from KVP"):
        node.wait_for_unit("tailscaled.service")
        node.wait_for_unit("node-kvp-network.service")
        node.succeed("ip -4 addr show kvp0 | grep -q 10.250.0.3/24")

    with subtest("tag:admin joins; the node joins with the one-time KVP key as tag:pending"):
        def key(tag):
            return headscale.succeed(f"headscale preauthkeys create --tags {tag} --expiration 30m -o json | jq -r .key").strip()
        admin.wait_for_unit("tailscaled.service")
        admin.succeed(f"tailscale up --login-server=https://headscale --auth-key={key('tag:admin')} "
                      "--hostname=admin --accept-dns=false --timeout=60s")
        admin_ip = admin.succeed("tailscale ip -4").strip()
        # A refused key is not retried; a new one is picked up.
        def backend():
            return node.succeed("tailscale status --json | jq -r .BackendState").strip()
        write_kvp({**items, "oriom-join-key": "not-a-valid-key"})
        node.wait_until_succeeds("journalctl -u node-join.service | grep -q 'join key was refused'", timeout=120)
        t.assertNotEqual(backend(), "Running")
        write_kvp({**items, "oriom-join-key": key("tag:pending")})
        node.wait_until_succeeds("tailscale ip -4", timeout=180)
        node_ip = node.succeed("tailscale ip -4").strip()
        nodes = json.loads(headscale.succeed("headscale nodes list -o json"))
        me = [n for n in nodes if n["given_name"] == "node-test" or n.get("name") == "node-test"]
        t.assertEqual(len(me), 1, nodes)
        tags = me[0].get("forced_tags") or me[0].get("tags") or me[0].get("valid_tags")
        t.assertIn("tag:pending", tags, me[0])

    with subtest("admin logs in with ML-DSA-44+Ed25519 over ML-KEM; nothing else is open"):
        admin.succeed("install -m 0600 ${adminKey}/id /root/id")
        admin.wait_until_succeeds(f"nc -z -w 3 {node_ip} 22", timeout=60)
        out = admin.succeed(
            f"ssh -v -i /root/id -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new "
            f"operator@{node_ip} cat /var/lib/node-identity/bundle.json 2>/tmp/ssh.log; cat /tmp/ssh.log >&2")
        t.assertEqual(json.loads(out)["fingerprint"], bundle["fingerprint"])
        sshlog = admin.succeed("cat /tmp/ssh.log")
        t.assertIn("kex: algorithm: mlkem768x25519-sha256", sshlog)
        t.assertIn("ssh-mldsa44-ed25519", sshlog)
        # The host key the admin saw is the one in the bundle.
        seen = admin.succeed(f"ssh-keygen -F {node_ip} | grep -v '^#' | cut -d ' ' -f 2,3").strip()
        t.assertEqual(seen, bundle["ssh_host_key"])
        # The ML-DSA-44 + Ed25519 host key (not in the bundle), for a client that
        # asks for it; and no classical key exchange (modules/ssh.nix).
        node.succeed("test \"$(stat -c %a /etc/ssh/ssh_host_mldsa44_ed25519_key)\" = 600")
        out = admin.succeed(
            f"ssh -v -i /root/id -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
            f"-o HostKeyAlgorithms=ssh-mldsa44-ed25519 operator@{node_ip} true 2>&1")
        t.assertIn("kex: host key algorithm: ssh-mldsa44-ed25519", out)
        out = admin.fail(
            f"ssh -F /dev/null -i /root/id -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null "
            f"-o KexAlgorithms=curve25519-sha256 operator@{node_ip} true 2>&1")
        t.assertIn("no matching key exchange method found", out)
        # tag:pending may open nothing: not even the admin's SSH.
        admin.succeed(f"systemd-run --unit=probe socat TCP4-LISTEN:2222,bind={admin_ip},fork SYSTEM:'echo open'")
        admin.wait_for_open_port(2222, addr=admin_ip)
        node.fail(f"timeout 5 bash -c 'exec 3<>/dev/tcp/{admin_ip}/2222'")
        # No SSH outside the tailnet.
        node_eth1 = node.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        admin.fail(f"nc -z -w 3 {node_eth1} 22")

    with subtest("btrfs data disk, not reformatted on restart"):
        node.wait_for_unit("srv-data.mount")
        t.assertEqual(node.succeed("findmnt -n -o FSTYPE /srv/data").strip(), "btrfs")
        node.succeed("btrfs subvolume show /srv/data/.snapshots")
        node.succeed("echo keep > /srv/data/marker")
        node.succeed("systemctl restart data-disk-init.service")
        node.succeed("grep -q keep /srv/data/marker")
        node.succeed("journalctl -u data-disk-init.service | grep -q 'node-data exists'")
        # home-desktop's old data disk attached for the migration: label `data`, ext4.
        node.succeed("mkfs.ext4 -q -L data /dev/vdc")
        node.succeed("echo old > /tmp/old && mkdir -p /mnt/old && mount /dev/vdc /mnt/old && cp /tmp/old /mnt/old/ && umount /mnt/old")
        node.succeed("systemctl restart data-disk-init.service")
        t.assertEqual(node.succeed("blkid -o value -s TYPE /dev/vdc").strip(), "ext4")
        # A first boot with the old disk's copy already attached: no node-data yet,
        # one blank disk and one ext4 disk. Only the blank one is formatted (and
        # mounted by the unit itself), the ext4 one keeps its files.
        node.succeed("umount /srv/data && wipefs -a /dev/vdb && udevadm settle")
        node.succeed("systemctl restart data-disk-init.service")
        node.succeed("journalctl -u data-disk-init.service | grep -q 'formatting blank /dev/vdb'")
        node.wait_for_unit("srv-data.mount")
        node.succeed("btrfs subvolume show /srv/data/.snapshots")
        t.assertEqual(node.succeed("blkid -o value -s TYPE /dev/vdc").strip(), "ext4")
        node.succeed("mount -o ro /dev/vdc /mnt/old && grep -q old /mnt/old/old && umount /mnt/old")
        # With every disk in use, nothing is formatted.
        node.succeed("umount /srv/data && wipefs -a /dev/vdb && mkfs.ext4 -q /dev/vdb && udevadm settle")
        node.succeed("systemctl restart data-disk-init.service")
        node.succeed("journalctl -u data-disk-init.service | grep -q 'no blank disk'")
        t.assertEqual(node.succeed("blkid -o value -s TYPE /dev/vdb").strip(), "ext4")
        # Back to a node-data disk for the rest of the test.
        node.succeed("wipefs -a /dev/vdb && udevadm settle && systemctl restart data-disk-init.service")
        node.wait_for_unit("srv-data.mount")
        node.succeed("echo keep > /srv/data/marker")

    with subtest("snapper keeps restorable snapshots within the limits"):
        # The hourly unit makes one; the helper does not make a second within the
        # hour, so three more are made the same way by hand.
        node.succeed("systemctl start snapper-timeline.service")
        for _ in range(3):
            node.succeed("snapper -c data create --cleanup-algorithm timeline --description test")
        n_before = int(node.succeed("snapper -c data --csvout list --columns number | tail -n +2 | grep -cv '^0$'").strip())
        t.assertGreaterEqual(n_before, 4)
        node.succeed("rm /srv/data/marker")
        snap = node.succeed("snapper -c data --csvout list --columns number | tail -n 1").strip()
        node.succeed(f"grep -q keep /srv/data/.snapshots/{snap}/snapshot/marker")
        node.succeed("systemctl start snapper-cleanup.service")
        n_after = int(node.succeed("snapper -c data --csvout list --columns number | tail -n +2 | grep -cv '^0$'").strip())
        print(f"NODE-SNAPSHOTS before={n_before} after={n_after}")
        t.assertTrue(1 <= n_after <= 2, n_after)

    with subtest("sops-nix decrypts with the node's PQ age identity"):
        enc = admin.succeed(
            f"printf 'value: ${secretValue}\\n' > /tmp/pq.yaml && "
            f"sops --encrypt --age '{bundle['age_recipient']}' --input-type yaml --output-type yaml /tmp/pq.yaml | base64 -w0").strip()
        node.succeed(f"install -d -m 0700 /var/lib/test-secrets && echo {enc} | base64 -d > /var/lib/test-secrets/pq.yaml")
        node.succeed("systemctl restart sops-install-secrets.service")
        t.assertEqual(node.succeed("cat /run/secrets/pq-test").strip(), "${secretValue}")

    with subtest("a reboot keeps keys, fingerprint and the tailnet"):
        node.shutdown()
        node.start()
        node.wait_for_unit("node-identity.service")
        again = json.loads(node.succeed("cat /var/lib/node-identity/bundle.json"))
        t.assertEqual(again["fingerprint"], bundle["fingerprint"])
        t.assertEqual(again["ssh_host_key"], bundle["ssh_host_key"])
        node.wait_until_succeeds(f"tailscale ip -4 | grep -qx {node_ip}", timeout=120)
        node.wait_until_succeeds("journalctl -b -u node-join.service | grep -q 'already on the tailnet'", timeout=60)
        node.wait_for_unit("srv-data.mount")
        node.succeed("test -d /srv/data/.snapshots")
        # The old disk neither got formatted nor mounted in place of the new one.
        t.assertEqual(node.succeed("findmnt -n -o FSTYPE /srv/data").strip(), "btrfs")
        t.assertEqual(node.succeed("blkid -o value -s TYPE /dev/vdc").strip(), "ext4")
  '';
}
