package dev.oriom.gate;

import com.velocitypowered.api.command.SimpleCommand;
import com.velocitypowered.api.proxy.Player;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import net.kyori.adventure.text.Component;
import net.kyori.adventure.text.format.NamedTextColor;

/**
 * /server [name] and /lobby (/hub), in place of Velocity's /server: lists and reaches
 * only the servers of the player's tenant. The switch itself is checked again in
 * GatePlugin.onPreConnect.
 */
final class ServerCommand implements SimpleCommand {
  private final GatePlugin plugin;
  private final boolean lobby;

  ServerCommand(GatePlugin plugin, boolean lobby) {
    this.plugin = plugin;
    this.lobby = lobby;
  }

  @Override
  public void execute(Invocation invocation) {
    if (!(invocation.source() instanceof Player player)) {
      invocation.source().sendMessage(Component.text("players only"));
      return;
    }
    GatePlugin.Session session = plugin.session(player.getUniqueId());
    if (session == null) {
      return;
    }
    List<String> servers = session.answer().servers();
    String target = lobby ? session.answer().defaultServer()
        : invocation.arguments().length > 0 ? invocation.arguments()[0] : null;
    if (target == null) {
      String current = player.getCurrentServer().map(c -> c.getServerInfo().getName()).orElse("");
      player.sendMessage(Messages.menu(servers, current));
      return;
    }
    if (!servers.contains(target)) {
      // Same answer for unknown and other tenants' servers: names do not leak.
      player.sendMessage(Component.text("そのサーバーはありません。", NamedTextColor.RED));
      return;
    }
    plugin.proxy().getServer(target).ifPresentOrElse(
        server -> player.createConnectionRequest(server).fireAndForget(),
        () -> player.sendMessage(Component.text("そのサーバーはありません。", NamedTextColor.RED)));
  }

  @Override
  public CompletableFuture<List<String>> suggestAsync(Invocation invocation) {
    if (lobby || !(invocation.source() instanceof Player player)) {
      return CompletableFuture.completedFuture(List.of());
    }
    GatePlugin.Session session = plugin.session(player.getUniqueId());
    if (session == null || invocation.arguments().length > 1) {
      return CompletableFuture.completedFuture(List.of());
    }
    String prefix = invocation.arguments().length == 1 ? invocation.arguments()[0] : "";
    return CompletableFuture.completedFuture(
        session.answer().servers().stream().filter(s -> s.startsWith(prefix)).toList());
  }
}
