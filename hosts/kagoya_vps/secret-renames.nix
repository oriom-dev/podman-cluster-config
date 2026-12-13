# Temporary: secrets.yaml keys whose new name is not in the file yet. Each line reads
# the value under its old key until the owner has added it under the new one.
# Remove a line (and the file once empty, with its import) after that, deploy, and
# only then remove the old key (reports secrets-inventory-2026-12-13).
{ lib, ... }:
{
  sops.secrets = lib.mapAttrs (_: key: { inherit key; }) {
    # sops.secrets name (service/new key) = old key in containers/<service>/secrets.yaml
    "mail/dkim-rsa" = "mail-dkim-rsa";
    "mail/dkim-ed25519" = "mail-dkim-ed25519";
    "mail/admin-password-hash" = "mail-recovery-admin";
    "mail/tailscale-authkey" = "mail-admin-ts-env";
    "happyview/session-secret" = "happyview_session_secret";
    "happyview/token-encryption-key" = "happyview_token_encryption_key";
    "happyview/nostr-key" = "mosimo_importer_nostr_pem";
    "happyview/atproto-key" = "mosimo_importer_atproto_pem";
    "backup/repository-password" = "restic_password";
    "backup/rest-server-password" = "offsite_rest_password";
    "cluster-dashboard/tailscale-authkey" = "cluster-dashboard_ts_env";
    "jpost-api/env" = "jpost-api_env";
    "mc-whitelist-auth/env" = "mc-whitelist-auth_env";
    "mc-whitelist-db/env" = "mc-whitelist-db_env";
    "oriom-dev/env" = "oriom-dev_env";
  };
}
