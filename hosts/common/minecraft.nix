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
        # The OAuth client ID is public; its secret is in sops as
        # mc-auth-google-client-secret-tompedia.
        clientId = "194313007287-clgvt3dtdjaijt0bekpm5j4sli3gkfho.apps.googleusercontent.com";
        hostedDomain = "tompedia.jp";
        # Shared or group-like accounts that must not sign in are kept on the admin page
        # (mc-whitelist-auth README), not here.
      };
      renewal = { month = 4; day = 1; };
      # No lobby (memory, above): players land on the main server.
      defaultServer = "tompedia-main";
    };
  };

  # Logical servers, all on home-desktop (containers/mc-paper). Memory, measured
  # 2026-12-11: home-desktop has 7.76 GiB with 7.32 GiB available and no swap, so the
  # four servers of the first plan (2 lobbies of 1 GiB + 2 mains of 2.5 GiB = 7 GiB)
  # would not fit. As the owner decided for that case, tompedia has no lobby and lands
  # on its main server; oriom's lobby is a small flat world. Total 5.8 GiB of limits.
  # The ports are on the tailnet address, reachable only from Velocity on kagoya-vps.
  oriom.minecraft.servers = {
    oriom-lobby = {
      tenants = [ "oriom" ];
      role = "lobby";
      node = "home-desktop";
      port = 25601;
      memory = "768m";
      motd = "Oriom lobby";
      properties = {
        level-type = "minecraft:flat";
        generator-settings = builtins.toJSON {
          layers = [
            { block = "minecraft:bedrock"; height = 1; }
            { block = "minecraft:dirt"; height = 2; }
            { block = "minecraft:grass_block"; height = 1; }
          ];
          biome = "minecraft:plains";
        };
        gamemode = "adventure";
        force-gamemode = true;
        difficulty = "peaceful";
        spawn-monsters = false;
        pvp = false;
        view-distance = 4;
        simulation-distance = 4;
        spawn-protection = 64;
      };
    };
    oriom-main = { tenants = [ "oriom" ]; role = "main"; node = "home-desktop"; port = 25602; memory = "2560m"; motd = "Oriom"; };
    tompedia-main = { tenants = [ "tompedia" ]; role = "main"; node = "home-desktop"; port = 25612; memory = "2560m"; motd = "Tompedia"; };
  };

  # The owner accepted the Minecraft EULA (https://aka.ms/MinecraftEULA) on 2026-12-11.
  oriom.minecraft.acceptEula = true;

  # Velocity on the VPS, IPv4 and IPv6 (dual stack). Published on the Internet with the
  # owner's OK (2026-12-11); it only listens once its secrets are in.
  oriom.minecraft.proxy = {
    node = "kagoya-vps";
    port = 25565;
    openFirewall = true;
  };
}
