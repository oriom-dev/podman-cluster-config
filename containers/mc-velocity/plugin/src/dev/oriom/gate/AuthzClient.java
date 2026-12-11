package dev.oriom.gate;

import com.google.gson.JsonArray;
import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;

/**
 * POST /v1/authorize of containers/mc-whitelist-auth (internal API, loopback only):
 * {"uuid", "username", "host", "server"?} -> {"allowed", "reason", "message", "url",
 * "servers", "defaultServer", ...}. Anything but a 200 with a JSON answer is an error.
 */
final class AuthzClient {
  record Answer(boolean allowed, String reason, String tenant, String message, String url,
      List<String> servers, String defaultServer) {}

  private final Settings settings;
  private final HttpClient http;

  AuthzClient(Settings settings) {
    this.settings = settings;
    this.http = HttpClient.newBuilder()
        .connectTimeout(Duration.ofSeconds(settings.timeoutSeconds()))
        .followRedirects(HttpClient.Redirect.NEVER)
        .build();
  }

  CompletableFuture<Answer> authorize(UUID uuid, String username, String host, String server) {
    if (settings.token() == null) {
      return CompletableFuture.failedFuture(new IllegalStateException("no authorization token"));
    }
    JsonObject body = new JsonObject();
    body.addProperty("uuid", uuid.toString());
    body.addProperty("username", username);
    body.addProperty("host", host);
    if (server != null) {
      body.addProperty("server", server);
    }
    HttpRequest request = HttpRequest.newBuilder(URI.create(settings.authorizeUrl()))
        .timeout(Duration.ofSeconds(settings.timeoutSeconds()))
        .header("authorization", "Bearer " + settings.token())
        .header("content-type", "application/json")
        .POST(HttpRequest.BodyPublishers.ofString(body.toString()))
        .build();
    return http.sendAsync(request, HttpResponse.BodyHandlers.ofString()).thenApply(response -> {
      if (response.statusCode() != 200) {
        throw new IllegalStateException("HTTP " + response.statusCode());
      }
      return parse(response.body());
    });
  }

  static Answer parse(String json) {
    JsonObject o = JsonParser.parseString(json).getAsJsonObject();
    if (!o.has("allowed")) {
      throw new IllegalStateException("answer without 'allowed'");
    }
    List<String> servers = new ArrayList<>();
    JsonElement s = o.get("servers");
    if (s != null && s.isJsonArray()) {
      for (JsonElement e : (JsonArray) s) {
        servers.add(e.getAsString());
      }
    }
    return new Answer(o.get("allowed").getAsBoolean(), str(o, "reason"), str(o, "tenant"),
        str(o, "message"), str(o, "url"), List.copyOf(servers), str(o, "defaultServer"));
  }

  private static String str(JsonObject o, String key) {
    JsonElement e = o.get(key);
    return e == null || e.isJsonNull() ? null : e.getAsString();
  }
}
