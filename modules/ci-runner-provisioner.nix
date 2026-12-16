# systemd units for CI runner reaper + capacity reconciler.
{
  config,
  pkgs,
  lib,
  ...
}:

let
  cfg = config.services.ciRunner;
in
{
  config = lib.mkIf cfg.enable {
    systemd.services.ci-runner-reaper = {
      description = "Reap stale ephemeral CI runner VMs and overlays";
      after = [
        "libvirtd.service"
        "ci-runner-libvirt-network.service"
        "local-fs.target"
      ];
      wants = [
        "libvirtd.service"
        "ci-runner-libvirt-network.service"
      ];
      wantedBy = [ "multi-user.target" ];
      # Avoid re-running reap-boot on nixos-rebuild when the package path changes.
      restartIfChanged = false;
      stopIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        # Keep active (exited) so switch does not re-run fail-closed reap-boot.
        RemainAfterExit = true;
        ExecStart = "${cfg.package}/bin/ci-runnerctl reap-boot";
      };
    };

    systemd.services.ci-runner-provisioner = {
      description = "Reconcile ephemeral CI runner idle-pool capacity";
      # After= boot reaper only — do not Wants= it (would reap-boot on every timer tick).
      after = [
        "ci-runner-reaper.service"
        "ci-runner-libvirt-network.service"
        "network-online.target"
      ];
      wants = [
        "network-online.target"
      ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${cfg.package}/bin/ci-runnerctl reconcile";
      };
    };

    systemd.timers.ci-runner-provisioner = {
      description = "Periodically reconcile CI runner idle-pool capacity";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1m";
        OnUnitActiveSec = "30s";
        Persistent = true;
        Unit = "ci-runner-provisioner.service";
      };
    };

    systemd.services.ci-runner-reaper-soft = {
      description = "Soft-reap shut-off/orphan ephemeral CI runner resources";
      after = [
        "libvirtd.service"
        "ci-runner-libvirt-network.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${cfg.package}/bin/ci-runnerctl reap";
      };
    };

    # Prefer OnCalendar over long OnUnitActiveSec (can stick active/elapsed after rebuild).
    systemd.timers.ci-runner-reaper = {
      description = "Periodically soft-reap stale CI runner resources";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "15m";
        OnCalendar = "hourly";
        Persistent = true;
        Unit = "ci-runner-reaper-soft.service";
      };
    };

    systemd.services.ci-runner-freshness = {
      description = "Check ephemeral CI runner version against nix tip and GitHub release";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        TimeoutStartSec = "5min";
        ExecStart = "${cfg.package}/bin/ci-runnerctl freshness";
      };
    };

    systemd.timers.ci-runner-freshness = {
      description = "Periodically check CI runner version freshness";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "10m";
        OnCalendar = "*-*-* 00,12:00:00";
        Persistent = true;
        Unit = "ci-runner-freshness.service";
      };
    };
  };
}
