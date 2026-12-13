# Images and manifests for tests/net-isolation.nix (and the images, CoreDNS and
# helpers for tests/k3s-stage0.nix).
#
# The workload is declared once (`services`: where each Deployment runs;
# `edges`: who may open connections to whom) and the NetworkPolicies are
# generated from it, two per edge: egress on the client, ingress on the server.
# Moving a service means changing its `node` only; the policies select Pods by
# label, so they do not change.
#
# dnsForward: upstream resolvers for names outside the cluster (CoreDNS
# `forward`). Empty: no forwarding, as in net-isolation (no internet).
{ pkgs, lib, dnsForward ? [ ] }:
let
  serve = pkgs.writeShellScriptBin "serve" ''
    # :8000 answers HTTP with "<pod> <node> from <peer address>"; :8001 streams 2 MB.
    # IPv4 and, where the Pod has IPv6 (tests/k3s-stage1-dualstack.nix), IPv6
    # listeners of their own, so an IPv4 peer is never shown as ::ffff:a.b.c.d.
    socat TCP4-LISTEN:8001,fork,reuseaddr SYSTEM:'head -c 2000000 /dev/zero' &
    socat TCP6-LISTEN:8001,fork,reuseaddr,ipv6only=1 SYSTEM:'head -c 2000000 /dev/zero' 2>/dev/null &
    socat TCP6-LISTEN:8000,fork,reuseaddr,ipv6only=1 SYSTEM:reply 2>/dev/null &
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

  deployment = name: { node, schedulerName ? null, replicas ? 1, namespace ? "apps", ... }: {
    apiVersion = "apps/v1";
    kind = "Deployment";
    metadata = { inherit name namespace; };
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

  service = name: { clusterIP ? null, namespace ? "apps", ... }: {
    apiVersion = "v1";
    kind = "Service";
    metadata = { inherit name namespace; };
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

  # A namespace without policies, for probing the hosts themselves from Pods.
  probes = {
    probe-w = { node = "worker"; namespace = "probe"; };
    probe-i = { node = "ingress"; namespace = "probe"; };
  };

  # Cluster DNS, replacing the one bundled with k3s (`--disable coredns`), so the
  # image name and its content come from the same nixpkgs and do not depend on
  # the k3s version. One replica per node (required anti-affinity), and the
  # Service answers from the node's own replica (internalTrafficPolicy Local):
  # ingress keeps resolving names when the worker, and the API server with it,
  # is gone; the kubernetes plugin serves from its last synced state.
  corednsImageRef = "test.local/coredns:local";
  dnsLabels = { k8s-app = "kube-dns"; };
  corefile = ''
    .:53 {
        errors
        health :8080
        ready :8181
        kubernetes cluster.local in-addr.arpa ip6.arpa {
            pods insecure
            fallthrough in-addr.arpa ip6.arpa
        }
        ${lib.optionalString (dnsForward != [ ]) "forward . ${lib.concatStringsSep " " dnsForward}"}
        cache 30
        loop
        reload
        loadbalance
    }
  '';
  coredns = [
    { apiVersion = "v1"; kind = "ServiceAccount"; metadata = { name = "coredns"; namespace = "kube-system"; }; }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRole";
      metadata.name = "test:coredns";
      rules = [
        { apiGroups = [ "" ]; resources = [ "endpoints" "services" "pods" "namespaces" ]; verbs = [ "list" "watch" ]; }
        { apiGroups = [ "discovery.k8s.io" ]; resources = [ "endpointslices" ]; verbs = [ "list" "watch" ]; }
      ];
    }
    {
      apiVersion = "rbac.authorization.k8s.io/v1";
      kind = "ClusterRoleBinding";
      metadata.name = "test:coredns";
      roleRef = { apiGroup = "rbac.authorization.k8s.io"; kind = "ClusterRole"; name = "test:coredns"; };
      subjects = [{ kind = "ServiceAccount"; name = "coredns"; namespace = "kube-system"; }];
    }
    {
      apiVersion = "v1";
      kind = "ConfigMap";
      metadata = { name = "coredns"; namespace = "kube-system"; };
      data.Corefile = corefile;
    }
    {
      apiVersion = "apps/v1";
      kind = "Deployment";
      metadata = { name = "coredns"; namespace = "kube-system"; labels = dnsLabels; };
      spec = {
        replicas = 2;
        selector.matchLabels = dnsLabels;
        template = {
          metadata.labels = dnsLabels;
          spec = {
            serviceAccountName = "coredns";
            priorityClassName = "system-cluster-critical";
            dnsPolicy = "Default";
            affinity.podAntiAffinity.requiredDuringSchedulingIgnoredDuringExecution = [{
              labelSelector.matchLabels = dnsLabels;
              topologyKey = "kubernetes.io/hostname";
            }];
            containers = [{
              name = "coredns";
              image = corednsImageRef;
              imagePullPolicy = "Never";
              args = [ "-conf" "/etc/coredns/Corefile" ];
              ports = [
                { name = "dns"; containerPort = 53; protocol = "UDP"; }
                { name = "dns-tcp"; containerPort = 53; protocol = "TCP"; }
              ];
              readinessProbe.httpGet = { path = "/ready"; port = 8181; };
              livenessProbe.httpGet = { path = "/health"; port = 8080; };
              resources.limits.memory = "64Mi";
              volumeMounts = [{ name = "config"; mountPath = "/etc/coredns"; readOnly = true; }];
            }];
            volumes = [{ name = "config"; configMap.name = "coredns"; }];
          };
        };
      };
    }
    {
      apiVersion = "v1";
      kind = "Service";
      metadata = { name = "kube-dns"; namespace = "kube-system"; labels = dnsLabels; };
      spec = {
        clusterIP = "10.43.0.10"; # k3s's default --cluster-dns
        selector = dnsLabels;
        internalTrafficPolicy = "Local";
        ports = [
          { name = "dns"; port = 53; protocol = "UDP"; }
          { name = "dns-tcp"; port = 53; protocol = "TCP"; }
        ];
      };
    }
  ];

  imageRef = "test.local/net:local";
  caddyImageRef = "test.local/caddy:local";
in
{
  inherit imageRef caddyImageRef webAClusterIP services edges coredns;
  inherit deployment service toYAML appLabel tcpPorts basePolicies;
  corednsVersion = pkgs.coredns.version;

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

  # k3s's airgap bundle is not used (it took over 20 minutes to import on a slow
  # host); our own CoreDNS above is the only system image this test needs.
  corednsImage = pkgs.dockerTools.buildImage {
    name = "test.local/coredns";
    tag = "local";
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
    ++ [{ apiVersion = "v1"; kind = "Namespace"; metadata.name = "probe"; }]
    ++ lib.mapAttrsToList deployment probes
  ));
  policies = pkgs.writeText "policies.yaml" (toYAML (basePolicies ++ edgePolicies));

  # Two replicas that only the dummy scheduler may place.
  placed = pkgs.writeText "placed.yaml" (toYAML [
    (deployment "placed" { node = null; schedulerName = "dummy-scheduler"; replicas = 2; })
  ]);
}
