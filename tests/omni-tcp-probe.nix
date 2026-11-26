# omni-tcp-probe: clients reach port 9682 over IPv4 and IPv6, and journald records
# each payload with the client's real address.
#
#   nix build .#checks.x86_64-linux.omni-tcp-probe -L
#
# The production module runs unchanged, with the firewall on; only the registry
# image is swapped for an offline one with Python.
{ pkgs, lib, ... }:
let
  image = pkgs.dockerTools.buildImage {
    name = "localhost/omni-tcp-probe-test";
    tag = "test";
    copyToRoot = pkgs.buildEnv {
      name = "omni-tcp-probe-test-env";
      paths = [ pkgs.python3 ];
      pathsToLink = [ "/bin" ];
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "omni-tcp-probe";

  nodes.server = {
    imports = [ ../modules/container-policy.nix ../containers/omni-tcp-probe ];
    services.omni-tcp-probe.enable = true;
    virtualisation.podman.enable = true;
    virtualisation.oci-containers.containers.omni-tcp-probe = {
      image = lib.mkForce "localhost/omni-tcp-probe-test:test";
      imageFile = image;
    };
    networking.firewall.enable = true;
  };

  nodes.client = { pkgs, ... }: {
    environment.systemPackages = [ pkgs.netcat-openbsd ];
  };

  testScript = ''
    import json

    def address(machine, family):
        info = json.loads(machine.succeed("ip -j addr show dev eth1"))
        return next(a["local"] for a in info[0]["addr_info"]
                    if a["family"] == family and a["scope"] == "global")

    def events():
        out = server.succeed("journalctl -u podman-omni-tcp-probe.service -o cat --no-pager")
        return [json.loads(line) for line in out.splitlines() if line.startswith("{")]

    start_all()
    server.wait_for_unit("podman-omni-tcp-probe.socket")
    server.wait_for_unit("podman-omni-tcp-probe.service")
    server.wait_until_succeeds(
        "journalctl -u podman-omni-tcp-probe.service -o cat | grep -F '\"event\": \"listen\"'")

    with subtest("systemd listens on IPv4 and IPv6; the container has no network"):
        listen = next(e for e in events() if e["event"] == "listen")
        assert listen["socket_activated"] is True, listen
        assert sorted(map(tuple, listen["addresses"])) == [("0.0.0.0", 9682), ("::", 9682)], listen
        server.succeed("ss -Htln 'sport = :9682' | grep -F '0.0.0.0:9682'")
        server.succeed("ss -Htln 'sport = :9682' | grep -F '[::]:9682'")
        server.succeed("test \"$(podman inspect omni-tcp-probe --format '{{.HostConfig.NetworkMode}}')\" = none")

    server4, server6 = address(server, "inet"), address(server, "inet6")
    client4, client6 = address(client, "inet"), address(client, "inet6")
    client.wait_until_succeeds(f"ping -c1 -W1 {server6}")

    for family, target, peer in [("v4", server4, client4), ("v6", server6, client6)]:
        with subtest(f"IPv{family[1]} client is captured with its own address"):
            marker = f"OMNI-PROBE-TEST-{family}\n"
            client.succeed(f"printf '{marker.strip()}\\n' | nc -N -w 5 {target} 9682")

            def captured(_):
                by_id = {}
                for e in events():
                    by_id.setdefault(e.get("connection"), []).append(e)
                for conn in by_id.values():
                    connect = [e for e in conn if e["event"] == "connect"]
                    data = "".join(e["hex"] for e in conn if e["event"] == "data")
                    if connect and connect[0]["peer"][0] == peer and data == marker.encode().hex():
                        return any(e["event"] == "disconnect" for e in conn)
                return False

            retry(captured)

    with subtest("a crashed container gets the same listeners back"):
        server.succeed("podman kill omni-tcp-probe")
        server.wait_until_succeeds("test \"$(journalctl -u podman-omni-tcp-probe.service -o cat | grep -cF '\"event\": \"listen\"')\" -ge 2", timeout=120)
        client.succeed(f"printf 'AFTER-RESTART\\n' | nc -N -w 5 {server6} 9682")
        retry(lambda _: any(e.get("hex") == b"AFTER-RESTART\n".hex() for e in events()))
  '';
}
