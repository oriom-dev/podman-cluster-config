# Weekly Nix garbage collection that keeps a fixed number of generations.
#
# nix.gc.options = "--delete-older-than Nd" drops generations by age, so a quiet
# month would leave only the current one. This trims each listed profile to its
# newest `keep` generations with `nix-env --delete-generations +N` (the current
# generation is never deleted), then runs `nix-collect-garbage` without -d so no
# other profile loses generations.
#
# The run takes no deployment lock: every system a deployment needs is a GC root
# (see lib/vps/remote/host.sh), so collecting mid-deployment is safe. It only
# defers to a deployment transaction that is younger than `staleAfterSeconds`, to
# keep its I/O away from the health checks.
#
# Failures never leave a failed unit behind. The deploy health checks require an
# empty `systemctl --failed` (kagoya-vps) and `is-system-running == running`
# (home-desktop); a failed housekeeping run must not block deploys or recovery.
# Problems go to the journal at warning level and to the status file instead.
#
# Removing generations does not rewrite the boot menu until the next switch, so
# entries for deleted generations stay listed (and unbootable) until then, as with
# nix.gc. The default entry is always the current generation.
{ config, lib, pkgs, ... }:
let
  cfg = config.oriom.nixGenerationGc;

  stateDir = "/var/lib/oriom-nix-generation-gc";

  script = pkgs.writeShellApplication {
    name = "oriom-nix-generation-gc";
    runtimeInputs = with pkgs; [ coreutils gnused config.nix.package ];
    text = ''
      state_dir=${stateDir}
      transaction_file=${lib.escapeShellArg (toString cfg.transactionFile)}
      stale_after=${toString cfg.staleAfterSeconds}
      now=$(date +%s)
      result=ok

      # The "<N>" prefixes set the journal priority (4 = warning, 3 = error).
      warn() {
        printf '<4>warning: %s\n' "$*"
        result=warning
      }

      record() {
        local skips=$1
        printf 'last_run=%s\nresult=%s\nconsecutive_skips=%s\n' \
          "$(date -u -d "@$now" +%Y-%m-%dT%H:%M:%SZ)" "$result" "$skips" \
          > "$state_dir/last-run.tmp"
        mv "$state_dir/last-run.tmp" "$state_dir/last-run"
      }

      previous_skips=0
      if [[ -f $state_dir/last-run ]]; then
        previous_skips=$(sed -n 's/^consecutive_skips=\([0-9]\+\)$/\1/p' "$state_dir/last-run")
        previous_skips=''${previous_skips:-0}
      fi

      if [[ -n $transaction_file && -e $transaction_file ]]; then
        age=$(( now - $(stat -c %Y "$transaction_file") ))
        if (( age < stale_after )); then
          skips=$(( previous_skips + 1 ))
          result="skipped: deployment transaction open for ''${age}s"
          if (( skips >= 2 )); then
            printf '<3>error: skipped %s runs in a row; %s\n' "$skips" "$result"
          else
            printf '<4>warning: %s; skipping this run\n' "$result"
          fi
          record "$skips"
          exit 0
        fi
        # The watchdog restores the old system after 30 minutes but leaves the
        # transaction file for vps-recover.sh. Every system is still rooted, so
        # collect anyway and say so.
        warn "stale deployment transaction ($transaction_file, ''${age}s old); collecting anyway; run bin/vps-recover.sh"
      fi

      profiles=(${lib.escapeShellArgs cfg.profiles})
      for profile in "''${profiles[@]}"; do
        [[ -e $profile ]] || continue
        echo "trimming $profile to the newest ${toString cfg.keep} generations"
        nix-env --profile "$profile" --delete-generations +${toString cfg.keep} ||
          warn "failed to trim $profile"
      done

      nix-collect-garbage || warn 'nix-collect-garbage failed'
      record 0
    '';
  };
in
{
  options.oriom.nixGenerationGc = {
    enable = lib.mkEnableOption "weekly Nix GC that keeps the newest generations" // {
      default = true;
    };

    keep = lib.mkOption {
      type = lib.types.ints.between 2 100;
      default = 10;
      description = ''
        Generations kept per profile, the current one included. Also the default
        number of boot loader entries. At least 2, so the generation before the
        current one always survives.
      '';
    };

    profiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "/nix/var/nix/profiles/system" ];
      description = "Profiles trimmed to the newest `keep` generations.";
    };

    dates = lib.mkOption {
      type = lib.types.str;
      # Monday 04:30 JST, outside usual working hours.
      default = "Sun 19:30 UTC";
      description = "systemd OnCalendar expression for the run.";
    };

    transactionFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "File that exists while a deployment transaction is open.";
    };

    staleAfterSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2 * 3600;
      description = ''
        A transaction file older than this is treated as left behind (the recovery
        watchdog fires after 30 minutes): the run warns and collects anyway.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    nix.gc.automatic = lib.mkDefault false;

    boot.loader.systemd-boot.configurationLimit = lib.mkDefault cfg.keep;
    boot.loader.grub.configurationLimit = lib.mkDefault cfg.keep;

    systemd.services.oriom-nix-generation-gc = {
      description = "Trim Nix profiles to the newest ${toString cfg.keep} generations and collect garbage";
      serviceConfig = {
        Type = "oneshot";
        # "-": an unexpected failure is logged but does not mark the unit failed.
        ExecStart = "-${lib.getExe script}";
        StateDirectory = "oriom-nix-generation-gc";
        Nice = 19;
        IOSchedulingClass = "idle";
      };
      startAt = cfg.dates;
      # A switch must not restart (and wait for) a running GC.
      restartIfChanged = false;
    };
    systemd.timers.oriom-nix-generation-gc.timerConfig.Persistent = true;

    # Hard-link identical store files once a week, an hour after the GC so it
    # only scans what survived. nixpkgs already runs it at idle priority with
    # restartIfChanged = false; only failures need to stay out of `--failed`.
    nix.optimise = {
      automatic = true;
      dates = [ "Sun 20:30 UTC" ];
    };
    systemd.services.nix-optimise.serviceConfig.ExecStart =
      lib.mkForce "-${lib.getExe' config.nix.package "nix-store"} --optimise";
  };
}
