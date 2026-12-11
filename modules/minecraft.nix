# Minecraft registry: the tenants (groups served from this cluster) and the logical
# servers. One declaration, read by every node:
# - containers/mc-whitelist-auth renders the tenants for the sign-in service and the
#   authorization API (which servers a tenant may join);
# - the Velocity proxy and the Paper servers (stage C, not built yet) will render their
#   forced hosts, server list and backends from the same data.
#
# Servers are named logically (`oriom-lobby`); only this registry says where one runs.
# Moving a server to another node, or later to a primary/standby pair, changes its
# entry here and nothing in the tenants (see containers/mc-whitelist-auth/README.md,
# "サーバーの登録と、あとで同期・切り替えに移す方法").
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  cfg = config.oriom.minecraft;

  tenantType = types.submodule ({ name, config, ... }: {
    options = {
      name = mkOption {
        type = types.str;
        default = name;
        description = "Display name on the sign-in pages.";
      };
      hosts = mkOption {
        type = types.nonEmptyListOf types.str;
        description = "Host names players connect with (exact match). The first is the one shown to players.";
      };
      webHost = mkOption {
        type = types.str;
        default = lib.head config.hosts;
        defaultText = lib.literalExpression "head hosts";
        description = "Host of the sign-in pages (HTTPS through Caddy).";
      };
      methods = mkOption {
        type = types.nonEmptyListOf (types.enum [ "invite-passkey" "google-workspace" "email-otp" ]);
        description = ''
          Sign-in methods; succeeding with any one of them links the player. email-otp
          is reserved until an SMTP relay (Stalwart) exists; the service refuses it.
        '';
      };
      passkeyRpId = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "WebAuthn RP ID (defaults to webHost). Keep it narrow: every site under it can use the passkeys.";
      };
      google = {
        clientId = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            OAuth client ID (public, not a secret). Its secret goes in sops as
            mc-auth-google-client-secret-<tenant>. Google sign-in shows "準備中" until both exist.
          '';
        };
        hostedDomain = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Google Workspace domain; the ID token's hd claim and the address must match it.";
        };
        denyEmails = mkOption {
          type = types.listOf types.str;
          default = [ ];
          description = "Addresses of the domain that may not sign in (shared or group-like accounts).";
        };
      };
      renewal = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            month = mkOption { type = types.ints.between 1 12; };
            day = mkOption { type = types.ints.between 1 28; };
          };
        });
        default = null;
        description = "Grants expire every year on this date (00:00 JST, 30 days of grace); null: never.";
      };
      maxAccountsPerUser = mkOption {
        type = types.ints.positive;
        default = 3;
        description = "Minecraft accounts one person may link in this tenant.";
      };
      defaultServer = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Server a player of this tenant lands on (a lobby, or the main server directly).";
      };
    };
  });

  serverType = types.submodule ({ name, ... }: {
    options = {
      tenants = mkOption {
        type = types.nonEmptyListOf types.str;
        description = "Tenants whose players may join this server.";
      };
      role = mkOption {
        type = types.enum [ "lobby" "main" ];
        description = "lobby: where players land and pick a server; main: the game itself.";
      };
      node = mkOption {
        type = types.str;
        description = "Node (hostName) that runs it. Stage C reads this; nothing runs it yet.";
      };
      port = mkOption {
        type = types.port;
        description = "Port on the node's tailnet address (allowed only from tag:ingress, stage C).";
      };
      dataDir = mkOption {
        type = types.str;
        default = "/srv/data/minecraft/${name}";
        description = "World and server data on the node (one directory per server, nothing shared).";
      };
      memory = mkOption {
        type = types.str;
        default = "2g";
        description = "Container memory limit (the JVM heap is set a little below it).";
      };
    };
  });
in
{
  options.oriom.minecraft = {
    tenants = mkOption {
      type = types.attrsOf tenantType;
      default = { };
    };
    servers = mkOption {
      type = types.attrsOf serverType;
      default = { };
    };
    proxy = {
      node = mkOption {
        type = types.str;
        default = "kagoya-vps";
        description = "Node (hostName) that runs the Velocity proxy players connect to (stage C).";
      };
      port = mkOption {
        type = types.port;
        default = 25565;
        description = ''
          Public Minecraft port. Velocity listens on it for IPv4 and IPv6 alike
          (bind "[::]:<port>" with host networking; see containers/mc-whitelist-auth/README.md).
        '';
      };
      openFirewall = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Open `port` (TCP) on `proxy.node` to the Internet, IPv4 and IPv6 (the NixOS
          firewall applies to both). A new publication: only after the owner's OK.
        '';
      };
    };
    serversOf = mkOption {
      type = types.raw;
      readOnly = true;
      default = tenant: lib.sort lib.lessThan (lib.attrNames (lib.filterAttrs (_: s: lib.elem tenant s.tenants) cfg.servers));
      description = "Function: tenant id -> names of the servers it may join.";
    };
  };

  config.networking.firewall.allowedTCPPorts =
    lib.mkIf (cfg.proxy.openFirewall && config.networking.hostName == cfg.proxy.node) [ cfg.proxy.port ];

  config.assertions =
    lib.concatLists (lib.mapAttrsToList
      (sname: s: map
        (t: {
          assertion = cfg.tenants ? ${t};
          message = "oriom.minecraft.servers.${sname}: unknown tenant ${t}";
        })
        s.tenants)
      cfg.servers)
    ++ lib.mapAttrsToList
      (tname: t: {
        assertion = t.defaultServer == null || lib.elem tname (cfg.servers.${t.defaultServer}.tenants or [ ]);
        message = "oriom.minecraft.tenants.${tname}.defaultServer must be a server of that tenant";
      })
      cfg.tenants
    ++ lib.mapAttrsToList
      (tname: t: {
        assertion = !(lib.elem "google-workspace" t.methods) || t.google.hostedDomain != null;
        message = "oriom.minecraft.tenants.${tname}: google-workspace needs google.hostedDomain";
      })
      cfg.tenants
    ++ [{
      assertion =
        let keys = lib.mapAttrsToList (_: s: "${s.node}:${toString s.port}") cfg.servers;
        in lib.length keys == lib.length (lib.unique keys);
      message = "oriom.minecraft.servers: two servers use the same node and port";
    }];
}
