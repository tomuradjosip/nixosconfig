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
      # Do not restart/stop on unit-file changes during nixos-rebuild switch.
      # RemainAfterExit alone is insufficient: when ExecStart's store path changes
      # (package rebuild), systemd would otherwise stop+start this oneshot and
      # re-run fail-closed reap-boot, destroying the healthy warm spare.
      restartIfChanged = false;
      stopIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        # RemainAfterExit keeps this "active (exited)" after its single boot run so
        # that `nixos-rebuild switch` does NOT re-run it. Without this, a oneshot
        # wantedBy multi-user.target is restarted on every switch — which would run
        # the fail-closed reap-boot and destroy the healthy running warm spare.
        RemainAfterExit = true;
        # Boot: treat every leftover CI guest as contaminated.
        ExecStart = "${cfg.package}/bin/ci-runnerctl reap-boot";
      };
    };

    systemd.services.ci-runner-provisioner = {
      description = "Reconcile ephemeral CI runner idle-pool capacity";
      # Order AFTER the boot reaper so that at real boot the fail-closed reap-boot
      # runs first. Do NOT Want it: a Wants= would re-trigger reap-boot on every
      # timer activation and destroy healthy guests. After= alone only orders at
      # boot (when the reaper is already in the transaction via its own wantedBy)
      # and is a no-op for periodic timer activations.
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
        # When GitHub is disabled, reconcile is a no-op for capacity (still updates metrics).
        ExecStart = "${cfg.package}/bin/ci-runnerctl reconcile";
      };
    };

    # Poll interval rationale (see docs/configuration/ci-runner.md):
    # - GitHub App installation tokens last 1h; the CLI caches them (~55m).
    # - Installation REST budget is typically 5,000 req/h; a 30s poll is ~120 list
    #   calls/h plus occasional registration-token mints — well inside the budget.
    # - Guest boot+register is on the order of 1–2 minutes, so sub-minute polling
    #   notices busy→idle-deficit promptly without needing webhooks.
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

    # Periodic soft reap: never kills running guests.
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

    # Soft-reap is a low-urgency janitor (orphans / shut-off leftovers). Do NOT use
    # OnUnitActiveSec alone on a long-uptime host: after a mid-boot timer restart,
    # last-activation+interval can already be in the past → timer stays
    # active (elapsed) forever (seen 2026-08 → 2026-12). OnCalendar + Persistent
    # survives rebuilds; hourly is enough given reconcile already cleans destroys.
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

    # Observe-only runner freshness monitor: compares baked runner vs nixpkgs-unstable tip
    # for actionable updates, and GitHub releases for the ~30d deadline. Exposes
    # node_exporter textfile metrics. Never mutates flake.lock or deploys.
    systemd.services.ci-runner-freshness = {
      description = "Check ephemeral CI runner version against nix tip and GitHub release";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig = {
        Type = "oneshot";
        # Cold nix flake fetch of nixpkgs-unstable can take a few minutes.
        TimeoutStartSec = "5min";
        ExecStart = "${cfg.package}/bin/ci-runnerctl freshness";
      };
    };

    # Same OnUnitActiveSec pitfall as soft-reaper: a 12h interval can sit
    # active (elapsed) forever after a mid-boot timer restart on long uptime.
    # OnCalendar twice daily + Persistent survives rebuilds.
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
