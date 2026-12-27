"""Checks the sound-server request parser on recorded log lines (ofs-285.15): run
`python3 -B -I harness/lib/python/test_sound_requests.py`. Starts nothing: `log show` is replaced by a stub.

testdata/sound_server_requests.ndjson is real `log show --style ndjson` output of systemsoundserverd on macOS 27.3,
trimmed to the fields that matter: other processes' requests (NotificationCenter, screencapture, two with no name),
and requests made with AudioServicesPlaySystemSound from an all-zero WAV by a standalone check program run under
four names: sn-silent, "sn silent (x)", "offstage-sn (y)" and Offstage (the way the app's dev hook plays its silent
sound, so the hook's request reads the same).
"""

import json
import subprocess
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import sound_requests  # noqa: E402

RECORDED = (HERE / "testdata/sound_server_requests.ndjson").read_text().splitlines()


def epoch(stamp: str) -> float:
    return sound_requests.parse_timestamp(stamp).timestamp()


def record_line(name_and_pid: str) -> str:
    """The recorded line whose message names this client."""
    return next(line for line in RECORDED if f"inClientPID {name_and_pid}," in line)


DAY_START, DAY_END = epoch("2026-12-26 11:00:00.000000-0800"), epoch("2026-12-26 16:00:00.000000-0800")


class ParseTests(unittest.TestCase):
    def test_every_recorded_request_is_read_and_the_closing_count_line_is_skipped(self):
        requests = sound_requests.parse_records(RECORDED)
        self.assertEqual(len(requests), 11)
        self.assertEqual(json.loads(RECORDED[-1]), {"count": 11, "finished": 1})

    def test_the_fields_of_one_request(self):
        (request,) = sound_requests.parse_records([record_line("11557(sn-silent)")])
        self.assertEqual((request.action_id, request.pid, request.name), (4097, 11557, "sn-silent"))
        self.assertEqual(request.time, "2026-12-26 15:41:20.318851-0800")
        self.assertAlmostEqual(request.epoch, epoch("2026-12-26 15:41:20.318851-0800"))

    def test_a_name_with_spaces_and_parentheses_is_read_whole(self):
        (other,) = sound_requests.parse_records([record_line("11758(sn silent (x))")])
        self.assertEqual(other.name, "sn silent (x)")
        (ours,) = sound_requests.parse_records([record_line("11857(offstage-sn (y))")])
        self.assertEqual(ours.name, "offstage-sn (y)")

    def test_an_empty_name_is_read_as_empty(self):
        (request,) = sound_requests.parse_records([record_line("78341()")])
        self.assertEqual((request.pid, request.name, request.action_id), (78341, "", 1393))

    def test_a_message_that_is_not_an_incoming_request_and_lines_that_are_not_records(self):
        self.assertIsNone(sound_requests.parse_message("SSServerImp.cpp:900   -> Finished playing actionID 4097"))
        self.assertEqual(sound_requests.parse_records(["", "Filtering the log data using ...", "{not json",
                                                       '{"timestamp": "x"}']), [])

    def test_the_short_form_without_the_fields_after_the_name(self):
        self.assertEqual(sound_requests.parse_message("-> Incoming Request : actionID 4096, inClientPID 42(Offstage)"),
                         (4096, 42, "Offstage"))


