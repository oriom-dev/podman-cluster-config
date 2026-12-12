# Restarts HappyView when its Jetstream subscription goes silent.
#
# HappyView 2.16.0 has no read timeout on the Jetstream WebSocket. On 2026-10-27 the
# connection went half-open without a disconnect, and ingestion stopped for 11 days
# until an unrelated restart.
#
# Liveness comes from HappyView's own database, not from its log: while events arrive,
# HappyView saves its Jetstream cursor at most every 5 s (src/jetstream.rs, save_cursor:
# the row `jetstream_cursor` in happyview_instance_settings, with `updated_at` set to
# the wall-clock time of the save). Jetstream delivers identity/account events every
# few seconds, so an `updated_at` older than a few minutes means a dead stream. A
# replay after a restart also counts as alive, because `updated_at` is the time of the
# save and not the time of the event. The database is opened read-only.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.happyview.jetstreamWatchdog;
  unit = "podman-happyview.service";
  stateFile = "/var/lib/happyview-jetstream-watchdog/last-restart";
in
{
  options.services.happyview.jetstreamWatchdog = {
    database = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/containers/storage/volumes/happyview-data/_data/happyview.db";
      description = "HappyView's SQLite database on the host (the happyview-data volume).";
    };
    silenceSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Restart when the Jetstream cursor has not been saved for this long.";
    };
    minRestartIntervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 900;
      description = "Never restart more often than this.";
    };
  };

  config = lib.mkIf config.services.happyview.enable {
    systemd.services.happyview-jetstream-watchdog = {
      description = "Restart HappyView when Jetstream ingestion stalls";
      after = [ unit ];
      path = [ config.systemd.package pkgs.coreutils pkgs.sqlite ];
      serviceConfig = {
        Type = "oneshot";
        StateDirectory = "happyview-jetstream-watchdog";
      };
      script = ''
        systemctl is-active --quiet ${unit} || exit 0

        now=$(date +%s)
        started_us=$(systemctl show -P ActiveEnterTimestampMonotonic ${unit})
        uptime_s=$(( $(cut -d. -f1 /proc/uptime) - started_us / 1000000 ))
        (( uptime_s >= ${toString cfg.silenceSeconds} )) || exit 0

        # A read error is not a silent stream: fail (systemctl --failed) without a restart.
        if ! saved=$(sqlite3 -readonly "file:${cfg.database}?mode=ro" ".timeout 10000" \
          "SELECT updated_at FROM happyview_instance_settings WHERE key = 'jetstream_cursor'"); then
          echo "cannot read ${cfg.database}; not restarting" >&2
          exit 1
        fi
        # No row yet: HappyView has never saved a cursor, as silent as it gets.
        saved_s=0
        if [ -n "$saved" ]; then saved_s=$(date -d "$saved" +%s); fi
        silent=$(( now - saved_s ))
        (( silent >= ${toString cfg.silenceSeconds} )) || exit 0

        last=$(cat ${stateFile} 2>/dev/null || echo 0)
        if (( now - last < ${toString cfg.minRestartIntervalSeconds} )); then
          echo "jetstream cursor not saved for ''${silent}s, but restarted $(( now - last ))s ago; waiting" >&2
          exit 0
        fi

        echo "jetstream cursor not saved for ''${silent}s; restarting ${unit}" >&2
        echo "$now" > ${stateFile}
        systemctl restart ${unit}
      '';
    };

    systemd.timers.happyview-jetstream-watchdog = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "10min";
        OnUnitActiveSec = "2min";
      };
    };
  };
}
