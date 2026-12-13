# Guards for virtualisation.oci-containers on every host.
#
# At evaluation time:
# - Host ports bind to loopback; Caddy or Tailscale is the way in. A module that must
#   listen publicly lists its container in `oriom.containerPolicy.publicPortContainers`
#   next to the firewall rule, so the exception is reviewed where it is introduced.
# - No two containers publish the same host port.
# - Registry images are pinned by digest; `localhost/` images are built from this
#   repository with a content-derived tag (lib/local-image.nix).
#
# At run time (the published-port filter, `oriom.containerPolicy.portFilter`):
# Podman (Netavark) DNATs a published port in nat PREROUTING, so a connection to it
# is forwarded to the container and never meets the NixOS firewall's INPUT rules
# (tests/podman-runtime.nix shows it). The filter drops every forwarded packet of a
# DNATed connection into a Podman bridge (`portFilter.interfaces`: Netavark's
# default names podman0, podman1, ...) whose original destination port is not one
# of the declared public ports: the non-loopback `ports` of the containers in
# `publicPortContainers`. A port Podman publishes on 0.0.0.0 without that
# declaration (a hand-run `podman run -p`, a `--publish` in extraOptions, a later
# module) is unreachable from outside.
#
# Not affected: loopback-published ports (127.0.0.1 is DNATed in nat OUTPUT and
# never forwarded, so Caddy still reaches them), container-to-container traffic on
# a Podman network and container egress (neither is DNATed), the host's own
# services and tailscale (INPUT, the NixOS firewall's job), and DNAT that leaves
# through any other interface. k3s's Service DNAT goes out of cni0, flannel or
# tailscale0 (a ClusterIP to the API server on another node), so it is out of
# scope; tests/k3s-stage0.nix failed when the filter covered every interface. A
# Podman network with a custom bridge name (`--interface-name`) is filtered only
# once that name is added to `portFilter.interfaces`.
#
# Placement follows nodes/_base/egress.nix: own chains in the mangle table, jumped
# to from mangle FORWARD. That hook runs before Netavark's accepting forward rules
# (its own nftables table with Podman 6; NETAVARK_FORWARD in filter FORWARD with
# the iptables driver). Netavark adds nothing to mangle FORWARD, and a DROP there
# is final whatever accepts later. The chains are loaded with one
# `iptables-restore --noflush` from the firewall's extraCommands, so a firewall
# reload replaces them atomically. They stay when the firewall stops (fail closed).
#
#   journalctl -k --grep oriom-dnat-drop                # what was dropped
#   iptables -t mangle -L oriom-dnat -v -n              # counters per allowed port
#   (iptables -S prints --ctproto as a number: 6 tcp, 17 udp)
{ config, lib, ... }:
let
  cfg = config.oriom.containerPolicy;
  pf = cfg.portFilter;
  containers = config.virtualisation.oci-containers.containers;

  # "[ip:]hostPort:containerPort[/proto]" -> { ip, hostPort, proto, explicitHostPort }
  # A spec with the container port only gets a random host port from Podman.
  parsePort = spec:
    let
      protoParts = lib.splitString "/" spec;
      proto = if builtins.length protoParts > 1 then lib.last protoParts else "tcp";
      body = builtins.head protoParts;
      v6 = builtins.match "\\[([^]]*)]:([^:]*):(.*)" body;
      parts = lib.splitString ":" body;
    in
    if v6 != null then { ip = builtins.elemAt v6 0; hostPort = builtins.elemAt v6 1; inherit proto; explicitHostPort = true; }
    else if builtins.length parts == 3 then { ip = builtins.elemAt parts 0; hostPort = builtins.elemAt parts 1; inherit proto; explicitHostPort = builtins.elemAt parts 1 != ""; }
    else if builtins.length parts == 2 then { ip = ""; hostPort = builtins.elemAt parts 0; inherit proto; explicitHostPort = true; }
    else { ip = ""; hostPort = body; inherit proto; explicitHostPort = false; };

  isLoopback = ip: lib.hasPrefix "127." ip || ip == "::1" || ip == "localhost";

  published = lib.concatLists (lib.mapAttrsToList
    (name: c: map (spec: (parsePort spec) // { inherit name spec; }) c.ports)
    containers);

  nonLoopback = builtins.filter
    (p: !(isLoopback p.ip) && !(builtins.elem p.name cfg.publicPortContainers))
    published;

  byHostPort = lib.groupBy (p: "${p.hostPort}/${p.proto}") published;
  conflicts = lib.filterAttrs
    (_: ps: builtins.length (lib.unique (map (p: p.name) ps)) > 1)
    byHostPort;

  unpinned = lib.filterAttrs
    (_: c: !(lib.hasPrefix "localhost/" c.image) && !(lib.hasInfix "@sha256:" c.image))
    containers;

  # The allowlist: what the declarations publish beyond loopback.
  allowed = builtins.filter
    (p: !(isLoopback p.ip) && builtins.elem p.name cfg.publicPortContainers)
    published;
  randomHostPort = builtins.filter (p: !p.explicitHostPort) allowed;

  isV6 = ip: lib.hasInfix ":" ip;
  anyAddress = ip: ip == "" || ip == "0.0.0.0" || ip == "::";
  forFamily = v6: builtins.filter
    (p: if v6 then p.ip == "" || isV6 p.ip else !(isV6 p.ip))
    allowed;

  allowRule = p:
    "-A oriom-dnat -m conntrack --ctproto ${p.proto}"
    + lib.optionalString (!(anyAddress p.ip)) " --ctorigdst ${p.ip}"
    + " --ctorigdstport ${builtins.replaceStrings [ "-" ] [ ":" ] p.hostPort}"
    + " -m comment --comment \"${p.name} ${p.spec}\" -j RETURN";

  rules = v6: ''
    *mangle
    :oriom-dnat - [0:0]
    :oriom-dnat-drop - [0:0]
    -A oriom-dnat-drop -m limit --limit 6/minute --limit-burst 20 -j LOG --log-prefix "oriom-dnat-drop: " --log-level 4
    -A oriom-dnat-drop -j DROP
    ${lib.concatMapStringsSep "\n" allowRule (forFamily v6)}
    -A oriom-dnat -j oriom-dnat-drop
    COMMIT
  '';

  load = cmd: v6: ''
    ${cmd}-restore -w --noflush <<'EOF'
    ${rules v6}
    EOF
  '' + lib.concatMapStrings (i: ''
    ${cmd} -w -t mangle -C FORWARD -o ${i} -m conntrack --ctstate DNAT -j oriom-dnat 2>/dev/null \
      || ${cmd} -w -t mangle -I FORWARD 1 -o ${i} -m conntrack --ctstate DNAT -j oriom-dnat
  '') pf.interfaces;
in
{
  options.oriom.containerPolicy = {
    publicPortContainers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Containers allowed to publish host ports on non-loopback addresses. Their
        non-loopback ports are the published-port filter's allowlist.
      '';
    };

    portFilter = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Drop forwarded DNAT traffic (Podman's published ports) whose original
          destination port is not declared by a container in publicPortContainers.
        '';
      };
      interfaces = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "podman+" ];
        description = ''
          Podman bridges (iptables `-o` syntax): DNAT traffic forwarded into them is
          filtered. Changing the list leaves the old jumps in place until the next boot.
        '';
      };
      allowed = lib.mkOption {
        type = lib.types.listOf lib.types.attrs;
        readOnly = true;
        default = allowed;
        defaultText = lib.literalMD "the non-loopback ports of publicPortContainers";
        description = "The generated allowlist (for review: `nix eval .#nixosConfigurations.<host>.config.oriom.containerPolicy.portFilter.allowed`).";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = nonLoopback == [ ];
        message = "containers publish non-loopback ports without an exception: "
          + lib.concatMapStringsSep ", " (p: "${p.name} (${p.spec})") nonLoopback;
      }
      {
        assertion = conflicts == { };
        message = "host ports published by more than one container: "
          + lib.concatStringsSep ", " (lib.mapAttrsToList
            (port: ps: "${port} <- ${lib.concatMapStringsSep "," (p: p.name) ps}") conflicts);
      }
      {
        assertion = unpinned == { };
        message = "container images must be pinned by @sha256 digest: "
          + lib.concatStringsSep ", " (lib.mapAttrsToList (n: c: "${n} (${c.image})") unpinned);
      }
      {
        assertion = !pf.enable || randomHostPort == [ ];
        message = "public container ports need an explicit host port for the published-port filter: "
          + lib.concatMapStringsSep ", " (p: "${p.name} (${p.spec})") randomHostPort;
      }
      {
        assertion = !pf.enable || (config.networking.firewall.enable && !config.networking.nftables.enable);
        message = "oriom.containerPolicy.portFilter needs the iptables firewall (networking.firewall without nftables).";
      }
    ];

    networking.firewall.extraCommands = lib.mkIf pf.enable (''
      # oriom.containerPolicy.portFilter (modules/container-policy.nix)
    '' + load "iptables" false
    + lib.optionalString config.networking.enableIPv6 (load "ip6tables" true));
  };
}
