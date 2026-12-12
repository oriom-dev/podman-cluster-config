# Reads host-to-guest Hyper-V KVP items (pool 0, "external"): what provision.ps1
# sets with Msvm_VirtualSystemManagementService.AddKvpItems arrives here through
# hv_kvp_daemon. The pool file is an array of records of a 512-byte key and a
# 2048-byte value, both NUL-terminated UTF-8.
#
# The pool can carry the one-time tailnet join key, so it is made root-only: the
# daemon creates its pool files 0644, and the umask below turns that into 0600.
{ config, lib, pkgs, ... }:
let
  cfg = config.oriom.node.kvp;
in
{
  options.oriom.node.kvp = {
    pool = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/hyperv/.kvp_pool_0";
      description = "The host-to-guest KVP pool file (VM tests write their own).";
    };
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      description = "`kvp-get KEY`: prints the value, exits 1 when the item is absent or empty.";
    };
  };

  config = {
    oriom.node.kvp.package = pkgs.writeShellApplication {
      name = "kvp-get";
      runtimeInputs = [ pkgs.coreutils ];
      text = ''
        pool=${lib.escapeShellArg cfg.pool}
        want=$1
        [ -r "$pool" ] || exit 1
        records=$(( $(stat -c %s "$pool") / 2560 ))
        i=0
        while [ "$i" -lt "$records" ]; do
          key=$(dd if="$pool" bs=2560 skip="$i" count=1 status=none | head -c 512 | tr '\0' '\n' | head -n 1)
          if [ "$key" = "$want" ]; then
            value=$(dd if="$pool" bs=2560 skip="$i" count=1 status=none | tail -c 2048 | tr '\0' '\n' | head -n 1)
            [ -n "$value" ] || exit 1
            printf '%s\n' "$value"
            exit 0
          fi
          i=$(( i + 1 ))
        done
        exit 1
      '';
    };

    environment.systemPackages = [ cfg.package ];

    systemd.services.hv-kvp.serviceConfig.UMask = "0077";
    # Pool files made by an earlier daemon (or an older image) keep their mode.
    systemd.tmpfiles.rules = [ "z /var/lib/hyperv/.kvp_pool_* 0600 root root -" ];
  };
}
