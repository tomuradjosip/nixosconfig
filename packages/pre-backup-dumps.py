"""Publish only validated database copies. A failed job leaves its last good file intact."""

import json
import os
import pwd
import sqlite3
import subprocess
import sys
import tempfile
import time
from contextlib import closing
from pathlib import Path


def dump_sqlite(source, temp):
    # Read-only mode prevents a missing source from becoming a new empty database.
    uri = Path(source).as_uri() + "?mode=ro"
    deadline = time.monotonic() + 180

    def check_deadline(status, remaining, total):
        if time.monotonic() > deadline:
            raise TimeoutError("SQLite backup timed out")

    with closing(sqlite3.connect(uri, uri=True)) as db, closing(sqlite3.connect(temp)) as copy:
        if not db.execute("SELECT 1 FROM sqlite_schema WHERE type='table' LIMIT 1").fetchone():
            raise ValueError("source has no tables")
        db.backup(copy, pages=1024, progress=check_deadline)
        # Keep the published copy self-contained without WAL sidecars.
        copy.execute("PRAGMA journal_mode=DELETE")
        if copy.execute("PRAGMA integrity_check").fetchone() != ("ok",):
            raise ValueError("SQLite integrity check failed")


def dump_postgres(db, temp, podman_user):
    uid = pwd.getpwnam(podman_user).pw_uid
    command = [
        "podman", "--remote", "--url", f"unix:///run/user/{uid}/podman/podman.sock",
        "exec", "--user", "postgres", db["container"],
    ]
    with temp.open("wb") as out:
        subprocess.run(
            command + ["pg_dump", "--format=custom", "--username=postgres", db["database"]],
            stdin=subprocess.DEVNULL, stdout=out, check=True, timeout=600,
        )

    # Read the file locally. Listing the catalog alone cannot catch truncated
    # table data. Decode all payloads without connecting to a database.
    catalog = subprocess.run(
        ["pg_restore", "--list", temp], stdout=subprocess.PIPE, check=True, timeout=120,
    ).stdout
    if b" TABLE DATA public " not in catalog:
        raise ValueError("no public table data in PostgreSQL archive")
    subprocess.run(
        ["pg_restore", "--file=/dev/null", temp], check=True, timeout=600,
    )


def publish(db, podman_user):
    destination = Path(db["outputPath"])
    # The temporary file and destination share a filesystem for atomic replacement.
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".db-dump-") as work:
        temp = Path(work) / "dump.tmp"
        if "container" in db:
            dump_postgres(db, temp, podman_user)
        else:
            dump_sqlite(db["path"], temp)
        size = temp.stat().st_size
        if not size:
            raise ValueError("empty dump")
        temp.chmod(0o600)
        temp.replace(destination)
        print(f"Validated {db['name']} ({size} bytes) -> {destination}")


def run(config):
    failed = []
    for db in config["sqliteDumps"] + config["postgresDumps"]:
        try:
            publish(db, config["podmanUser"])
        except (OSError, sqlite3.Error, subprocess.SubprocessError, ValueError, KeyError) as error:
            failed.append(db["name"])
            print(f"FAILED {db['name']}: {error}", file=sys.stderr)
    if failed:
        print("Failed database backups: " + ", ".join(failed), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    os.umask(0o077)
    sys.exit(run(json.loads(Path(sys.argv[1]).read_text())))
