# The Minecraft tenants and servers (schema: modules/minecraft.nix). Shared by every
# node so that the sign-in service (kagoya-vps) and, in stage C, Velocity (kagoya-vps)
# and the Paper servers (home-desktop) agree on names, tenants and addresses.
{ ... }:
{
  imports = [ ../../modules/minecraft.nix ];

  oriom.minecraft.tenants = {
    # Friends: invite code from the owner (one use, 7 days) + passkey. No expiry.
    oriom = {
      name = "Oriom";
      hosts = [ "mc.oriom.dev" ];
      methods = [ "invite-passkey" ];
      passkeyRpId = "mc.oriom.dev";
      defaultServer = "oriom-lobby";
    };

    # Circle members: a tompedia.jp Google Workspace account. Everyone signs in again
    # every April. Mail sign-in (email-otp) is added once Stalwart can send.
    tompedia = {
      name = "Tompedia";
      hosts = [ "mc.tompedia.jp" ];
      methods = [ "google-workspace" ];
      google = {
        # Set to the OAuth client ID once the owner creates it (README); the secret
        # goes in sops as mc-auth-google-client-secret-tompedia.
        clientId = null;
        hostedDomain = "tompedia.jp";
        # Shared or group-like accounts that must not sign in are kept on the admin page
        # (mc-whitelist-auth README), not here.
      };
      renewal = { month = 4; day = 1; };
      defaultServer = "tompedia-lobby";
    };
  };

  # Logical servers. They all run on home-desktop (stage C builds them); the ports are
  # on its tailnet address, reachable only from Velocity on kagoya-vps.
  oriom.minecraft.servers = {
    oriom-lobby = { tenants = [ "oriom" ]; role = "lobby"; node = "home-desktop"; port = 25601; memory = "1g"; };
    oriom-main = { tenants = [ "oriom" ]; role = "main"; node = "home-desktop"; port = 25602; memory = "2560m"; };
    tompedia-lobby = { tenants = [ "tompedia" ]; role = "lobby"; node = "home-desktop"; port = 25611; memory = "1g"; };
    tompedia-main = { tenants = [ "tompedia" ]; role = "main"; node = "home-desktop"; port = 25612; memory = "2560m"; };
  };

  # Velocity on the VPS, IPv4 and IPv6 (dual stack). The port stays closed until the
  # owner approves publishing it (stage C).
  oriom.minecraft.proxy = {
    node = "kagoya-vps";
    port = 25565;
    openFirewall = false;
  };
}
