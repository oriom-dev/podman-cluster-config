package dev.oriom.gate;

import java.util.List;
import net.kyori.adventure.text.Component;
import net.kyori.adventure.text.TextComponent;
import net.kyori.adventure.text.event.ClickEvent;
import net.kyori.adventure.text.event.HoverEvent;
import net.kyori.adventure.text.format.NamedTextColor;
import net.kyori.adventure.text.format.TextDecoration;

/** Texts shown to players (Japanese, like the sign-in pages). */
final class Messages {
  private Messages() {}

  /** The service's own message; the sign-in URL stands out on its own line. */
  static Component refused(AuthzClient.Answer answer) {
    String message = answer.message() == null ? "参加できません。" : answer.message();
    TextComponent.Builder b = Component.text();
    String url = answer.url();
    for (String line : message.split("\n")) {
      if (!b.children().isEmpty()) {
        b.append(Component.newline());
      }
      if (url != null && line.equals(url)) {
        b.append(Component.text(line, NamedTextColor.AQUA, TextDecoration.BOLD));
      } else {
        b.append(Component.text(line, NamedTextColor.WHITE));
      }
    }
    return b.build();
  }

  static Component serviceDown() {
    return Component.text("認証サービスに接続できません。しばらくしてから接続し直してください。", NamedTextColor.RED);
  }

  static Component serviceDownNotice() {
    return Component.text("いまは認証サービスに接続できないので、移動できません。", NamedTextColor.RED);
  }

  static Component noServer() {
    return Component.text("参加できるサーバーがありません。", NamedTextColor.RED);
  }

  static Component down(String server) {
    return Component.text(server + " は停止中です。しばらくしてから接続し直してください。", NamedTextColor.YELLOW);
  }

  /** Clickable list of the tenant's servers (the client runs /server <name> through the proxy). */
  static Component menu(List<String> servers, String current) {
    TextComponent.Builder b = Component.text().append(Component.text("移動できるサーバー:", NamedTextColor.GRAY));
    for (String name : servers) {
      b.append(Component.space());
      if (name.equals(current)) {
        b.append(Component.text("[" + name + "]", NamedTextColor.DARK_GRAY));
      } else {
        b.append(Component.text("[" + name + "]", NamedTextColor.GREEN)
            .clickEvent(ClickEvent.runCommand("/server " + name))
            .hoverEvent(HoverEvent.showText(Component.text(name + " へ移動"))));
      }
    }
    return b.build();
  }
}
