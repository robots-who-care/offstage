"""Checks the e2e runner's run record for the leak gate (harness/e2e/record.py, ofs-57v.10) on scratch folders, without the
app: run `python3 -B -I harness/e2e/test_record.py`. Starts nothing and sends nothing."""

import hashlib
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import record  # noqa: E402
import runner  # noqa: E402


class Names(unittest.TestCase):
    def test_safe_session_name_is_the_spill_stores(self):
        self.assertEqual(record.safe_session_name("e2e-1a2b_3c"), "e2e-1a2b_3c")
        self.assertEqual(record.safe_session_name("../a/b c.d"), "abcd")
        self.assertEqual(record.safe_session_name("é/./"), "session")
        self.assertEqual(record.safe_session_name("x" * 80), "x" * 64)

    def test_downloads_named(self):
        root = Path("/private/tmp/state/downloads")
        text = ('{"text":"saved to /private/tmp/state/downloads/AB12-cd/report.txt"} '
                '{"text":"saved to \\/private\\/tmp\\/state\\/downloads\\/EF34\\/x.txt"} /private/tmp/state/downloads/NOFILE')
        self.assertEqual(record.downloads_named(text, root), {"AB12-cd", "EF34"})
        self.assertEqual(record.downloads_named("/private/tmp/other/downloads/AB/x", root), set())

    def test_process_entries(self):
        status = {"app": {"footprint": {"responsible_processes": [{"pid": 11, "name": "com.apple.WebKit.WebContent"}]},
                          "shared_processes": [{"pid": 12, "role": "networking"}, {"pid": "x"}]},
                  "sessions": [{"browser": {"processes": [{"pid": 13, "role": "web-content"}]}}]}
        self.assertEqual(sorted(entry["pid"] for entry in record.process_entries(status)), [11, 12, 13])

    def test_folder_problem(self):
        root = Path(tempfile.mkdtemp(prefix="offstage-record-test-"))
        try:
            self.assertEqual(record.folder_problem(root / "new"), "")
            self.assertEqual(record.folder_problem(root), "")
            (root / "file").write_text("x")
            self.assertIn("not an empty folder", record.folder_problem(root))
            self.assertIn("not an empty folder", record.folder_problem(root / "file"))
        finally:
            shutil.rmtree(root)


