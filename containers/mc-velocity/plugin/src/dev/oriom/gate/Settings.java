package dev.oriom.gate;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;

/** Settings from the container environment (containers/mc-velocity/default.nix). */
record Settings(String authorizeUrl, String tokenFile, String token, int recheckSeconds, int timeoutSeconds) {
  static Settings fromEnvironment() {
    String url = env("GATE_AUTHORIZE_URL", "http://127.0.0.1:3005/v1/authorize");
    String tokenFile = env("GATE_TOKEN_FILE", "/run/secrets/mc-velocity/authz-token");
    int recheck = Integer.parseInt(env("GATE_RECHECK_SECONDS", "30"));
    int timeout = Integer.parseInt(env("GATE_TIMEOUT_SECONDS", "5"));
    return new Settings(url, tokenFile, readToken(tokenFile), Math.max(recheck, 5), Math.max(timeout, 1));
  }

  private static String env(String name, String fallback) {
    String v = System.getenv(name);
    return v == null || v.isBlank() ? fallback : v;
  }

  private static String readToken(String file) {
    try {
      String v = Files.readString(Path.of(file)).trim();
      return v.isEmpty() ? null : v;
    } catch (IOException e) {
      return null;
    }
  }
}