class JudgeTests(unittest.TestCase):
    def setUp(self):
        self.requests = sound_requests.parse_records(RECORDED)

    def test_only_offstage_names_count_and_other_processes_are_only_counted(self):
        report = sound_requests.judge(self.requests, DAY_START, DAY_END)
        self.assertEqual(sorted(r["name"] for r in report["offstage"]), ["Offstage", "offstage-sn (y)"])
        # NotificationCent x3, screencapture x2, sn-silent, "sn silent (x)"; the two with no name are shown apart.
        self.assertEqual(report["other_count"], 7)
        self.assertEqual([r["pid"] for r in report["unnamed"]], [78341, 81884])
        self.assertIsNone(report["error"])

    def test_a_known_pid_counts_even_with_no_name(self):
        report = sound_requests.judge(self.requests, DAY_START, DAY_END, pids=[78341])
        self.assertIn(78341, [r["pid"] for r in report["offstage"]])
        self.assertEqual([r["pid"] for r in report["unnamed"]], [81884])

    def test_the_window_is_exact(self):
        at = epoch("2026-12-26 15:43:30.785337-0800")
        self.assertEqual(len(sound_requests.judge(self.requests, at, at)["offstage"]), 1)
        self.assertEqual(sound_requests.judge(self.requests, at + 0.001, DAY_END)["offstage"], [])
        self.assertEqual(sound_requests.judge(self.requests, DAY_START, at - 0.001)["offstage"][0]["name"], "offstage-sn (y)")

    def test_a_window_with_only_other_processes_passes_with_its_count(self):
        report = sound_requests.judge(self.requests, DAY_START, epoch("2026-12-26 15:41:51.000000-0800"))
        self.assertEqual((report["offstage"], report["other_count"]), ([], 7))
        self.assertEqual(sound_requests.failures(report), [])
        self.assertTrue(sound_requests.summary_line(report).startswith(
            "sound-server requests from Offstage processes over the run: 0 (7 from other processes, 2 with no name"))

    def test_the_apps_alert_fails_the_run_naming_time_pid_name_and_action(self):
        # The recorded Offstage line with the alert's actionID (4096, kSystemSoundID_UserPreferredAlert), the request an
        # NSBeep in the app makes; nothing here asked for a real alert.
        alert = record_line("11909(Offstage)").replace("actionID 4097", "actionID 4096")
        report = sound_requests.judge(sound_requests.parse_records([alert]), DAY_START, DAY_END)
        (failure,) = sound_requests.failures(report)
        self.assertEqual(failure, "sound-server request from an Offstage process: "
                                  "2026-12-26 15:43:30.785337-0800 pid 11909 (Offstage) actionID 4096")
        self.assertIn("over the run: 1", sound_requests.summary_line(report))

    def test_the_offstage_names(self):
        for name in ("Offstage", "offstage-mcp", "offstage-gate", "offstage-silence", "OFFSTAGE"):
            self.assertTrue(sound_requests.is_offstage_name(name), name)
        for name in ("", "NotificationCent", "sn-silent", "e2e-probe", "com.apple.WebKi", "my offstage"):
            self.assertFalse(sound_requests.is_offstage_name(name), name)


class CollectTests(unittest.TestCase):
    def stub(self, returncode=0, stdout="", stderr=""):
        calls = []

        def run(command, **options):
            calls.append(command)
            return subprocess.CompletedProcess(command, returncode, stdout=stdout, stderr=stderr)
        return run, calls

    def test_the_log_is_read_with_the_full_path_the_predicate_and_a_widened_window(self):
        run, calls = self.stub(stdout="\n".join(RECORDED))
        report = sound_requests.collect(DAY_START, DAY_END, settle=0, runner=run)
        (command,) = calls
        self.assertEqual(command[:2], ["/usr/bin/log", "show"])
        self.assertIn(sound_requests.PREDICATE, command)
        self.assertEqual(command[command.index("--style") + 1], "ndjson")
        self.assertEqual(command[command.index("--start") + 1], sound_requests.local_time(DAY_START - 1))
        self.assertEqual(command[command.index("--end") + 1], sound_requests.local_time(DAY_END + 1))
        self.assertEqual(len(report["offstage"]), 2)

    def test_an_unreadable_log_is_a_failure_not_a_pass(self):
        run, _ = self.stub(returncode=64, stderr="log: Could not open")
        report = sound_requests.collect(DAY_START, DAY_END, settle=0, runner=run)
        self.assertIn("exited 64", report["error"])
        (failure,) = sound_requests.failures(report)
        self.assertTrue(failure.startswith("sound-server log unreadable"))
        self.assertIn("unknown", sound_requests.summary_line(report))

    def test_a_silent_sound_demonstration_needs_its_request(self):
        quiet = {"since": 1.0, "until": 2.0, "pids": [], "offstage": [], "unnamed": [], "other_count": 1, "error": None}
        seen = {**quiet, "offstage": [{"epoch": 1.5, "time": "t", "action_id": 4097, "pid": 7, "name": "Offstage"}]}
        self.assertEqual(sound_requests.silent_sound_failures(seen, 4097), [])
        self.assertEqual(sound_requests.silent_sound_failures({**quiet, "error": "exited 64"}, 4097), [],
                         "an unreadable log is already a failure of its own")
        self.assertEqual(sound_requests.silent_sound_failures(quiet, 4097), [
            "OFFSTAGE_TEST_SILENT_SOUND=1: the app played its silent sound (sound id 4097), but the sound server logged "
            "no request from an Offstage process over the run, so this run does not show the sound invariant failing"])
        self.assertNotIn("sound id", sound_requests.silent_sound_failures(quiet)[0])

    def test_failures_of_a_missing_reading(self):
        self.assertEqual(sound_requests.failures(None), ["sound-server requests not judged: no reading"])


if __name__ == "__main__":
    unittest.main()
