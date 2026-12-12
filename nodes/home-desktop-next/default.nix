# home-desktop-next: the new home-desktop, built from the generic node image on
# desktop-1 (nodes/README.md). It takes over the off-host backup receiver and the
# dashboard agent from home-desktop, and is planned as the k3s server
# (orchestrator) later, so it holds a post-quantum age identity of its own.
# Its Hyper-V VM is kytos-home-desktop; the node takes the name home-desktop after
# the cut-over (nodes/README.md, "Names").
#
# The first boot runs the generic image (`.#node-image-hyperv`); this
# configuration is deployed over the tailnet once the registration PR is merged:
#   - nodes/home-desktop-next/bundle.json  (bin/node-bundle.sh; owner checks the fingerprint)
#   - .sops.yaml: the bundle's age recipient for containers/backup-receiver, then
#     `sops updatekeys containers/backup-receiver/secrets.yaml` by the owner
{ ... }:
{
  imports = [
    ../_base
    ../../containers/backup-receiver
    ../../containers/cluster-dashboard
  ];

  oriom.node = {
    name = "home-desktop-next";
    ipv4 = { address = "10.250.0.3"; gateway = "10.250.0.1"; };
    secretsHolder = true;
  };

  # The node's own post-quantum age identity (nodes/_base/identity.nix), not one
  # derived from the SSH host key as on home-desktop.
  sops.age = {
    keyFile = "/var/lib/sops-nix/key.txt";
    sshKeyPaths = [ ];
    generateKey = false;
  };
  sops.gnupg.sshKeyPaths = [ ];

  # Metrics for the dashboard on kagoya-vps (pulled over tailscale0:9925).
  services.cluster-dashboard.agent = {
    enable = true;
    listenTailnet = true;
  };
}
