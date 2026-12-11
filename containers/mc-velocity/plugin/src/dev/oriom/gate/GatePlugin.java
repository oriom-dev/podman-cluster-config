package dev.oriom.gate;

import com.google.inject.Inject;
import com.velocitypowered.api.command.CommandMeta;
import com.velocitypowered.api.event.EventTask;
import com.velocitypowered.api.event.ResultedEvent;
import com.velocitypowered.api.event.Subscribe;
import com.velocitypowered.api.event.connection.DisconnectEvent;
import com.velocitypowered.api.event.connection.LoginEvent;
import com.velocitypowered.api.event.permission.PermissionsSetupEvent;
import com.velocitypowered.api.event.player.KickedFromServerEvent;
import com.velocitypowered.api.event.player.PlayerChooseInitialServerEvent;
import com.velocitypowered.api.event.player.ServerPostConnectEvent;
import com.velocitypowered.api.event.player.ServerPreConnectEvent;
import com.velocitypowered.api.event.proxy.ProxyInitializeEvent;
import com.velocitypowered.api.permission.PermissionFunction;
import com.velocitypowered.api.permission.Tristate;
import com.velocitypowered.api.plugin.Plugin;
import com.velocitypowered.api.proxy.Player;
import com.velocitypowered.api.proxy.ProxyServer;
import com.velocitypowered.api.proxy.ServerConnection;
import com.velocitypowered.api.proxy.server.RegisteredServer;
import java.net.InetSocketAddress;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.TimeUnit;
import net.kyori.adventure.text.Component;
import net.kyori.adventure.text.format.NamedTextColor;
import org.slf4j.Logger;

/**
 * Lets a player in only when the sign-in service (containers/mc-whitelist-auth) says so,
 * and keeps every player inside the servers of their tenant.
 *
 * <ul>
 *   <li>Login: POST /v1/authorize with the player's UUID, name and the host they typed.
 *       Not allowed: disconnect with the service's message (the one-time sign-in URL).
 *       The service unreachable: disconnect (fail closed).</li>
 *   <li>First server: the tenant's default server from the answer (forced-hosts in
 *       velocity.toml say the same; this makes the answer authoritative).</li>
 *   <li>Every server switch (/server, the lobby menu): authorize again with `server`.</li>
 *   <li>Every {@code recheckSeconds}: authorize every connected player again, so a
 *       revoked, blocked or expired grant disconnects within about that time even while
 *       the player stays on one server. The service unreachable here keeps players on
 *       (they were checked at login); it is logged.</li>
 *   <li>A server that is down: "停止中" and disconnect (or back to the tenant's default
 *       server when the player was elsewhere and it is up).</li>
 *   <li>Velocity's own commands are off for players; /server and /lobby list and reach
 *       only the tenant's servers.</li>
 * </ul>
 */
@Plugin(
    id = "oriom-gate",
    name = "Oriom Gate",
    version = "1.0.0",
    description = "Tenant authorization for the Oriom Minecraft proxy",
    authors = {"oriom"})
public final class GatePlugin {
  private final ProxyServer proxy;
  private final Logger log;
  private final Settings settings;
  private final AuthzClient authz;
  /** Last allowed answer per connected player. */
  private final Map<UUID, Session> sessions = new ConcurrentHashMap<>();

  @Inject
  public GatePlugin(ProxyServer proxy, Logger log) {
    this.proxy = proxy;
    this.log = log;
    this.settings = Settings.fromEnvironment();
    this.authz = new AuthzClient(settings);
  }

  @Subscribe
  public void onInitialize(ProxyInitializeEvent event) {
    if (settings.token() == null) {
      log.error("no authorization token ({}): every login will be refused", settings.tokenFile());
    }
    log.info("authorizing logins at {}; rechecking every {} s", settings.authorizeUrl(), settings.recheckSeconds());
    var commands = proxy.getCommandManager();
    commands.unregister("server");
    CommandMeta serverMeta = commands.metaBuilder("server").plugin(this).build();
    commands.register(serverMeta, new ServerCommand(this, false));
    CommandMeta lobbyMeta = commands.metaBuilder("lobby").aliases("hub").plugin(this).build();
    commands.register(lobbyMeta, new ServerCommand(this, true));
    proxy.getScheduler()
        .buildTask(this, this::recheckAll)
        .delay(settings.recheckSeconds(), TimeUnit.SECONDS)
        .repeat(settings.recheckSeconds(), TimeUnit.SECONDS)
        .schedule();
  }

  /** Players get no Velocity command (/velocity, /glist, /send, …); ours need no permission. */
  @Subscribe
  public void onPermissions(PermissionsSetupEvent event) {
    if (!(event.getSubject() instanceof Player)) {
      return;
    }
    event.setProvider(subject -> (PermissionFunction) permission ->
        permission.startsWith("velocity.") ? Tristate.FALSE : Tristate.UNDEFINED);
  }

  @Subscribe
  public EventTask onLogin(LoginEvent event) {
    Player player = event.getPlayer();
    String host = hostOf(player);
    return EventTask.resumeWhenComplete(
        authz.authorize(player.getUniqueId(), player.getUsername(), host, null)
            .handle((answer, error) -> {
              if (error != null) {
                log.warn("authorization failed for {} ({}): {}", player.getUsername(), host, error.toString());
                event.setResult(ResultedEvent.ComponentResult.denied(Messages.serviceDown()));
              } else if (!answer.allowed()) {
                log.info("refused {} {} at {}: {}", player.getUsername(), player.getUniqueId(), host, answer.reason());
                event.setResult(ResultedEvent.ComponentResult.denied(Messages.refused(answer)));
              } else {
                sessions.put(player.getUniqueId(), new Session(host, answer));
                log.info("allowed {} {} at {} (tenant {})", player.getUsername(), player.getUniqueId(), host, answer.tenant());
              }
              return null;
            }));
  }

