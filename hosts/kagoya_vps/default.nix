{ inputs, ... }:
let
  # The VPS's public addresses (A/AAAA and PTR of mail.oriom.dev). Used for the
  # interface, the IPv6 source route and the mail server's source addresses.
  publicIPv4 = "133.18.180.180";
  publicIPv6 = "2406:8c00:0:3462:133:18:180:180";
in
{
  imports = [
    ../common
    ./disko.nix
    ../../containers/backup
    ../../containers/headscale
    ../../containers/caddy
    ../../containers/cluster-hello
    ../../containers/jpost-api
    ../../containers/mc-whitelist-auth
    ../../containers/omni-tcp-probe
    ../../containers/mosimo-pds
    ../../containers/happyview
    ../../containers/mosimo-web
    ../../containers/mosimo-gov-web
    ../../containers/cluster-dashboard
    ../../containers/oriom-dev
    ../../containers/timep-ingest
    ../../containers/timep-app
    ../../containers/mail
    ../../containers/kanidm
  ];

  services.cluster-hello.enable = true;
  services.jpost-api = {
    enable = true;
    # Not secret: the API host and the OAuth client ID (sent with the secret).
    apiHost = "api.da.pf.japanpost.jp";
    clientId = "3502f0f97efd4c7784607a5e7835f85c";
  };
  services.mc-whitelist-auth = {
    enable = true;
    # Public by design: the browser sees it in the Google sign-in redirect.
    googleClientId = "205510288085-h030vngte12k1c7m0goqb1sbrc4dev1l.apps.googleusercontent.com";
  };
  services.mosimo-pds.enable = true;
  services.happyview.enable = true; # with its BSAF sidecar
  services.mosimo-web.enable = true;
  services.mosimo-gov-web.enable = true;
  # Resource dashboard, reachable only as svc:dashboard from tag:host/tag:mobile devices.
  services.cluster-dashboard.enable = true;
  services.cluster-dashboard.tailscale.enable = true;
  # Registered; the spent one-time auth key is not needed (owner, 2026-12-13).
  services.cluster-dashboard.tailscale.authKey = false;
  # oriom.dev: HTTP/0.9–3 and CoAP (UDP 5683).
  services.oriom-dev.enable = true;
  # timep data collector: outbound HTTPS only, nothing published. List secrets in
  # services.timep-ingest.secrets once their values are in its secrets.yaml.
  services.timep-ingest.enable = true;
  # timep web app on 127.0.0.1:3030, with the collector on its `timep` network,
  # published at https://timep.oriom.dev (CNAME to oriom.dev) by Caddy. List
  # services.timep-app.secrets = [ "internal-key" ] once it is in its secrets.yaml.
  services.timep-app.enable = true;
  services.timep-app.public = true;
  # Mail (Stalwart), stage 2: receives oriom.dev directly once its MX points to
  # mail.oriom.dev (owner's decision, 2026-12-11; README). Opens 25 and 465 (owner's
  # OK, 2026-12-11).
  services.oriom-mail.enable = true;
  services.oriom-mail.directInbound = true;
  services.oriom-mail.secrets = [ "dkim-rsa" "dkim-ed25519" "admin-password-hash" "client-secret" ];
  # DKIM keys rotated 2026-12-13 (s2027r/s2027e published by the owner). The
  # s2026r/s2026e TXT records stay until signatures made with them have expired.
  services.oriom-mail.dkimSelectors = { rsa = "s2027r"; ed25519 = "s2027e"; };
  # No copy to the owner's Gmail (owner's decision, 2026-12-13): Gmail rate-limited the
  # copies as unsolicited (421 UnsolicitedRateLimitError). To turn it back on: add
  # copy-to (the address) to secrets.yaml and to the list above, and set this to true.
  services.oriom-mail.gmailCopy.enable = false;
  # A regular admin account exists in Stalwart (owner, 2026-12-11). 0.15 only; 1.x has
  # no fallback admin (admin-password-hash is its recovery administrator).
  services.oriom-mail.fallbackAdmin = false;
  # Webadmin on the Tailscale tailnet (svc:mail-admin; owner's OK, 2026-12-11, tailnet
  # only).
  services.oriom-mail.adminTailnet.enable = true;
  # Registered; the spent one-time auth key is not needed (owner, 2026-12-13).
  services.oriom-mail.adminTailnet.authKey = false;
  # IMAP for mail clients on 993, implicit TLS 1.3 only, public (owner's decision,
  # 2026-12-11). Accounts use TOTP, so only app passwords work there (README).
  services.oriom-mail.imap.enable = true;
  # oriom-gmail-import for the one-time import of the mail Cloudflare forwarded to
  # Gmail (owner runs it; README "Import from Gmail").
  services.oriom-mail.gmailImport.enable = true;
  # Stalwart 1.x, stage 3 (owner's OK, 2026-12-13): oriom-mail-migrate and vandelay, to
  # archive the export dump ahead of the switch. Reads the dump only; 0.15 is untouched
  # (README "Moving 0.15 → 1.x").
  services.oriom-mail.migration.enable = true;
  # Stalwart 1.x, stage 4 (the switch): 1.x keeps its data in /var/lib/stalwart-v1; the
  # 0.15 data in /var/lib/stalwart stays for a rollback. The recovery administrator
  # admin takes the hash in admin-password-hash. Unknown oriom.dev addresses go to
  # the owner's primary address me@oriom.dev (an address of the account oriom from
  # 0.15; README "Moving 0.15 → 1.x").
  services.oriom-mail.version = "1";
  services.oriom-mail.v1.catchAllAddress = "me@oriom.dev";
  services.oriom-mail.sourceAddresses = {
    ipv4 = publicIPv4;
    ipv6 = publicIPv6;
  };
  # IPv6 delivery first, IPv4 as fallback (PTR, AAAA and SPF in place; SPF, DKIM and
  # DMARC pass at Gmail, checked 2026-12-11).
  services.oriom-mail.outboundIPv6 = true;
  # Webmail at https://mail.oriom.dev/ (gitlab.com/oriom/webmail, phase 1): the static
  # files plus POST /api/oauth and /auth/token through Caddy. Deploy only after the
  # owner's OK (new public paths).
  services.oriom-mail.webmail.enable = true;
  services.oriom-mail.webmail.package = inputs.webmail.packages.x86_64-linux.webmail;
  # Stages 5 and 6 (owner's OK, 2026-12-13): the webmail signs in on Kanidm's pages
  # through the gateway at /session/* (client oriom-mail, client-secret), and Stalwart
  # takes Kanidm as its directory: the account password no longer works for Basic
  # (IMAP, SMTP); app passwords and the recovery administrator do (README "Sign-in with
  # Kanidm"). Rolling back to the generation before restores Stalwart's own directory.
  services.oriom-mail.v1.oidc = {
    enable = true;
    issuerUrl = "https://auth.oriom.dev/oauth2/openid/oriom-mail";
    audiences = [ "oriom-mail" ];
  };
  services.oriom-mail.session.enable = true;
  # Kanidm (OIDC / OAuth2 identity provider) at https://auth.oriom.dev; public with the
  # owner's OK (2026-12-12). First steps on the host: reports/kanidm-setup-2026-12-12.md.
  services.oriom-kanidm.enable = true;
  # Temporary: remove after the external connectivity investigation (see its README).
  services.omni-tcp-probe.enable = true;

  sops.age.keyFile = "/var/lib/sops-nix/key.txt";
  # Only the post-quantum key in key.txt (2026-12-13): no age or GPG key derived from
  # the SSH host keys, like home-desktop.
  sops.age.sshKeyPaths = [ ];
  sops.gnupg.sshKeyPaths = [ ];

  networking = {
    hostName = "kagoya-vps";
    useDHCP = false;
    interfaces.enp3s0.ipv4.addresses = [
      { address = publicIPv4; prefixLength = 23; }
      { address = "10.150.11.1"; prefixLength = 24; }
    ];
    interfaces.enp3s0.ipv6.addresses = [
      { address = publicIPv6; prefixLength = 64; }
    ];
    defaultGateway = "133.18.180.1";
    defaultGateway6 = {
      address = "2406:8c00:0:3462::1";
      interface = "enp3s0";
      source = publicIPv6;
    };
    # KAGOYA routes only the assigned static IPv6 address. SLAAC and temporary
    # (privacy) addresses get no replies, but the kernel chose them as source, so
    # outgoing IPv6 failed (checked 2026-12-11: ping/curl -6 time out; the same with
    # -I <static address> works). Keep the static address as the only global one.
    tempAddresses = "disabled";
    nameservers = [ "1.1.1.1" "1.0.0.1" ];
    firewall = {
      allowedTCPPorts = [ 22 80 443 ];
      allowedUDPPorts = [ 443 ];
    };
  };

  # 2.9 GiB RAM and no swap: compressed swap absorbs build and restart spikes
  # instead of invoking the OOM killer on a stateful service.
  zramSwap.enable = true;

  # No SLAAC address on enp3s0 (see networking above); router advertisements are
  # still accepted for the on-link route. Existing SLAAC/temporary addresses go
  # away at the next reboot (or `ip -6 addr flush dev enp3s0 mngtmpaddr`).
  boot.kernel.sysctl."net.ipv6.conf.enp3s0.autoconf" = 0;

  boot.loader = {
    systemd-boot.enable = true;
    efi.canTouchEfiVariables = true;
  };
  boot.initrd.availableKernelModules = [ "virtio_pci" "virtio_blk" ];

  # Keep 10 generations of the rollback profile too (lib/vps uses only its newest).
  # lib/vps roots every system a deployment needs (candidate, transaction and
  # rollback profiles), so the GC takes no lock; it only defers to a transaction
  # that is still fresh.
  oriom.nixGenerationGc = {
    profiles = [
      "/nix/var/nix/profiles/system"
      "/nix/var/nix/profiles/oriom-deploy-rollback"
    ];
    transactionFile = "/home/operator/.local/state/oriom-vps/transaction";
  };

  users.users.operator = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB4uhy8T5GnGe+G53esadrdShscQvJruH+Gwa53WxCEm desktop1"
      "restrict ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB/lEksFJK7AcZQMKRi2sYcQiPPs0puCe8o9cBXrxZnt desktop1 wsl-ubuntu"
    ];
  };
  users.users.yoyochinese = {
    isNormalUser = true;
    extraGroups = [ "systemd-journal" ];
    # No SSH key for now (owner, 2026-12-13): the old keys were removed until new ones
    # are made. Re-grant by adding the new public keys here:
    #   openssh.authorizedKeys.keys = [ "ssh-ed25519 AAAA… yoyochinese" ];
    # (or ssh-mldsa44-ed25519). The client must offer a post-quantum key exchange
    # (modules/ssh.nix): OpenSSH 8.5 or later.
  };
  security.sudo.wheelNeedsPassword = false;

  system.stateVersion = "26.05";
}
