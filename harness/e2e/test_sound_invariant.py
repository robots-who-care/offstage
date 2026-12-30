"""Checks the e2e runner's sound invariant (ofs-285.15) without the app: run
`python3 -B -I harness/e2e/test_sound_invariant.py`. Starts nothing (the hooks and the log are stubs)."""

import argparse
import contextlib
import io
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import runner  # noqa: E402

ALERT = {"epoch": 105.0, "time": "2026-12-26 15:43:30.785337-0800", "action_id": 4096, "pid": 4242, "name": "Offstage"}
QUIET = {"since": 90.0, "until": 130.0, "pids": [4242], "offstage": [], "unnamed": [], "other_count": 2, "error": None}
ARGUMENTS = argparse.Namespace(route=None, provider="fixture", suite="smoke")


def case(case_id, start, end, status="pass"):
    return {"suite": "smoke", "id": case_id, "status": status, "detail": "", "seconds": end - start, "invariants": [],
            "window": [start, end], "required": True}


class AttributionTests(unittest.TestCase):
    def test_a_request_fails_the_case_whose_window_holds_it(self):
        results = [case("initialize", 100, 104), case("tools-list", 104.5, 110), case("stub-ping", 110, 115)]
        outside = runner.apply_sound_requests(results, {**QUIET, "offstage": [ALERT]})
        self.assertEqual(outside, [])
        self.assertEqual([r["status"] for r in results], ["pass", "fail", "pass"])
        expected = "sound-server request from an Offstage process: 2026-12-26 15:43:30.785337-0800 pid 4242 (Offstage) actionID 4096"
        self.assertEqual(results[1]["detail"], expected)
        self.assertEqual(results[1]["invariants"], [{"name": "no-sound-request", "status": "violated", "detail": expected}])
        report = runner.summarize(results, "smoke", ARGUMENTS, {**QUIET, "offstage": [ALERT]}, outside)
        self.assertFalse(report["ok"])
        self.assertEqual(report["invariants"]["unattributed"], 1)

    def test_a_request_between_cases_fails_the_run(self):
        results = [case("initialize", 100, 104), case("tools-list", 106, 110)]
        outside = runner.apply_sound_requests(results, {**QUIET, "offstage": [ALERT]})
        self.assertEqual(len(outside), 1)
        self.assertTrue(outside[0].startswith("sound-server request from an Offstage process between cases:"))
        self.assertEqual([r["status"] for r in results], ["pass", "pass"])
        self.assertFalse(runner.summarize(results, "smoke", ARGUMENTS, QUIET, outside)["ok"])

    def test_an_unreadable_log_fails_the_run(self):
        outside = runner.apply_sound_requests([case("initialize", 100, 104)], {**QUIET, "error": "exited 64"})
        self.assertEqual(len(outside), 1)
        self.assertIn("log unreadable", outside[0])

    def test_a_quiet_run_passes_and_prints_the_count(self):
        results = [case("initialize", 100, 104)]
        self.assertEqual(runner.apply_sound_requests(results, QUIET), [])
        report = runner.summarize(results, "smoke", ARGUMENTS, QUIET, [])
        self.assertTrue(report["ok"])
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            runner.print_text(report)
        self.assertIn("sound-server requests from Offstage processes over the run: 0 (2 from other processes, not counted)",
                      printed.getvalue())
        self.assertTrue(printed.getvalue().rstrip().endswith("OK"))


class SilentSoundDemonstrationTests(unittest.TestCase):
    """OFFSTAGE_TEST_SILENT_SOUND=1: the hook's request must be seen in the case's window, or the case says so."""
    SILENT = {**ALERT, "action_id": 4097}

    def test_the_hooks_request_fails_the_case_as_a_request_and_nothing_else(self):
        results = [{**case("initialize", 100, 110), "silent_sound_played": True}]
        self.assertEqual(runner.apply_sound_requests(results, {**QUIET, "offstage": [self.SILENT]}), [])
        self.assertEqual(results[0]["status"], "fail")
        self.assertEqual([f["name"] for f in results[0]["invariants"]], ["no-sound-request"])
        self.assertIn("pid 4242 (Offstage) actionID 4097", results[0]["detail"])

    def test_a_played_sound_the_server_did_not_log_fails_the_case_saying_so(self):
        results = [{**case("initialize", 100, 104), "silent_sound_played": True},
                   {**case("tools-list", 104.5, 110), "silent_sound_played": True}]
        self.assertEqual(runner.apply_sound_requests(results, {**QUIET, "offstage": [self.SILENT]}), [])
        self.assertEqual([f["name"] for f in results[0]["invariants"]], ["silent-sound-logged"])
        self.assertEqual(results[0]["status"], "fail")
        self.assertIn("OFFSTAGE_TEST_SILENT_SOUND=1: the app played its silent sound, but the sound server logged no "
                      "request from an Offstage process in this case's window", results[0]["detail"])
        self.assertEqual([f["name"] for f in results[1]["invariants"]], ["no-sound-request"])

    def test_a_case_whose_hook_refused_is_not_also_blamed_for_a_missing_request(self):
        results = [{**case("initialize", 100, 104, status="fail"), "silent_sound_played": False}]
        self.assertEqual(runner.apply_sound_requests(results, QUIET), [])
        self.assertEqual(results[0]["invariants"], [])

    def test_without_the_hook_a_quiet_case_passes(self):
        results = [case("initialize", 100, 104)]
        self.assertEqual(runner.apply_sound_requests(results, QUIET), [])
        self.assertEqual(results[0]["status"], "pass")


class SilentSoundHookTests(unittest.TestCase):
    def session(self, plays_silent_sound):
        session = object.__new__(runner.Session)  # no window sampler, no helper: only execute() is used
        session.helper_binary = Path("/nonexistent/offstage-mcp")
        session.activates_for_test = False
        session.plays_silent_sound = plays_silent_sound
        session.arguments = ARGUMENTS
        session.provider = argparse.Namespace(before_case=lambda: "")  # the provider switch has nothing to do here
        return session

    def test_the_hook_fires_before_each_case_only_when_asked(self):
        calls = []
        original = runner.invariants.play_silent_sound
        runner.invariants.play_silent_sound = lambda helper: calls.append(helper) or ""
        try:
            self.assertEqual(self.session(False).execute(None, lambda context: None), ("pass", ""))
            self.assertEqual(calls, [])
            session = self.session(True)
            self.assertEqual(session.execute(None, lambda context: None), ("pass", ""))
            self.assertEqual(calls, [Path("/nonexistent/offstage-mcp")])
            self.assertTrue(session.silent_sound_played)
        finally:
            runner.invariants.play_silent_sound = original

    def test_a_refused_hook_fails_the_case(self):
        original = runner.invariants.play_silent_sound
        runner.invariants.play_silent_sound = lambda helper: "dev hooks are disabled in this build"
        session = self.session(True)
        session.silent_sound_played = False
        try:
            status, detail = session.execute(None, lambda context: None)
        finally:
            runner.invariants.play_silent_sound = original
        self.assertFalse(session.silent_sound_played)
        self.assertEqual(status, "fail")
        self.assertIn("OFFSTAGE_TEST_SILENT_SOUND=1 but the silent sound hook refused", detail)


if __name__ == "__main__":
    unittest.main()
