# Temporary: secrets.yaml keys whose new name is not in the file yet (see
# hosts/kagoya_vps/secret-renames.nix). Remove with its import once the owner has
# added the new key, deploy, then remove the old key.
{
  # sops.secrets name (service/new key) = old key in containers/<service>/secrets.yaml
  sops.secrets."backup-receiver/htpasswd".key = "restic_htpasswd";
}
