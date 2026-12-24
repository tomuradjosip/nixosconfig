"""Publish backup, replication and storage health through node_exporter."""

import json
import os
import subprocess
import sys
import tempfile
import time
from datetime import datetime
from pathlib import Path

HOUR = 3600
GAUGES = {
    "backup_expected_unit": "Backup unit expected to be active.",
    "backup_mount_healthy": "Expected writable mount with the configured source.",
    "backup_pool_healthy": "Configured ZFS pool is online.",
    "backup_storage_used_ratio": "Fraction of capacity unavailable for new writes.",
    "backup_problem": "Backup freshness or monitoring failure by component.",
    "backup_snapshot_timestamp_seconds": "Newest tagged snapshot, or zero when absent.",
    "backup_success_timestamp_seconds": "Last successful operation, or zero when absent.",
    "restic_client_check_timestamp_seconds": "Last completed collection of backup metrics.",
    "restic_client_expected_unit": "Client unit expected to be active.",
    "restic_client_problem": "Client snapshot or replication failure.",
}


def snapshots(client, ssh=None, allow_missing=False):
    if ssh:
        repo = client["remoteRepositoryPath"]
    else:
        repo = client.get("sourceMount")
        if not (repo and os.path.ismount(repo) and os.path.samefile(repo, client["localRepositoryPath"])):
            raise ValueError("repository mount unavailable")

    return list_snapshots(repo, client["backupTag"], ssh, allow_missing)


def list_snapshots(repo, tag, ssh=None, allow_missing=False):
    args = ["restic", "--no-lock", "--no-cache"]
    if ssh:
        args += ["-o", "sftp.command=" + ssh]
    args += ["-r", repo, "snapshots", "--tag", tag, "--json"]
    result = subprocess.run(args, capture_output=True, timeout=90)
    if allow_missing and result.returncode == 10:
        return []
    result.check_returncode()
    return json.loads(result.stdout)


def timestamp(snapshot):
    return datetime.fromisoformat(snapshot["time"]).timestamp()


def pending_since(local, remote):
    # Only the latest snapshot is copied each day. Earlier gaps are expected.
    # A newer upload must not reset the clock for an existing backlog.
    copied = {s.get("original") or s["id"] for s in remote}
    last = max(
        (timestamp(s) for s in local if (s.get("original") or s["id"]) in copied),
        default=0,
    )
    return min((timestamp(s) for s in local if timestamp(s) > last), default=None)


def check(client, ssh, now):
    stamp = Path(client["successStamp"])
    # Persistent onboarding time gives a new client time for its first backup.
    since = stamp.with_suffix(".since")
    if not since.exists():
        since.touch()
    started = since.stat().st_mtime
    success = stamp.stat().st_mtime if stamp.exists() else 0
    issues = {}
    if client["offsite"]:
        issues["no successful copy in 30h"] = now - (success or started) > 30 * HOUR

    try:
        local = snapshots(client)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(client["repository"], "local snapshot check failed", type(error).__name__)
        issues["local snapshot check failed"] = True
        return issues

    newest = max(map(timestamp, local), default=started)
    issues["local snapshot overdue"] = now - newest > client["maxSnapshotAgeHours"] * HOUR
    if not client["offsite"] or not local:
        return issues

    try:
        remote = snapshots(client, ssh, allow_missing=not success)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(client["repository"], "Hetzner snapshot check failed", type(error).__name__)
        issues["Hetzner snapshot check failed"] = True
        return issues

    pending = pending_since(local, remote)
    issues["Hetzner behind by over 36h"] = (
        pending is not None and now - max(started, pending) > 36 * HOUR
    )
    return issues


def storage_box_usage(command):
    result = subprocess.run(command, input="df\n", capture_output=True, text=True,
                            timeout=45, check=True)
    # OpenSSH sftp df prints blocks, used, available, user-available, capacity.
    for line in result.stdout.splitlines():
        fields = line.split()
        if len(fields) == 5 and fields[0].isdigit() and fields[-1].endswith("%"):
            total, used = map(int, fields[:2])
            if 0 <= used <= total and total > 0:
                return used / total
    raise ValueError("Unexpected SFTP df output")


