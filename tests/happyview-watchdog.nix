# VM test for containers/happyview/jetstream-watchdog.nix, without HappyView itself.
#
# A stand-in podman-happyview.service counts its starts, and a stand-in writer saves
# the Jetstream cursor the way HappyView 2.16.0 does (happyview_instance_settings,
# key jetstream_cursor, updated_at = time of the save, SQLite in WAL mode). The
# watchdog runs with short limits (20 s of silence, 60 s between restarts):
#
# - a live stream (cursor saved every 2 s) is never restarted
# - a silent stream is restarted once, and not again within the minimum interval
# - an unreadable database fails the watchdog unit without a restart
#
# Run: nix build .#vmTests.happyview-watchdog -L
{ pkgs, lib }:
let
  db = "/var/lib/hv/happyview.db";
in
pkgs.testers.runNixOSTest {
  name = "happyview-watchdog";

  nodes.machine = { pkgs, ... }: {
    imports = [ ../containers/happyview/jetstream-watchdog.nix ];
    # The option that the HappyView module (jphacks/sd_2607) declares.
    options.services.happyview.enable = lib.mkEnableOption "HappyView stand-in";

    config = {
      services.happyview.enable = true;
      services.happyview.jetstreamWatchdog = {
        database = db;
        silenceSeconds = 20;
        minRestartIntervalSeconds = 60;
      };
      environment.systemPackages = [ pkgs.sqlite ];

      systemd.services.podman-happyview = {
        serviceConfig = {
          ExecStartPre = "${pkgs.bash}/bin/bash -c 'echo start >> /var/lib/hv-starts'";
          ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
      };

      systemd.services.fake-jetstream = {
        path = [ pkgs.sqlite pkgs.coreutils ];
        script = ''
          while true; do
            now=$(date -u +%Y-%m-%dT%H:%M:%S.%N+00:00)
            sqlite3 ${db} ".timeout 5000" "INSERT INTO happyview_instance_settings (key, value, updated_at)
              VALUES ('jetstream_cursor', '1', '$now')
              ON CONFLICT (key) DO UPDATE SET value = value + 1, updated_at = '$now'" >/dev/null
            sleep 2
          done
        '';
      };
    };
  };

  testScript = ''
    def starts():
        return int(machine.succeed("wc -l < /var/lib/hv-starts").strip())

    def watchdog():
        machine.succeed("systemctl start happyview-jetstream-watchdog.service")
        return machine.succeed("journalctl -u happyview-jetstream-watchdog -o cat --no-pager")

    machine.wait_for_unit("multi-user.target")
    machine.succeed(
        "mkdir -p /var/lib/hv",
        "sqlite3 ${db} 'PRAGMA journal_mode=WAL; CREATE TABLE happyview_instance_settings "
        "(key TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL, updated_at TEXT NOT NULL)'",
        "systemctl start podman-happyview.service fake-jetstream.service",
    )
    machine.succeed("test \"$(systemctl show -P ActiveState happyview-jetstream-watchdog.timer)\" = active")

    with subtest("a live stream is not restarted"):
        # Past the silence limit after the start, so the database is really checked.
        machine.sleep(25)
        for _ in range(3):
            watchdog()
            machine.sleep(5)
        assert starts() == 1, starts()
        machine.succeed("test \"$(systemctl show -P Result happyview-jetstream-watchdog)\" = success")

    with subtest("a silent stream is restarted once"):
        machine.succeed("systemctl stop fake-jetstream.service")
        machine.sleep(25)
        log = watchdog()
        assert "restarting podman-happyview.service" in log, log
        machine.wait_until_succeeds("test \"$(wc -l < /var/lib/hv-starts)\" = 2", timeout=30)

    with subtest("no second restart within the minimum interval"):
        machine.sleep(25)
        log = watchdog()
        assert "waiting" in log, log
        assert starts() == 2, starts()

    with subtest("after the interval, a still silent stream is restarted again"):
        machine.sleep(40)
        watchdog()
        machine.wait_until_succeeds("test \"$(wc -l < /var/lib/hv-starts)\" = 3", timeout=30)

    with subtest("the stream comes back: no more restarts"):
        machine.succeed("systemctl start fake-jetstream.service")
        machine.sleep(85)
        watchdog()
        assert starts() == 3, starts()

    with subtest("an unreadable database fails the unit without a restart"):
        machine.succeed("systemctl stop fake-jetstream.service", "mv /var/lib/hv /var/lib/hv.away")
        machine.sleep(25)
        machine.fail("systemctl start happyview-jetstream-watchdog.service")
        assert "not restarting" in machine.succeed("journalctl -u happyview-jetstream-watchdog -o cat --no-pager")
        assert starts() == 3, starts()
  '';
}
