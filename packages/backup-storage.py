"""Check host mounts even when the caller uses a read-only systemd namespace."""

import json
import os
import subprocess
import sys
from pathlib import Path


def mounted(mounts, table):
    by_path = {}
    for line in table:
        left, right = line.rstrip().split(" - ", 1)
        fields = left.split()
        fs, source, options = right.split()[:3]
        by_path.setdefault(fields[4], []).append((fields[3], fields[5], fs, source, options))
    for mount in mounts:
        path = mount["path"]
        matches = by_path.get(path, [])
        valid = False
        if len(matches) == 1:
            root, flags, fs, source, options = matches[0]
            valid = (root == "/" and fs == mount["type"]
                     and "rw" in flags.split(",") and "rw" in options.split(","))
            if fs == "ext4":
                valid = valid and os.path.realpath(mount["source"]) == source
            elif fs == "zfs":
                valid = valid and mount["source"] == source
        yield path, valid


def verify_paths(paths):
    for path in paths:
        if not os.path.isdir(path) or os.path.realpath(path) != path:
            raise ValueError(f"Missing or redirected directory: {path}")
        for base in ("/bulk", "/containers"):
            if path.startswith(base + "/") and os.stat(path).st_dev != os.stat(base).st_dev:
                raise ValueError(f"Unexpected filesystem: {path}")


def main(config):
    reporting = "pools" in config
    with open("/proc/1/mountinfo") as table:
        for path, valid in mounted(config["mounts"], table):
            if reporting:
                print(f'backup_mount_healthy{{mountpoint="{path}"}} {int(valid)}')
                if valid:
                    stats = os.statvfs(path)
                    used = 1 - stats.f_bavail / stats.f_blocks
                    print(f'backup_storage_used_ratio{{storage="{path}"}} {used}')
            elif not valid:
                raise ValueError(f"Expected a single writable configured mount at {path}")
    if not reporting:
        verify_paths(config["paths"])
        return

    result = subprocess.run(["zpool", "list", "-H", "-o", "name,health"],
                            check=True, capture_output=True, timeout=30, text=True)
    pools = dict(line.split() for line in result.stdout.splitlines())
    for name in config["pools"]:
        print(f'backup_pool_healthy{{pool="{name}"}} {int(pools.get(name) == "ONLINE")}')


if __name__ == "__main__":
    main(json.loads(Path(sys.argv[1]).read_text()))