def newest_pair(directory):
    latest = 0
    for export in directory.glob("config_*.rsc"):
        binary = export.with_suffix(".backup")
        if export.is_symlink() or binary.is_symlink() or not binary.is_file():
            continue
        a, b = export.stat(), binary.stat()
        if a.st_size and b.st_size:
            latest = max(latest, min(a.st_mtime, b.st_mtime))
    return latest


def health(config, now):
    lines = []

    def problem(name, reason, active):
        labels = f'component={json.dumps(name)},reason="{reason}"'
        lines.append(f'backup_problem{{{labels}}} {int(active)}')

    def age(metric, name, stamp, hours, grace=False):
        # Keep the actual value at zero until the first success. Never let
        # deleting a previously seen stamp restart the commissioning period.
        lines.append(f'backup_{metric}_timestamp_seconds{{component={json.dumps(name)}}} {int(stamp)}')
        since = 0
        if grace:
            start = Path(config["healthDir"]) / (name + ".since")
            if not start.exists():
                start.touch()
            since = start.stat().st_mtime
        problem(name, f"{metric} overdue ({hours}h)", stamp > now + 300 or now - (stamp or since) > hours * HOUR)

    for unit in config["expectedUnits"]:
        lines.append(f'backup_expected_unit{{name={json.dumps(unit)}}} 1')
    for name, spec in config["ageChecks"].items():
        path = Path(spec["path"])
        stamp = 0
        try:
            if not path.is_symlink() and path.is_file():
                info = path.stat()
                if not name.startswith("dump-") or info.st_size:
                    stamp = info.st_mtime
        except OSError:
            pass
        age("success", name, stamp, spec["hours"], spec.get("grace", True))

    for router in config["routers"]:
        try:
            stamp = newest_pair(Path("/bulk/mikrotik") / router)
        except OSError:
            stamp = 0
        age("success", "mikrotik-" + router, stamp, 8 * 24)

    try:
        result = subprocess.run(config["storageProbe"], capture_output=True, text=True,
                                check=True, timeout=60)
        lines.extend(result.stdout.splitlines())
        problem("storage", "mount or pool probe failed", False)
    except (OSError, subprocess.SubprocessError):
        problem("storage", "mount or pool probe failed", True)

    try:
        lines.append(f'backup_storage_used_ratio{{storage="hetzner"}} {storage_box_usage(config["sftp"])}')
        problem("hetzner", "capacity probe failed", False)
    except (OSError, ValueError, subprocess.SubprocessError):
        problem("hetzner", "capacity probe failed", True)

    for name, spec in config["snapshots"].items():
        try:
            found = list_snapshots(spec["path"], spec["tag"],
                                   config["sshCommand"] if spec["remote"] else None)
            latest = max(map(timestamp, found), default=0)
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
            problem(name, "snapshot probe failed", True)
        else:
            problem(name, "snapshot probe failed", False)
            age("snapshot", name, latest, spec["hours"])
    return lines


def collect(config, directory):
    lines = [f"# HELP {name} {help_text}\n# TYPE {name} gauge" for name, help_text in GAUGES.items()]
    if "healthDir" in config:
        lines.extend(health(config, time.time()))
    for client in config["clients"]:
        name = client["repository"]
        for unit in client.get("expectedUnits", []):
            lines.append(f'restic_client_expected_unit{{repository="{name}",name="{unit}"}} 1')
        try:
            issues = check(client, config["sshCommand"], time.time())
        except Exception as error:
            # One unreadable repository must not silence any other client.
            print(name, "monitor failed", type(error).__name__)
            issues = {"monitor failed": True}
        for reason, active in issues.items():
            lines.append(
                f'restic_client_problem{{repository="{name}",reason="{reason}"}} {int(active)}'
            )
    lines.append(f"restic_client_check_timestamp_seconds {int(time.time())}")
    with tempfile.NamedTemporaryFile(mode="w", dir=directory, delete=False) as tmp:
        tmp.write("\n".join(lines) + "\n")
        os.fchmod(tmp.fileno(), 0o644)
    os.replace(tmp.name, directory / "restic_clients.prom")


if __name__ == "__main__":
    collect(json.loads(Path(os.environ["RESTIC_CLIENTS"]).read_text()), Path(sys.argv[1]))
