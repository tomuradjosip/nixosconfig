"""One weekly check per repository. Only the server owns retention on managed targets."""

import json
import os
import subprocess
import sys
import time
from pathlib import Path

DAY = 86400


def maintenance(job, now):
    repo = job["path"]
    if "bindSource" in job:
        if not (os.path.ismount(repo) and os.path.samefile(repo, job["bindSource"])):
            raise ValueError("Client repository mount missing or changed")

    base = ["restic", "-r", repo, "--retry-lock", "30m"]
    if job.get("ssh"):
        base += ["-o", "sftp.command=" + job["ssh"]]

    def run(*args, capture=False):
        return subprocess.run(base + list(args), check=True, stdout=subprocess.PIPE if capture else None)

    state = Path(job["state"])
    checked = state.with_suffix(".check")
    data = state.with_suffix(".data")
    # A data check includes the structural check. Advance only after success,
    # even if a timer is missed or a transfer is interrupted.
    flags = []
    part = 0
    if not data.exists() or now - data.stat().st_mtime >= job["dataDays"] * DAY:
        parts = job["parts"]
        part = (int(data.read_text()) if data.exists() else 0) % parts + 1
        flags = ["--read-data"] if parts == 1 else [f"--read-data-subset={part}/{parts}"]

    run("unlock")
    run("check", *flags)
    checked.touch()
    if flags:
        tmp = state.with_suffix(".tmp")
        tmp.write_text(str(part))
        tmp.replace(data)

    if "retention" not in job:
        return  # Local laptop retention belongs to the laptop.
    stamp = Path(job["successStamp"])
    age = time.time() - stamp.stat().st_mtime
    if not 0 <= age < 36 * 3600:
        raise ValueError("No recent successful backup or verified copy, refusing retention")
    tag = job["tag"]
    latest = json.loads(run("snapshots", "--tag", tag, "--json", "latest", capture=True).stdout)
    if len(latest) != 1:
        raise ValueError("No unique latest tagged snapshot, refusing retention")
    original = latest[0].get("original") or latest[0]["id"]
    if not original or original != stamp.read_text().strip():
        raise ValueError("Latest snapshot differs from last successful job, refusing retention")

    policy = job["retention"]
    run("forget", "--tag", tag, "--keep-daily", str(policy["keepDaily"]),
        "--keep-weekly", str(policy["keepWeekly"]), "--keep-monthly", str(policy["keepMonthly"]))
    # Run even if forget removed nothing, so a failed prune is retried next week.
    run("prune")
    state.with_suffix(".prune").touch()


if __name__ == "__main__":
    maintenance(json.loads(Path(sys.argv[1]).read_text()), time.time())
