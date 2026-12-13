{ ... }:
{
  services.headscale = {
    enable = true;
    address = "127.0.0.1";
    port = 8080;
    settings = {
      server_url = "https://headscale.oriom.dev";
      prefixes = {
        v4 = "100.64.0.0/10";
        v6 = "fd7a:115c:a1e0::/48";
      };
      dns = {
        magic_dns = true;
        base_domain = "ts.home.arpa";
        nameservers.global = [ "1.1.1.1" ];
      };
      policy.path = ./acl.hujson;
    };
  };

  # Post-quantum TLS only (owner's decision, 2026-12-13): the only clients are the
  # tailnet's tailscale daemons (Go >= 1.24 offers ML-KEM-768 + X25519; ts2021's Noise
  # rides inside). Let's Encrypt validates over HTTP-01 on port 80: the TLS-ALPN-01
  # validator would have to speak ML-KEM on 443, which nobody promises.
  services.caddy.virtualHosts."headscale.oriom.dev".extraConfig = ''
    tls {
      curves x25519mlkem768
      issuer acme {
        disable_tlsalpn_challenge
      }
    }
    reverse_proxy 127.0.0.1:8080
  '';
}
