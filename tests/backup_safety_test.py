"""Exercise backup safety and metrics with temporary files and mocked commands only."""

import json
import os
import runpy
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

PACKAGES = Path(__file__).resolve().parents[1] / "packages"
storage = runpy.run_path(str(PACKAGES / "backup-storage.py"))
maintain = runpy.run_path(str(PACKAGES / "restic-maintenance.py"))["maintenance"]
monitor = runpy.run_path(str(PACKAGES / "restic-freshness.py"))
credential = runpy.run_path(str(PACKAGES / "restic-password.py"))


class SharedPasswordTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.old = Path(work.name) / "old"
        self.old.mkdir()
        self.new = Path(work.name) / "restic" / "password"
        self.value = b"literal $value=abc # spaces"
        self.env = self.old / "environment"
        self.env.write_bytes(b"RESTIC_PASSWORD=" + self.value + b"\n")
        self.ui = self.old / "backrest-password-test"
        self.ui.write_bytes(self.value)
        for file in (self.env, self.ui):
            file.chmod(0o600)
        # Simulate root ownership only. File types, bytes and modes are real.
        lstat = Path.lstat
        owner = patch.object(Path, "lstat", lambda p: Mock(
            st_uid=0, st_gid=0, st_mode=lstat(p).st_mode))
        owner.start()
        self.addCleanup(owner.stop)

    def test_literal_migration_and_repeat(self):
        credential["migrate"](self.new, self.old)
        self.assertEqual(self.new.read_bytes(), self.value + b"\n")
        self.assertEqual(self.new.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.new.parent.stat().st_mode & 0o777, 0o700)
        inode = self.new.stat().st_ino
        credential["migrate"](self.new, self.old)
        self.assertEqual(self.new.stat().st_ino, inode)
        self.new.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            credential["migrate"](self.new, self.old)
        self.assertEqual(self.new.read_bytes(), b"changed")

    def test_no_legacy_file_does_not_create_new_credentials(self):
        self.env.unlink()
        credential["migrate"](self.new, self.old)
        self.assertFalse(self.new.exists())

    def test_mismatch_and_malformed_input_fail_without_disclosing_values(self):
        self.ui.write_bytes(b"different")
        for value in (self.value, b"", b"line1\nline2", b"bad\0value"):
            self.env.write_bytes(b"RESTIC_PASSWORD=" + value + b"\n")
            with self.assertRaises(ValueError) as raised:
                credential["migrate"](self.new, self.old)
            self.assertNotIn("literal", str(raised.exception))
            self.assertNotIn("different", str(raised.exception))
            self.assertFalse(self.new.exists())

    def test_refuse_wrong_modes_symlinks_and_empty_files(self):
        credential["migrate"](self.new, self.old)
        self.new.parent.chmod(0o755)
        with self.assertRaises(ValueError):
            credential["check"](self.new)
        self.new.parent.chmod(0o700)
        self.new.chmod(0o644)
        with self.assertRaises(ValueError):
            credential["check"](self.new)
        self.new.chmod(0o600)
        self.new.write_bytes(b"")
        with self.assertRaises(ValueError):
            credential["check"](self.new)
        self.new.unlink()
        self.new.symlink_to(self.ui)
        with self.assertRaises(ValueError):
            credential["migrate"](self.new, self.old)


class MountTest(unittest.TestCase):
    def test_missing_read_only_wrong_device_and_stacked_mounts(self):
        disks = [{"path": "/mnt/data1", "source": "/dev/sda1", "type": "ext4"}]
        line = "10 1 8:1 / /mnt/data1 rw,relatime - ext4 /dev/sda1 rw"
        self.assertTrue(dict(storage["mounted"](disks, [line]))["/mnt/data1"])
        for table in ([], [line, line], [line.replace("sda1", "sdb1")],
                      [line.replace("rw,", "ro,")], [line[:-2] + "ro"],
                      [line.replace("ext4", "tmpfs")], [line.replace(" / ", " /sub ")]):
            self.assertFalse(dict(storage["mounted"](disks, table))["/mnt/data1"])

    def test_redirected_or_missing_directory(self):
        with tempfile.TemporaryDirectory() as work:
            alias = Path(work) / "alias"
            with self.assertRaises(ValueError):
                storage["verify_paths"]([str(alias)])
            alias.symlink_to(work)
            with self.assertRaises(ValueError):
                storage["verify_paths"]([str(alias)])


class MaintenanceTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.state = self.root / "media-hetzner"
        self.stamp = self.root / "verified.ok"
        self.stamp.write_text("verified\n")
        self.job = {
            "path": str(self.root / "fake"), "state": str(self.state), "tag": "media",
            "ssh": "stub", "parts": 52, "dataDays": 0, "successStamp": str(self.stamp),
            "retention": {"keepDaily": 7, "keepWeekly": 4, "keepMonthly": 6},
        }
        self.calls = []
        self.failure = None
        self.latest = [{"id": "copy", "original": "verified"}]
        mock = patch("subprocess.run", side_effect=self.fake)
        mock.start()
        self.addCleanup(mock.stop)

    def fake(self, args, **kwargs):
        self.assertTrue(kwargs["check"])
        action = args[args.index("sftp.command=stub") + 1:]
        self.calls.append(action)
        if action[0] == self.failure:
            raise subprocess.CalledProcessError(1, args)
        return subprocess.CompletedProcess(args, 0, stdout=json.dumps(self.latest))

    def test_check_then_retention_then_prune(self):
        maintain(self.job, time.time())
        self.assertEqual(self.calls[1], ["check", "--read-data-subset=1/52"])
        self.assertEqual(self.calls[-2], ["forget", "--tag", "media", "--keep-daily", "7",
                                          "--keep-weekly", "4", "--keep-monthly", "6"])
        self.assertEqual(self.calls[-1], ["prune"])
        self.assertTrue(self.state.with_suffix(".prune").exists())
        self.state.with_suffix(".data").write_text("52")
        self.calls.clear()
        maintain(self.job, time.time())
        self.assertEqual(self.calls[1], ["check", "--read-data-subset=1/52"])

    def test_failure_does_not_advance_cursor_or_forget(self):
        self.failure = "check"
        self.state.with_suffix(".data").write_text("12")
        with self.assertRaises(subprocess.CalledProcessError):
            maintain(self.job, time.time())
        self.assertEqual(self.calls[-1], ["check", "--read-data-subset=13/52"])
        self.assertEqual(self.state.with_suffix(".data").read_text(), "12")
        self.assertFalse(self.state.with_suffix(".check").exists())

    def test_stale_copy_or_different_snapshot_cannot_prune(self):
        for latest, age in [([], 0), ([{"id": "other"}], 0), (self.latest, 37)]:
            self.latest = latest
            os.utime(self.stamp, (time.time(), time.time() - age * 3600))
            with self.assertRaises(ValueError):
                maintain(self.job, time.time())
        self.assertFalse(any(c[0] in ("forget", "prune") for c in self.calls))

    def test_check_only_target_and_monthly_data(self):
        del self.job["retention"]
        self.job.update(parts=1, dataDays=26)
        maintain(self.job, time.time())
        maintain(self.job, time.time())
        self.assertEqual(self.calls, [["unlock"], ["check", "--read-data"], ["unlock"], ["check"]])

    def test_missing_client_bind_mount(self):
        self.job.update(bindSource=str(self.root))
        with self.assertRaises(ValueError):
            maintain(self.job, time.time())
        self.assertFalse(self.calls)

    def test_prune_failure_is_distinct_from_check_failure(self):
        self.failure = "prune"
        with self.assertRaises(subprocess.CalledProcessError):
            maintain(self.job, time.time())
        self.assertTrue(self.state.with_suffix(".check").exists())
        self.assertFalse(self.state.with_suffix(".prune").exists())


class HealthTest(unittest.TestCase):
    def test_capacity(self):
        df = "sftp> df\n1K-blocks Used Avail (root) %Capacity\n 1000 930 70 70 93%\n"
        with patch("subprocess.run", return_value=Mock(stdout=df)):
            self.assertAlmostEqual(monitor["storage_box_usage"](["fake"]), 0.93)
        with patch("subprocess.run", return_value=Mock(stdout="unsupported")):
            with self.assertRaises(ValueError):
                monitor["storage_box_usage"](["fake"])

    def test_router_requires_a_matching_nonempty_pair(self):
        with tempfile.TemporaryDirectory() as work:
            path = Path(work)
            (path / "config_a.rsc").write_text("export")
            (path / "config_b.backup").write_text("binary")
            (path / "config_a.backup").touch()
            self.assertEqual(monitor["newest_pair"](path), 0)
            (path / "config_a.backup").write_text("binary")
            self.assertGreater(monitor["newest_pair"](path), 0)

    def test_missing_dump_empty_snapshot_and_probe_error_are_visible(self):
        with tempfile.TemporaryDirectory() as work:
            spec = {"hours": 36, "path": "fake", "tag": "daily", "remote": True}
            config = {
                "routers": [], "expectedUnits": [], "healthDir": work, "storageProbe": ["fake"],
                "sftp": ["fake"], "sshCommand": "fake",
                "snapshots": {"media": spec, "server": spec},
                "ageChecks": {
                    "dump-db": dict(spec, grace=False, path=work + "/missing"),
                    "check-test": dict(spec, path=work + "/missing"),
                },
            }
            health = monitor["health"]
            with patch.dict(health.__globals__, list_snapshots=Mock(side_effect=[OSError(), []])), \
                    patch("subprocess.run", side_effect=OSError()):
                lines = health(config, time.time())
            active = " ".join(line for line in lines if line.endswith("} 1"))
            for name in ("storage", "hetzner", "media", "server", "dump-db"):
                self.assertIn(f'component="{name}"', active)
            self.assertNotIn("check-test", active)


if __name__ == "__main__":
    unittest.main()
