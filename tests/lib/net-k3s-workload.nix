# Images and manifests for tests/net-isolation.nix.
#
# The workload is declared once (`services`: where each Deployment runs;
# `edges`: who may open connections to whom) and the NetworkPolicies are
# generated from it, two per edge: egress on the client, ingress on the server.
# Moving a service means changing its `node` only; the policies select Pods by
# label, so they do not change.
{ pkgs, lib }:
let
  serve = pkgs.writeShellScriptBin "serve" ''
    # :8000 answers HTTP with "<pod> <node> from <peer address>"; :8001 streams 2 MB.
    socat TCP4-LISTEN:8001,fork,reuseaddr SYSTEM:'head -c 2000000 /dev/zero' &
    exec socat TCP4-LISTEN:8000,fork,reuseaddr SYSTEM:reply
  '';
  reply = pkgs.writeShellScriptBin "reply" ''
    # Read the request head (or EOF from a raw TCP probe), then answer.
    while IFS= read -r -t 2 line; do [ -z "''${line%$'\r'}" ] && break; done
    body="$POD_NAME $NODE_NAME from $SOCAT_PEERADDR"
    printf 'HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\n\r\n%s\n' \
      $(( ''${#body} + 1 )) "$body"
  '';

  # Fixed ClusterIP for web-a, so Caddy can reach it without cluster DNS.
  webAClusterIP = "10.43.100.10";

  services = {
    web-a = { node = "ingress"; clusterIP = webAClusterIP; };
    api-b = { node = "worker"; };
    db-c = { node = "ingress"; };
    other-d = { node = "worker"; };
  };

  edges = [
    { from = "web-a"; to = "api-b"; ports = [ 8000 8001 ]; } # ingress -> worker
    { from = "api-b"; to = "db-c"; ports = [ 8000 ]; } # worker -> ingress
    # Caddy is a principal like any other: an edge from it is what publishes a service.
    { from = "caddy"; to = "web-a"; ports = [ 8000 ]; }
    { from = "caddy"; to = "api-b"; ports = [ 8000 ]; }
  ];

  toYAML = docs: lib.concatMapStringsSep "\n---\n" builtins.toJSON docs;

  appLabel = app: { matchLabels = { inherit app; }; };
  tcpPorts = map (port: { protocol = "TCP"; inherit port; });

  edgePolicies = lib.concatMap (e: [
    {
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = { name = "edge-${e.from}-to-${e.to}-egress"; namespace = "apps"; };
      spec = {
        podSelector = appLabel e.from;
        policyTypes = [ "Egress" ];
        egress = [{ to = [{ podSelector = appLabel e.to; }]; ports = tcpPorts e.ports; }];
      };
    }
    {
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = { name = "edge-${e.from}-to-${e.to}-ingress"; namespace = "apps"; };
      spec = {
        podSelector = appLabel e.to;
        policyTypes = [ "Ingress" ];
        ingress = [{ from = [{ podSelector = appLabel e.from; }]; ports = tcpPorts e.ports; }];
      };
    }
  ]) edges;

  basePolicies = [
    {
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = { name = "default-deny"; namespace = "apps"; };
      spec = { podSelector = { }; policyTypes = [ "Ingress" "Egress" ]; };
    }
    {
      # Names resolve for everyone; reachability is what the edges decide.
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = { name = "allow-dns"; namespace = "apps"; };
      spec = {
        podSelector = { };
        policyTypes = [ "Egress" ];
        egress = [{
          to = [{
            namespaceSelector.matchLabels."kubernetes.io/metadata.name" = "kube-system";
            podSelector.matchLabels.k8s-app = "kube-dns";
          }];
          ports = [ { protocol = "UDP"; port = 53; } { protocol = "TCP"; port = 53; } ];
        }];
      };
    }
    {
      # The public side of the entry point.
      apiVersion = "networking.k8s.io/v1";
      kind = "NetworkPolicy";
      metadata = { name = "caddy-public"; namespace = "apps"; };
      spec = {
        podSelector = appLabel "caddy";
        policyTypes = [ "Ingress" ];
        ingress = [{ from = [{ ipBlock.cidr = "0.0.0.0/0"; }]; ports = tcpPorts [ 80 ]; }];
      };
    }
  ];

  fieldEnv = name: path: { inherit name; valueFrom.fieldRef.fieldPath = path; };

  deployment = name: { node, schedulerName ? null, replicas ? 1, ... }: {
    apiVersion = "apps/v1";
    kind = "Deployment";
    metadata = { inherit name; namespace = "apps"; };
    spec = {
      inherit replicas;
      selector = appLabel name;
      template = {
        metadata.labels.app = name;
        spec = {
          containers = [{
            name = "app";
            image = imageRef;
            imagePullPolicy = "Never";
            command = [ "/bin/tini" "--" "/bin/serve" ];
            env = [ (fieldEnv "POD_NAME" "metadata.name") (fieldEnv "NODE_NAME" "spec.nodeName") ];
            resources.limits.memory = "32Mi";
          }];
        } // (if schedulerName == null
          then { nodeSelector."kubernetes.io/hostname" = node; }
          else { inherit schedulerName; });
      };
    };
  };

  service = name: { clusterIP ? null, ... }: {
    apiVersion = "v1";
    kind = "Service";
    metadata = { inherit name; namespace = "apps"; };
    spec = {
      selector.app = name;
      ports = [
        { name = "http"; port = 8000; }
        { name = "bulk"; port = 8001; }
      ];
    } // lib.optionalAttrs (clusterIP != null) { inherit clusterIP; };
  };

  caddyfile = ''
    {
      admin off
      auto_https off
    }
    http://a.test {
      reverse_proxy web-a.apps.svc.cluster.local:8000
    }
    http://a-ip.test {
      reverse_proxy ${webAClusterIP}:8000
    }
    http://b.test {
      reverse_proxy api-b.apps.svc.cluster.local:8000
    }
    # Routed, but no edge from caddy: the NetworkPolicy keeps these private.
    http://c.test {
      reverse_proxy db-c.apps.svc.cluster.local:8000
    }
    http://d.test {
      reverse_proxy other-d.apps.svc.cluster.local:8000
    }
  '';

  caddy = [
    {
      apiVersion = "v1";
      kind = "ConfigMap";
      metadata = { name = "caddy"; namespace = "apps"; };
      data.Caddyfile = caddyfile;
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = { name = "caddy"; namespace = "apps"; };
      spec = {
        selector = appLabel "caddy";
        template = {
          metadata.labels.app = "caddy";
          spec = {
            nodeSelector."kubernetes.io/hostname" = "ingress";
            containers = [{
              name = "caddy";
              image = caddyImageRef;
              imagePullPolicy = "Never";
              ports = [{ containerPort = 80; hostPort = 80; protocol = "TCP"; }];
              env = [
                { name = "XDG_DATA_HOME"; value = "/data"; }
                { name = "XDG_CONFIG_HOME"; value = "/data"; }
              ];
              volumeMounts = [
                { name = "config"; mountPath = "/etc/caddy"; }
                { name = "data"; mountPath = "/data"; }
              ];
              resources.limits.memory = "64Mi";
            }];
            volumes = [
              { name = "config"; configMap.name = "caddy"; }
              { name = "data"; emptyDir = { }; }
            ];
          };
        };
      };
    }
  ];

  imageRef = "test.local/net:local";
  caddyImageRef = "test.local/caddy:local";
