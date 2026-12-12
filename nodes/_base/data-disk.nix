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
# The disk is formatted on boot only when no `node-data` file system exists yet,
# and only a disk that carries no signature at all (a new, empty VHDX). A disk with
# any file system or partition table, such as the old home-desktop's ext4 data disk
# or a copy of it, is never touched; it is then simply not mounted here (the mount
# expects btrfs) and the node still boots (nofail).
#
# The disk is found, not named: Hyper-V's storvsc probes the SCSI LUNs in parallel,
# so the data disk is not always /dev/sdb (on 2026-12-13 the first boot of
# kytos-home-desktop timed out waiting for node-data). Of the whole disks without
# partitions and without any signature, the largest is the data disk.
{ config, lib, pkgs, ... }:
let
  cfg = config.oriom.node.dataDisk;
in
{
  options.oriom.node.dataDisk = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
    };
    device = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "The disk to format; null: the largest blank whole disk.";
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
      unitConfig.DefaultDependencies = false;
      wantedBy = [ "srv-data.mount" "multi-user.target" ];
      before = [ "srv-data.mount" ];
      after = [ "systemd-udevd.service" "systemd-udev-trigger.service" ];
      path = with pkgs; [ util-linux btrfs-progs coreutils gawk systemd ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # Never holds up the boot for long; the node boots without /srv/data.
        TimeoutStartSec = "3min";
      };
      script = ''
        set -euo pipefail
        udevadm settle --timeout=30 || true
        if blkid -c /dev/null -L node-data >/dev/null 2>&1; then
          echo "node-data exists on $(blkid -c /dev/null -L node-data); nothing to format"
          exit 0
        fi
        blank() {
          [ -z "$(blkid -p -o value -s TYPE "$1" 2>/dev/null || true)" ] &&
          [ -z "$(blkid -p -o value -s PTTYPE "$1" 2>/dev/null || true)" ] &&
          [ -z "$(wipefs --no-act --noheadings "$1" 2>/dev/null || true)" ] &&
          [ "$(lsblk -nr -o NAME "$1" | wc -l)" -eq 1 ]
        }
        dev=${if cfg.device != null then lib.escapeShellArg cfg.device else ""}
        if [ -z "$dev" ]; then
          best=0
          while read -r name size type; do
            [ "$type" = disk ] || continue
            case $name in zram* | loop* | sr*) continue ;; esac
            blank "/dev/$name" || continue
            if [ "$size" -gt "$best" ]; then best=$size; dev=/dev/$name; fi
          done < <(lsblk -dbn -o NAME,SIZE,TYPE)
          if [ -z "$dev" ]; then
            echo "no node-data file system and no blank disk; /srv/data stays unmounted"
            lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL || true
            exit 0
          fi
        elif ! blank "$dev"; then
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
        # The mount may have given up waiting for the label meanwhile.
        systemctl start --no-block srv-data.mount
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
