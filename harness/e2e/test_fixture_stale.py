"""Checks the fixture server's staleness check (ofs-5jq): run `python3 -B -I harness/e2e/test_fixture_stale.py`.
Works on a scratch copy of a fixture folder; starts nothing."""

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "fixtures"))
import code_stamp  # noqa: E402


class StaleTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "pages").mkdir()
        (self.root / "server.py").write_text("print(1)\n")
        (self.root / "pages" / "a.html").write_text("<p>a</p>")
        self.stamp = self.root / "stamp"

    def tearDown(self):
        self.tmp.cleanup()

    def record(self):
        self.stamp.write_text(code_stamp.code_hash(self.root) + "\n")

    def test_missing_record_is_stale(self):
        self.assertTrue(code_stamp.is_stale(self.stamp, self.root))

    def test_matching_record_is_fresh(self):
        self.record()
        self.assertFalse(code_stamp.is_stale(self.stamp, self.root))

    def test_server_change_is_stale(self):
        self.record()
        (self.root / "server.py").write_text("print(2)\n")
        self.assertTrue(code_stamp.is_stale(self.stamp, self.root))

    def test_page_change_add_and_remove_are_stale(self):
        self.record()
        (self.root / "pages" / "a.html").write_text("<p>b</p>")
        self.assertTrue(code_stamp.is_stale(self.stamp, self.root))
        self.record()
        (self.root / "pages" / "b.html").write_text("x")
        self.assertTrue(code_stamp.is_stale(self.stamp, self.root))
        self.record()
        (self.root / "pages" / "b.html").unlink()
        self.assertTrue(code_stamp.is_stale(self.stamp, self.root))

    def test_touch_without_change_is_fresh(self):
        self.record()
        (self.root / "server.py").write_text("print(1)\n")
        self.assertFalse(code_stamp.is_stale(self.stamp, self.root))


if __name__ == "__main__":
    unittest.main()