in
{
  inherit imageRef caddyImageRef webAClusterIP services edges;

  # Also the pause image (the entrypoint just sleeps).
  image = pkgs.dockerTools.buildImage {
    name = "test.local/net";
    tag = "local";
    copyToRoot = pkgs.buildEnv {
      name = "net-test-image-env";
      paths = with pkgs; [ tini bashInteractive coreutils socat getent serve reply ];
    };
    config.Entrypoint = [ "/bin/tini" "--" "/bin/sleep" "inf" ];
  };

  # CoreDNS under the name the k3s 1.35 manifest asks for. The full airgap bundle
  # took over 20 minutes to import on a slow host, and CoreDNS (with our image as
  # pause) is the only system image this test needs.
  corednsImage = pkgs.dockerTools.buildImage {
    name = "docker.io/rancher/mirrored-coredns-coredns";
    tag = "1.14.1";
    copyToRoot = pkgs.buildEnv { name = "coredns-image-env"; paths = [ pkgs.coredns ]; };
    config.Entrypoint = [ "/bin/coredns" ];
  };

  caddyImage = pkgs.dockerTools.buildImage {
    name = "test.local/caddy";
    tag = "local";
    copyToRoot = pkgs.buildEnv { name = "caddy-image-env"; paths = [ pkgs.caddy ]; };
    config.Entrypoint = [ "/bin/caddy" "run" "--config" "/etc/caddy/Caddyfile" "--adapter" "caddyfile" ];
  };

  # Workloads first (no policy yet, so the test can show the paths work),
  # then the policies.
  workloads = pkgs.writeText "workloads.yaml" (toYAML (
    [{ apiVersion = "v1"; kind = "Namespace"; metadata.name = "apps"; }]
    ++ lib.mapAttrsToList deployment services
    ++ lib.mapAttrsToList service services
    ++ caddy
  ));
  policies = pkgs.writeText "policies.yaml" (toYAML (basePolicies ++ edgePolicies));

  # Two replicas that only the dummy scheduler may place.
  placed = pkgs.writeText "placed.yaml" (toYAML [
    (deployment "placed" { node = null; schedulerName = "dummy-scheduler"; replicas = 2; })
  ]);
}
