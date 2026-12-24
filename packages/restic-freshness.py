"""Publish client snapshot and replication health through node_exporter."""

import json
import os
import subprocess
import sys
import tempfile
import time
from datetime import datetime
from pathlib import Path

HOUR = 3600


def snapshots(client, ssh=None, allow_missing=False):
    repo = client.get("sourceMount", client["localRepositoryPath"])
    args = ["restic", "--no-lock", "--no-cache"]
    if ssh:
        repo = client["remoteRepositoryPath"]
        args += ["-o", "sftp.command=" + ssh]
    elif "sourceMount" in client and not (
        os.path.ismount(repo) and os.path.samefile(repo, client["localRepositoryPath"])
    ):
        raise ValueError("repository mount unavailable")

    args += ["-r", repo, "snapshots", "--tag", client["backupTag"], "--json"]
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


def collect(config, directory):
    lines = []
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
