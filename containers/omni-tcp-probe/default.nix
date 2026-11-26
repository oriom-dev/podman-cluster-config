{ config, lib, ... }:
let
  cfg = config.services.omni-tcp-probe;
  port = 9682;
  unit = "podman-omni-tcp-probe";
in
{
  # Temporary raw TCP diagnostic endpoint for checking whether external devices can
  # reach this host. It intentionally bypasses HTTP-only Caddy. See README.md.
  options.services.omni-tcp-probe.enable =
    lib.mkEnableOption "temporary public receive-only TCP probe on port ${toString port}";

  config = lib.mkIf cfg.enable {
    # One rule opens the port in both iptables and ip6tables.
    networking.firewall.allowedTCPPorts = [ port ];

    # systemd owns the public listeners on IPv4 and IPv6 and hands them to the
    # container (socket activation). Podman publishes no port, so this does not
    # need IPv6 on the Podman network (netavark would then turn on host-wide IPv6
    # forwarding, which stops this host accepting router advertisements). The
    # container runs with --network=none and still logs the real client address.
    # This is a deliberate public listener outside cluster.containerPolicy, which
    # only checks published ports; the exception is reviewed here, next to the
    # firewall rule.
    systemd.sockets.${unit} = {
      description = "Public TCP listeners for the temporary Omni probe";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "0.0.0.0:${toString port}" "[::]:${toString port}" ];
      # Separate v4 and v6 sockets, so IPv4 peers are logged as plain addresses
      # rather than ::ffff:-mapped ones.
      socketConfig.BindIPv6Only = "ipv6-only";
    };

    virtualisation.oci-containers.containers.omni-tcp-probe = {
      image = "docker.io/library/python:3.13-alpine@sha256:1e1f6334529d1fb26a2ef619d7cffb30a7c7d7cc1cc7338ebee283a58d1aeaca";
      cmd = [ "python" "-u" "/app/probe.py" ];
      volumes = [ "${./probe.py}:/app/probe.py:ro" ];
      environment = {
        PYTHONDONTWRITEBYTECODE = "1";
        PYTHONUNBUFFERED = "1";
        REQUIRE_SOCKET_ACTIVATION = "1";
      };
      extraOptions = [
        "--network=none"
        "--read-only"
        "--user=65534:65534"
        "--cap-drop=ALL"
        "--security-opt=no-new-privileges"
        "--pids-limit=32"
        "--memory=64m"
        "--cpus=0.25"
        "--log-driver=journald"
      ];
    };

    systemd.services.${unit} = {
      requires = [ "${unit}.socket" ];
      after = [ "${unit}.socket" ];
      serviceConfig = {
        LogRateLimitIntervalSec = "30s";
        LogRateLimitBurst = 200;
      };
    };
  };
}
