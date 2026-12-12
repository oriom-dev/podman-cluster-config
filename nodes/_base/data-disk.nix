# Data disk (a separate VHDX on S:, see provision.ps1) as btrfs, with periodic
# snapshots inside the VM (snapper): hourly, keeping the latest few hourly, daily
# and weekly ones. Hyper-V checkpoints are for the owner to take by hand before a
# risky change; these are the routine ones.
#
# Layout: label `node-data`, subvolume `@data` mounted at /srv/data, and the
# snapshots in its nested subvolume /srv/data/.snapshots (snapper's layout). The
# label differs from home-desktop's ext4 `data`, so the old data disk (or a copy of
# it) can be attached for the migration without two disks claiming one label.
#
# The disk is formatted on boot only when it carries no signature at all (a new,
# empty VHDX). A disk with any file system or partition table, such as the old
# home-desktop's ext4 data disk, is never touched; it is then simply not mounted
# here (the mount expects btrfs) and the node still boots (nofail).
{ config, lib, pkgs, utils, ... }:
let
  cfg = config.oriom.node.dataDisk;
  deviceUnit = "${utils.escapeSystemdPath cfg.device}.device";
in
{
  options.oriom.node.dataDisk = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
    };
    device = lib.mkOption {
      type = lib.types.str;
      default = "/dev/sdb"; # second disk on the Hyper-V Gen2 SCSI controller
    };
    keep = lib.mkOption {
      type = lib.types.attrsOf lib.types.int;
      default = { hourly = 24; daily = 7; weekly = 4; };
      description = "How many timeline snapshots of each kind snapper keeps.";
    };
    fileSystem = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      description = "The /srv/data mount (VM tests pass it to virtualisation.fileSystems).";
      default = {
        device = "/dev/disk/by-label/node-data";
        fsType = "btrfs";
        options = [
          "subvol=@data"
          "noatime"
          "compress=zstd:1"
          "nofail"
          "x-systemd.device-timeout=30s"
        ];
      };
    };
    minAgeSeconds = lib.mkOption {
      type = lib.types.int;
      default = 1800;
      description = "Snapshots younger than this are never cleaned up (snapper TIMELINE_MIN_AGE).";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.supportedFilesystems = [ "btrfs" ];

    systemd.services.data-disk-init = {
      description = "Format a blank data disk as btrfs";
      unitConfig = {
        DefaultDependencies = false;
        ConditionPathExists = cfg.device;
      };
      wantedBy = [ "srv-data.mount" ];
      before = [ "srv-data.mount" ];
      after = [ deviceUnit "systemd-udevd.service" ];
      wants = [ deviceUnit ];
      path = with pkgs; [ util-linux btrfs-progs coreutils systemd ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        set -euo pipefail
        dev=${lib.escapeShellArg cfg.device}
        if [ -n "$(blkid -p -o value -s TYPE "$dev" 2>/dev/null || true)" ] ||
           [ -n "$(blkid -p -o value -s PTTYPE "$dev" 2>/dev/null || true)" ] ||
           [ -n "$(wipefs --no-act --noheadings "$dev" 2>/dev/null || true)" ]; then
          echo "$dev already carries a signature; leaving it alone"
          exit 0
        fi
        echo "formatting blank $dev as btrfs (label node-data)"
        mkfs.btrfs -q -L node-data "$dev"
        top=$(mktemp -d)
        mount -t btrfs -o subvolid=5 "$dev" "$top"
        btrfs subvolume create "$top/@data"
        btrfs subvolume create "$top/@data/.snapshots"
        chmod 0750 "$top/@data/.snapshots"
        umount "$top"
        rmdir "$top"
        udevadm trigger --settle "$dev" || true
      '';
    };

    fileSystems."/srv/data" = cfg.fileSystem;

    services.snapper = {
      snapshotInterval = "hourly";
      cleanupInterval = "1h";
      persistentTimer = true;
      configs.data = {
        SUBVOLUME = "/srv/data";
        FSTYPE = "btrfs";
        TIMELINE_CREATE = true;
        TIMELINE_CLEANUP = true;
        TIMELINE_MIN_AGE = cfg.minAgeSeconds;
        TIMELINE_LIMIT_HOURLY = cfg.keep.hourly or 0;
        TIMELINE_LIMIT_DAILY = cfg.keep.daily or 0;
        TIMELINE_LIMIT_WEEKLY = cfg.keep.weekly or 0;
        TIMELINE_LIMIT_MONTHLY = cfg.keep.monthly or 0;
        TIMELINE_LIMIT_QUARTERLY = 0;
        TIMELINE_LIMIT_YEARLY = 0;
      };
    };
    # No snapshot while the data disk is missing.
    systemd.services.snapper-timeline.unitConfig.RequiresMountsFor = [ "/srv/data" ];
    systemd.services.snapper-cleanup.unitConfig.RequiresMountsFor = [ "/srv/data" ];
  };
}
