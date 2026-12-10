{ pkgs, ... }:
{
  # Native Caddy is the only public HTTP(S) entry point. Each service module adds its
  # own `services.caddy.virtualHosts.<domain>` next to the container it fronts.
  services.caddy.enable = true;

  # caddy-l4 lets :80 hand connections that are not HTTP/1.x (HTTP/0.9 for oriom.dev)
  # to another listener; everything else is served by Caddy exactly as before.
  # Pinned to the release whose go.mod accepts nixpkgs' Caddy (2.11.9); bump them together.
  services.caddy.package = pkgs.caddy.withPlugins {
    plugins = [ "github.com/mholt/caddy-l4@v0.1.0" ];
    hash = "sha256-Hl6ujmnMZAtiUWkJIFxSIko9J21FbB74DAyeNK+M0BE=";
  };

  # Every site: a client must send its request headers within 5 s (slow-header
  # clients would otherwise hold upstream slots, e.g. timep-app's per-client limit).
  # No read_body: large uploads to the PDS take longer than any short body timeout.
  services.caddy.globalConfig = ''
    servers {
      timeouts {
        read_header 5s
      }
    }
  '';
}
