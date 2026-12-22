"""Run with python3 tests/database_dumps_test.py. Uses only synthetic data."""

import io
import runpy
import sqlite3
import subprocess
import tempfile
import unittest
from contextlib import closing, redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch


helper = Path(__file__).resolve().parents[1] / "packages" / "pre-backup-dumps.py"
run = runpy.run_path(str(helper))["run"]


class DatabaseDumpsTest(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.output = self.root / "current"
        self.output.write_bytes(b"last good dump")
        self.config = {"podmanUser": "root", "sqliteDumps": [], "postgresDumps": []}
        self.errors = io.StringIO()

    def execute(self):
        with redirect_stdout(io.StringIO()), redirect_stderr(self.errors):
            result = run(self.config)
        self.assertEqual(list(self.root.glob(".db-dump-*")), [])
        return result

    def test_missing_database_preserves_previous_and_next_wal_database_is_backed_up(self):
        missing = self.root / "missing.db"
        source = self.root / "live.db"
        output = self.root / "live.backup"
        self.config["sqliteDumps"] = [
            {"name": "missing", "path": missing, "outputPath": self.output},
            {"name": "live", "path": source, "outputPath": output},
        ]
        with closing(sqlite3.connect(source)) as db:
            db.execute("PRAGMA journal_mode=WAL")
            db.execute("CREATE TABLE example (value TEXT)")
            db.execute("INSERT INTO example VALUES ('committed')")
            db.commit()
            self.assertEqual(self.execute(), 1)
        self.assertFalse(missing.exists())
        self.assertIn("FAILED missing", self.errors.getvalue())
        self.assertEqual(self.output.read_bytes(), b"last good dump")
        self.assertEqual(output.stat().st_mode & 0o777, 0o600)
        with closing(sqlite3.connect(output.as_uri() + "?mode=ro", uri=True)) as copy:
            self.assertEqual(copy.execute("SELECT value FROM example").fetchone(), ("committed",))

    def test_reject_invalid_sqlite(self):
        source = self.root / "bad.db"
        self.config["sqliteDumps"] = [{"name": "bad", "path": source, "outputPath": self.output}]
        for data in (b"", b"invalid" * 100):
            source.write_bytes(data)
            self.assertEqual(self.execute(), 1)
            self.assertEqual(self.output.read_bytes(), b"last good dump")

    def test_partial_postgres_dump_never_replaces_previous(self):
        self.config["postgresDumps"] = [{
            "name": "app", "database": "db", "container": "pg", "outputPath": self.output,
        }]

        def simulate(args, **kwargs):
            if args[0] == "podman":
                kwargs["stdout"].write(b"truncated")
                return subprocess.CompletedProcess(args, 0)
            if "--list" in args:
                return subprocess.CompletedProcess(args, 0, stdout=b"1; TABLE DATA public users")
            self.assertIn("--file=/dev/null", args)
            raise subprocess.CalledProcessError(1, args)

        with patch("subprocess.run", side_effect=simulate) as called:
            self.assertEqual(self.execute(), 1)
            self.assertEqual(called.call_count, 3)
        self.assertEqual(self.output.read_bytes(), b"last good dump")


if __name__ == "__main__":
    unittest.main()
