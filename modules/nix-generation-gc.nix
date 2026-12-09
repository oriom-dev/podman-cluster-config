# Weekly Nix garbage collection that keeps a fixed number of generations.
#
# nix.gc.options = "--delete-older-than Nd" drops generations by age, so a quiet
# month would leave only the current one. This trims each listed profile to its
# newest `keep` generations with `nix-env --delete-generations +N` (the current
# generation is never deleted), then runs `nix-collect-garbage` without -d so no
# other profile loses generations.
#
# Hosts with a deployment protocol can name its lock and transaction files; the
# run then waits for the lock and skips the week while a transaction is open.
{ config, lib, pkgs, ... }:
let
  cfg = config.oriom.nixGenerationGc;

  script = pkgs.writeShellApplication {
    name = "oriom-nix-generation-gc";
    runtimeInputs = with pkgs; [ coreutils util-linux config.nix.package ];
    text = ''
      lock_file=${lib.escapeShellArg (toString cfg.deployLock.file)}
      lock_user=${lib.escapeShellArg cfg.deployLock.user}
      transaction_file=${lib.escapeShellArg (toString cfg.deployLock.transactionFile)}

      if [[ -n $lock_file ]]; then
        if [[ ! -e $lock_file ]]; then
          # Create it as the deploy user: a root-owned lock would make the
          # deploy scripts' `exec 9>lock` fail with permission denied.
          runuser -u "$lock_user" -- mkdir -p "$(dirname -- "$lock_file")"
          runuser -u "$lock_user" -- touch "$lock_file"
        fi
        exec 9<"$lock_file"
        if ! flock -w ${toString cfg.deployLock.waitSeconds} 9; then
          echo "deployment lock still held after ${toString cfg.deployLock.waitSeconds}s; skipping this run" >&2
          exit 0
        fi
        # Deploy phases release the lock between test, switch and complete; the
        # transaction file marks the whole span, including the test activation.
        if [[ -n $transaction_file && -e $transaction_file ]]; then
          echo "deployment transaction open ($transaction_file); skipping this run" >&2
          exit 0
        fi
      fi

      profiles=(${lib.escapeShellArgs cfg.profiles})
      for profile in "''${profiles[@]}"; do
        if [[ -e $profile ]]; then
          echo "trimming $profile to the newest ${toString cfg.keep} generations"
          nix-env --profile "$profile" --delete-generations +${toString cfg.keep}
        fi
      done

      nix-collect-garbage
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
        Generations kept per profile, the current one included. Also the number of
        boot loader entries. At least 2, so the generation before the current one
        always survives.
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

    deployLock = {
      file = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "flock file shared with the deployment scripts.";
      };
      user = lib.mkOption {
        type = lib.types.str;
        default = "root";
        description = "Owner used when the lock file has to be created.";
      };
      transactionFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = null;
        description = "File that exists while a deployment transaction is open.";
      };
      waitSeconds = lib.mkOption {
        type = lib.types.ints.positive;
        default = 3600;
        description = "How long to wait for the lock before skipping the run.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    nix.gc.automatic = false;

    boot.loader.systemd-boot.configurationLimit = cfg.keep;
    boot.loader.grub.configurationLimit = cfg.keep;

    systemd.services.oriom-nix-generation-gc = {
      description = "Trim Nix profiles to the newest ${toString cfg.keep} generations and collect garbage";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe script;
        Nice = 19;
        IOSchedulingClass = "idle";
        CPUSchedulingPolicy = "idle";
      };
      startAt = cfg.dates;
    };
    systemd.timers.oriom-nix-generation-gc.timerConfig.Persistent = true;

    # Hard-link identical store files once a week, an hour after the GC so it
    # only scans what survived. Idle priority keeps it off the services' CPUs.
    nix.optimise = {
      automatic = true;
      dates = [ "Sun 20:30 UTC" ];
    };
    systemd.services.nix-optimise.serviceConfig = {
      Nice = 19;
      IOSchedulingClass = "idle";
      CPUSchedulingPolicy = "idle";
    };
  };
}