class Recording(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="offstage-record-test-"))
        self.scratch = self.root / "scratch"
        self.state = self.root / "state"
        self.creds = self.root / "creds.json"
        self.creds.write_text('{"version": 1, "items": []}')
        self.running = True
        self.status_reads = 0

    def tearDown(self):
        shutil.rmtree(self.root, ignore_errors=True)

    def status(self):
        self.status_reads += 1
        return {"app": {"footprint": {"responsible_processes": [{"pid": 501, "name": "com.apple.WebKit.WebContent"}]}}}

    def recorder(self):
        return record.RunRecorder(self.root / "out", self.scratch, "credentials", "fixture", None, status=self.status,
                                  app_running=lambda: self.running,
                                  identifiers={"bundleIdentifier": "io.example.Offstage", "logSubsystem": "io.example.Offstage"},
                                  state_folder=self.state, creds=self.creds)

    def write(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def test_a_run(self):
        recorder = self.recorder()
        spill = self.write(self.state / "spill/e2e-one/read-1-aaaa.txt", "spilled page")
        self.write(self.scratch / "e2e-one/received-aaa111.jsonl", json.dumps({"text": f"saved {self.state}/downloads/DL-1/r.txt"}) + "\n")
        self.write(self.scratch / "e2e-one/trace-aaa111.jsonl", "{}\n")
        self.write(self.scratch / "e2e-one/helper-aaa111.jsonl", "{}\n")
        self.write(self.scratch / "e2e-one/unrelated.txt", "not a helper file")
        self.write(self.scratch / "profiles-x/settings.json", "{}")  # a case's own scratch, not a helper's
        self.write(self.state / "downloads/DL-1/r.txt", "a download")
        self.write(self.state / "downloads/DL-2/r.txt", "another session's download")

        recorder.case_ending(["e2e-one"])
        self.assertEqual(self.status_reads, 1)
        spill.unlink()  # the session ends for good and the app deletes its spill folder
        self.running = False
        recorder.case_ending(["e2e-one"])
        self.assertEqual(self.status_reads, 1, "a stopped app's status is never read (reading would start it)")
        recorder.case_done({"suite": "credentials", "id": "case-a", "status": "pass", "window": [1.0, 2.0], "detail": "x"})
        recorder.copy_helpers()
        run = recorder.finish({"ok": True}, {4100, None})

        out = self.root / "out"
        self.assertEqual((out / "spill/e2e-one/read-1-aaaa.txt").read_text(), "spilled page")
        self.assertEqual(sorted(path.name for path in (out / "helpers/e2e-one").iterdir()),
                         ["helper-aaa111.jsonl", "received-aaa111.jsonl", "trace-aaa111.jsonl"])
        self.assertFalse((out / "helpers/profiles-x").exists())
        self.assertEqual((out / "downloads/DL-1/r.txt").read_text(), "a download")
        self.assertFalse((out / "downloads/DL-2").exists())
        saved = json.loads((out / "run.json").read_text())
        self.assertEqual(saved, run)
        self.assertEqual(saved["format"], record.RECORD_FORMAT)
        self.assertEqual(saved["sessions"], ["e2e-one"])
        self.assertEqual(saved["app_pids"], [4100])
        self.assertEqual(saved["processes"], [{"pid": 501, "name": "com.apple.WebKit.WebContent"}])
        self.assertEqual(saved["downloads_folders"], ["DL-1"])
        self.assertEqual(saved["cases"], [{"suite": "credentials", "id": "case-a", "status": "pass", "window": [1.0, 2.0]}])
        self.assertEqual(saved["creds_sha256"], hashlib.sha256(self.creds.read_bytes()).hexdigest())
        self.assertLessEqual(saved["started"], saved["ended"])
        self.assertEqual(json.loads((out / "report.json").read_text()), {"ok": True})

    def test_a_record_the_gate_reads(self):
        import leaks
        recorder = record.RunRecorder(self.root / "out", self.scratch, "credentials", "fixture", None, status=self.status,
                                      app_running=lambda: True, identifiers={}, state_folder=self.state, creds=leaks.CREDS)
        self.write(self.scratch / "e2e-two/received-bbb222.jsonl", '{"jsonrpc":"2.0","id":1,"result":{}}\n')
        recorder.case_ending(["e2e-two"])
        recorder.copy_helpers()
        run = recorder.finish({"ok": True}, {4100})
        line = json.dumps({"timestamp": "2026-12-31 10:00:00.000000-0800", "processImagePath": "/private/tmp/Offstage",
                           "processID": 4100, "eventMessage": "hello"})
        report = leaks.judge(self.root / "out", leaks.CREDS, [line])
        self.assertTrue(report["ok"], report)
        self.assertEqual(run["provider"], "fixture")


def load_scenarios(scratch):
    """Helper, clean_environment and dev_input_route from scripts/e2e/mcp_relay_scenarios.py, compiled alone with `scratch`
    as its SCRATCH: importing the module would ask the bundle's helper for its identifiers."""
    import ast
    import os
    import subprocess
    import threading
    import time
    import uuid
    source = HERE.parents[1] / "scripts/e2e/mcp_relay_scenarios.py"
    names = {"Helper", "clean_environment", "dev_input_route", "TEST_EPHEMERAL"}
    tree = ast.parse(source.read_text())
    wanted = [node for node in tree.body if getattr(node, "name", None) in names
              or (isinstance(node, ast.Assign) and any(getattr(target, "id", None) in names for target in node.targets))]
    namespace = {"os": os, "json": json, "subprocess": subprocess, "threading": threading, "time": time, "uuid": uuid,
                 "Path": Path, "SCRATCH": Path(scratch), "HELPER": Path("/usr/bin/false")}
    exec(compile(ast.Module(body=wanted, type_ignores=[]), str(source), "exec"), namespace)  # noqa: S102 - the repo's own source
    return namespace


class Scenarios(unittest.TestCase):
    def setUp(self):
        self.scratch = Path(tempfile.mkdtemp(prefix="offstage-record-test-"))
        self.scenarios = load_scenarios(self.scratch)

    def tearDown(self):
        shutil.rmtree(self.scratch, ignore_errors=True)

    def test_a_helper_keeps_every_line_it_received(self):
        # /bin/cat stands in for the relay helper: it sends back each line it is sent, so each comes back as it went.
        import time
        lines = [rb'{"jsonrpc":"2.0","id":1,"result":{"text":"caf\u00e9 \/ x"}}', b'{"jsonrpc":"2.0","method":"notice"}']
        helper = self.scenarios["Helper"](binary="/bin/cat", session="e2e-record-test")
        try:
            for line in lines:
                helper.send(line)
            deadline = time.monotonic() + 10
            while len(helper.lines) < 2 and time.monotonic() < deadline:
                time.sleep(0.02)
        finally:
            helper.process.stdin.close()
            helper.process.wait(timeout=10)
            helper.process.stderr.close()
        received = sorted((self.scratch / "e2e-record-test").glob("received-*.jsonl"))
        self.assertEqual(received, [helper.received_path])
        deadline = time.monotonic() + 5
        while received[0].read_bytes().count(b"\n") < 2 and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertEqual(received[0].read_bytes(), b"\n".join(lines) + b"\n")

    def test_dev_input_route_sends_faults(self):
        seen = []

        def fake_run(command, **_):
            seen.append(command[1:])
            return type("Done", (), {"returncode": 0, "stdout": '{"route":"spi"}', "stderr": ""})()

        self.scenarios["subprocess"] = type("FakeSubprocess", (), {"run": staticmethod(fake_run)})
        dev_input_route = self.scenarios["dev_input_route"]
        dev_input_route.__globals__["subprocess"] = self.scenarios["subprocess"]
        dev_input_route("e2e-a", "spi")
        dev_input_route("e2e-a", "nsevent", ["_performInteraction:"])
        dev_input_route("e2e-a", "spi", [], faults=["whole-text-key-press"])
        self.assertEqual(seen, [["--dev-input-route", "spi"], ["--dev-input-route", "nsevent", "--missing", "_performInteraction:"],
                                ["--dev-input-route", "spi", "--fault", "whole-text-key-press"]])


class Runner(unittest.TestCase):
    def test_record_option(self):
        self.assertEqual(runner.parse_arguments(["--suite", "x", "--record", "/private/tmp/r"]).record, "/private/tmp/r")
        self.assertIsNone(runner.parse_arguments(["--suite", "x"]).record)

    def test_a_folder_in_use_is_refused_before_anything_starts(self):
        root = Path(tempfile.mkdtemp(prefix="offstage-record-test-"))
        try:
            (root / "suites").mkdir()
            (root / "suites/demo.required").write_text("case-a\n")
            (root / "taken").mkdir()
            (root / "taken/run.json").write_text("{}")
            self.assertEqual(runner.main(["--suite", "demo", "--suites-dir", str(root / "suites"), "--record", str(root / "taken")]), 2)
            self.assertNotIn("mcp_relay_scenarios", sys.modules, "the helper must not run for a usage error")
        finally:
            shutil.rmtree(root)


if __name__ == "__main__":
    unittest.main(verbosity=1)