  @Subscribe
  public void onChooseInitialServer(PlayerChooseInitialServerEvent event) {
    Session session = sessions.get(event.getPlayer().getUniqueId());
    Optional<RegisteredServer> target = session == null || session.answer().defaultServer() == null
        ? Optional.empty()
        : proxy.getServer(session.answer().defaultServer());
    if (target.isEmpty()) {
      // No session (login refused) or no default server: never fall back to another tenant.
      event.setInitialServer(null);
      event.getPlayer().disconnect(Messages.noServer());
      return;
    }
    event.setInitialServer(target.get());
  }

  /** Every switch after the first: the tenant must include the target (asked again). */
  @Subscribe
  public EventTask onPreConnect(ServerPreConnectEvent event) {
    Player player = event.getPlayer();
    Session session = sessions.get(player.getUniqueId());
    String target = event.getOriginalServer().getServerInfo().getName();
    if (session == null) {
      event.setResult(ServerPreConnectEvent.ServerResult.denied());
      return null;
    }
    if (event.getPreviousServer() == null && target.equals(session.answer().defaultServer())) {
      return null; // the initial connection we chose from the login answer
    }
    return EventTask.resumeWhenComplete(
        authz.authorize(player.getUniqueId(), player.getUsername(), session.host(), target)
            .handle((answer, error) -> {
              if (error != null) {
                log.warn("authorization failed for {} -> {}: {}", player.getUsername(), target, error.toString());
                event.setResult(ServerPreConnectEvent.ServerResult.denied());
                player.sendMessage(Messages.serviceDownNotice());
              } else if (!answer.allowed()) {
                event.setResult(ServerPreConnectEvent.ServerResult.denied());
                if ("server_not_allowed".equals(answer.reason())) {
                  player.sendMessage(Component.text("そのサーバーには入れません。", NamedTextColor.RED));
                } else {
                  sessions.remove(player.getUniqueId());
                  player.disconnect(Messages.refused(answer));
                }
              } else {
                sessions.put(player.getUniqueId(), new Session(session.host(), answer));
              }
              return null;
            }));
  }

  @Subscribe
  public void onConnected(ServerPostConnectEvent event) {
    Session session = sessions.get(event.getPlayer().getUniqueId());
    if (session != null && session.answer().servers().size() > 1) {
      String current = event.getPlayer().getCurrentServer()
          .map(c -> c.getServerInfo().getName()).orElse("");
      event.getPlayer().sendMessage(Messages.menu(session.answer().servers(), current));
    }
  }

  /** A server that is down or kicks: "停止中", or back to the tenant's default server. */
  @Subscribe
  public void onKicked(KickedFromServerEvent event) {
    Player player = event.getPlayer();
    String name = event.getServer().getServerInfo().getName();
    Session session = sessions.get(player.getUniqueId());
    boolean switching = event.kickedDuringServerConnect() && player.getCurrentServer().isPresent();
    if (switching) {
      // Still on the previous server: tell, stay.
      event.setResult(KickedFromServerEvent.Notify.create(Messages.down(name)));
      return;
    }
    String fallback = session == null ? null : session.answer().defaultServer();
    Optional<RegisteredServer> back = fallback == null || fallback.equals(name)
        ? Optional.empty() : proxy.getServer(fallback);
    if (back.isPresent()) {
      event.setResult(KickedFromServerEvent.RedirectPlayer.create(back.get(), Messages.down(name)));
    } else {
      Component reason = event.getServerKickReason()
          .filter(r -> !event.kickedDuringServerConnect())
          .orElse(Messages.down(name));
      event.setResult(KickedFromServerEvent.DisconnectPlayer.create(reason));
    }
  }

  @Subscribe
  public void onDisconnect(DisconnectEvent event) {
    sessions.remove(event.getPlayer().getUniqueId());
  }

  /** Authorize every connected player again (revocation, blocks, expiry). */
  private void recheckAll() {
    for (Player player : proxy.getAllPlayers()) {
      Session session = sessions.get(player.getUniqueId());
      if (session == null) {
        continue;
      }
      String current = player.getCurrentServer().map(ServerConnection::getServerInfo)
          .map(i -> i.getName()).orElse(null);
      authz.authorize(player.getUniqueId(), player.getUsername(), session.host(), current)
          .whenComplete((answer, error) -> {
            if (error != null) {
              log.warn("recheck failed for {}: {} (kept connected)", player.getUsername(), error.toString());
              return;
            }
            if (!player.isActive()) {
              return; // left while we asked: do not put its session back
            }
            if (answer.allowed()) {
              sessions.put(player.getUniqueId(), new Session(session.host(), answer));
              return;
            }
            log.info("recheck refused {} {}: {}; disconnecting", player.getUsername(), player.getUniqueId(), answer.reason());
            sessions.remove(player.getUniqueId());
            player.disconnect(Messages.refused(answer));
          });
    }
  }

  ProxyServer proxy() {
    return proxy;
  }

  Session session(UUID player) {
    return sessions.get(player);
  }

  /** The host the player typed, as Velocity saw it in the handshake. */
  static String hostOf(Player player) {
    return player.getVirtualHost().map(InetSocketAddress::getHostString).orElse("");
  }

  record Session(String host, AuthzClient.Answer answer) {}
}
