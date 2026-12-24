"""Client and mirror alerts using synthetic Restic metadata."""

import os
import runpy
import subprocess
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import Mock, patch

monitor = runpy.run_path(str(Path(__file__).parents[1] / "packages" / "restic-freshness.py"))
check = monitor["check"]
HOUR = 3600
NOW = 2_000_000_000


def snap(age, sid, original=None):
    instant = datetime.fromtimestamp(NOW - age * HOUR, timezone.utc)
    return {"id": sid, "time": instant.isoformat(), "original": original}


class FreshnessTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.stamp = self.root / "office.ok"
        self.client = {
            "repository": "office",
            "offsite": True,
            "maxSnapshotAgeHours": 72,
            "successStamp": str(self.stamp),
        }
        self.mark(self.stamp.with_suffix(".since"), 100)
        self.mark(self.stamp, 1)

    def mark(self, path, hours):
        path.touch()
        os.utime(path, (NOW, NOW - hours * HOUR))

    def problems(self, *answers):
        with patch.dict(check.__globals__, snapshots=Mock(side_effect=answers)):
            return {k for k, v in check(self.client, "ssh", NOW).items() if v}

    def test_local_probe_requires_the_matching_mount(self):
        client = dict(self.client, localRepositoryPath=str(self.root), backupTag="office")
        with patch("subprocess.run") as run:
            for case in [client, dict(client, sourceMount=str(self.root)), dict(client, sourceMount="/")]:
                with self.subTest(mount=case.get("sourceMount")):
                    with self.assertRaisesRegex(ValueError, "repository mount unavailable"):
                        monitor["snapshots"](case)
            run.assert_not_called()

    def test_latest_only_copy_does_not_require_intermediate_snapshots(self):
        local = [snap(40, "a"), snap(10, "b"), snap(2, "c")]
        self.assertFalse(self.problems(local, [snap(10, "other", "b")]))

    def test_new_backup_does_not_reset_older_unmirrored_backlog(self):
        self.assertEqual(self.problems([snap(37, "a"), snap(1, "b")], []),
                         {"Hetzner behind by over 36h"})

    def test_local_age_independent_of_successful_copies(self):
        self.client["maxSnapshotAgeHours"] = 24
        self.assertEqual(self.problems([snap(25, "a")], [snap(25, "copy", "a")]),
                         {"local snapshot overdue"})

    def test_missing_and_late_runs(self):
        self.mark(self.stamp, 31)
        self.assertEqual(self.problems([snap(1, "a")], [snap(1, "copy", "a")]),
                         {"no successful copy in 30h"})
        self.stamp.unlink()
        self.assertEqual(self.problems([]), {"local snapshot overdue", "no successful copy in 30h"})
        self.mark(self.stamp.with_suffix(".since"), 3)
        self.assertFalse(self.problems([]))

    def test_local_only_never_contacts_hetzner(self):
        self.client["offsite"] = False
        self.assertFalse(self.problems([snap(1, "a")]))

    def test_failed_probe_is_not_an_empty_repository(self):
        self.assertEqual(self.problems([snap(1, "a")], subprocess.TimeoutExpired("restic", 90)),
                         {"Hetzner snapshot check failed"})

    def test_one_failure_does_not_silence_other_clients(self):
        other = dict(self.client, repository="other", offsite=False)
        config = {"clients": [self.client, other], "sshCommand": "ssh"}
        with patch.dict(check.__globals__, snapshots=Mock(
            side_effect=[OSError(), [snap(1, "b")]]
        )):
            monitor["collect"](config, self.root)
        output = (self.root / "restic_clients.prom").read_text()
        self.assertIn('repository="office",reason="local snapshot check failed"} 1', output)
        self.assertIn('repository="other",reason="local snapshot overdue"} 0', output)
        self.assertIn("restic_client_check_timestamp_seconds", output)


if __name__ == "__main__":
    unittest.main()
