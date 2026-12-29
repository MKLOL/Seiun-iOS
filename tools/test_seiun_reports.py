"""Exercise the CLI and its server-side query with synthetic data only."""

import base64
from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

if __package__:
    from . import seiun_reports as reports
else:
    import seiun_reports as reports


REPORT = "0123456789abcdef"
EXPIRED = "a" * 16
JPEG = b"\xff\xd8\xff\xe0synthetic\xff\xd9"
DESCRIPTION = "Line 1\n文字\x1b]52;c;test\x07\x9b31m\u202e"
run_local = subprocess.run


class ReportTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.output = self.folder / "private image.jpg"
        database = self.folder / "sample.db"
        self.db = sqlite3.connect(database)
        self.addCleanup(self.db.close)
        self.db.execute("""
            CREATE TABLE book_sync_bug_reports (
                id TEXT PRIMARY KEY, created_at TEXT, platform TEXT, area TEXT,
                version TEXT, device TEXT, description TEXT, screenshot BLOB
            )
        """)
        self.insert(REPORT, "-1 minute")
        self.insert(EXPIRED, "-30 days")
        path = mock.patch.object(reports, "DATABASE", database)
        path.start()
        self.addCleanup(path.stop)
        transport = mock.patch.object(reports.subprocess, "run", side_effect=self.local_query)
        self.ssh = transport.start()
        self.addCleanup(transport.stop)

    def insert(self, report_id, age, image=JPEG):
        self.db.execute("""
            INSERT INTO book_sync_bug_reports VALUES (
                ?, datetime('now', ?), 'ios', 'reader', '1.0', 'test', ?, ?
            )
        """, (report_id, age, DESCRIPTION, image))
        self.db.commit()

    def local_query(self, command, **options):
        # Replace SSH entirely. Run its Python stdin against the temporary DB.
        self.assertEqual(command[0], "ssh")
        self.assertIn("BatchMode=yes", command)
        self.assertIn("ConnectTimeout=10", command)
        self.assertNotIn(REPORT, " ".join(command))
        self.assertNotIn(bytes(self.output), options["input"])
        reply = run_local([sys.executable, "-I", "-"], **options)
        self.remote_output = reply.stdout
        return reply

    def cli(self, *args):
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            reports.main(list(map(str, args)))
        self.assertTrue(stdout.getvalue().isascii())
        self.assertNotIn("\x1b", stdout.getvalue())
        return json.loads(stdout.getvalue())

    def test_recent_has_only_ids_and_dates_and_limits_results(self):
        recent = self.cli("--recent")
        self.assertEqual([item["id"] for item in recent], [REPORT])
        self.assertEqual(set(recent[0]), {"id", "created_at"})
        for n in range(25):
            self.insert(f"{n:016x}", f"-{n + 2} minutes")
        recent = self.cli("--recent")
        self.assertEqual(len(recent), 20)
        self.assertEqual(recent[0]["id"], REPORT)

    def test_detail_escapes_controls_and_omits_image_in_transit(self):
        result = self.cli(REPORT)
        self.assertEqual(result["description"], DESCRIPTION)
        self.assertTrue(result["has_screenshot"])
        self.assertNotIn(base64.b64encode(JPEG), self.remote_output)
        self.assertNotIn("jpeg", result)

    def test_expired_or_unknown_report_returns_no_data(self):
        for report_id in (EXPIRED, "b" * 16):
            with self.assertRaisesRegex(SystemExit, "not found or expired"):
                self.cli(report_id, "--screenshot", self.output)
            self.assertIsNone(json.loads(self.remote_output))
            self.assertFalse(self.output.exists())

    def test_invalid_requests_never_start_ssh(self):
        for args in ((), (REPORT.upper(),), (REPORT + "\n",), (";echo test",),
                     ("--recent", REPORT), ("--recent", "--screenshot", self.output),
                     (REPORT, "--screenshot", "file.py"), (REPORT, "--screen", self.output)):
            with self.subTest(args=args), self.assertRaises(SystemExit):
                self.cli(*args)
        self.ssh.assert_not_called()

    def test_screenshot_is_private_and_never_overwritten(self):
        result = self.cli(REPORT, "--screenshot", self.output)
        self.assertNotIn("jpeg", result)
        self.assertEqual(self.output.read_bytes(), JPEG)
        self.assertEqual(stat.S_IMODE(self.output.stat().st_mode), 0o600)
        self.output.write_bytes(b"original")
        link = self.folder / "link.jpeg"
        link.symlink_to(self.output)
        for path in (self.output, link):
            with self.assertRaisesRegex(SystemExit, "overwrite"):
                self.cli(REPORT, "--screenshot", path)
        self.assertEqual(self.output.read_bytes(), b"original")

    def test_missing_malformed_or_oversized_screenshot_is_not_saved(self):
        for n, image in enumerate((None, b"not jpeg", JPEG + bytes(4 * 1024 * 1024) + JPEG)):
            report_id = f"{n:016x}"
            self.insert(report_id, "-1 day", image)
            with self.assertRaisesRegex(SystemExit, "No valid screenshot"):
                self.cli(report_id, "--screenshot", self.output)
            self.assertFalse(self.output.exists())
            self.assertLess(len(self.remote_output), 1024)

    def test_missing_database_is_never_created(self):
        path = self.folder / "missing.db"
        with mock.patch.object(reports, "DATABASE", path), self.assertRaisesRegex(SystemExit, "SSH"):
            self.cli("--recent")
        self.assertFalse(path.exists())


if __name__ == "__main__":
    unittest.main()
