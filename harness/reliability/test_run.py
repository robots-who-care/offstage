import json
import sys
import tempfile
import threading
import unittest
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parent))

import run  # noqa: E402
import auto  # noqa: E402  (after run, which puts harness/e2e on the path)
import criteria  # noqa: E402


class ArgumentTests(unittest.TestCase):
    def test_auto_and_attended_parse(self):
        arguments = run.parse_arguments(["--auto", "--attended", "lock,sleep", "--calls", "10"])
        self.assertTrue(arguments.auto)
        self.assertEqual(arguments.modes, ["lock", "sleep"])
        self.assertEqual(arguments.calls, 10)

    def test_defaults_match_the_exit(self):
        arguments = run.parse_arguments(["--auto"])
        self.assertEqual((arguments.calls, arguments.reconnect_bound, arguments.modes, arguments.recorder), (50, 20, [], None))

    def test_a_partial_run_does_not_cover_the_exit(self):
        self.assertEqual(run.covers_exit(run.parse_arguments(["--auto", "--attended", "lock,sleep"])),
                         {"auto": True, "attended": True})
        for argv in (["--auto", "--only", "contention"], ["--auto", "--calls", "10"], ["--auto", "--reconnect-bound", "30"]):
            self.assertFalse(run.covers_exit(run.parse_arguments(argv))["auto"], argv)
        self.assertFalse(run.covers_exit(run.parse_arguments(["--attended", "lock"]))["attended"])

    def test_a_bundle_older_than_the_sources_does_not_cover_the_automatic_half(self):
        arguments = run.parse_arguments(["--auto", "--attended", "lock,sleep"])
        self.assertEqual(run.covers_exit(arguments, bundle_behind="Sources/HostShell/Localizer.swift"),
                         {"auto": False, "attended": True})
        self.assertTrue(run.covers_exit(arguments, bundle_behind="")["auto"])

    def test_the_summary_says_the_bundle_is_behind(self):
        import contextlib
        import io

        document = {"cases": [], "pass": True, "bundle_behind": "Package.swift", "covers_exit": {"auto": False, "attended": False},
                    "asked": {"auto": True, "attended": False}}
        printed = io.StringIO()
        with contextlib.redirect_stdout(printed):
            run.print_summary(document, "results.json")
        self.assertIn("a partial run (auto)", printed.getvalue())
        self.assertIn("older than the product's sources (Package.swift)", printed.getvalue())

    def test_nothing_to_run_is_a_usage_error(self):
        with self.assertRaises(SystemExit) as raised:
            run.parse_arguments([])
        self.assertEqual(raised.exception.code, 2)

    def test_an_unknown_attended_mode_is_a_usage_error(self):
        with self.assertRaises(SystemExit) as raised:
            run.parse_arguments(["--attended", "lock,shutdown"])
        self.assertEqual(raised.exception.code, 2)


class WindowTests(unittest.TestCase):
    def test_window_seen_finds_the_first_sample_with_a_window(self):
        quiet = {"t": 1, "windows": []}
        loud = {"t": 2, "windows": [{"pid": 5}]}
        self.assertIsNone(run.window_seen([quiet, quiet]))
        self.assertEqual(run.window_seen([quiet, loud, quiet]), loud)

    def test_the_watch_aborts_on_a_window(self):
        import threading

        class Sampler:
            samples = [{"windows": []}, {"windows": [{"pid": 1}]}]

            def since(self, mark):
                return self.samples[mark:]

            def mark(self):
                return len(self.samples)

        abort = threading.Event()
        watch = run.Watch(Sampler(), abort)
        watch.start()
        self.assertTrue(abort.wait(3))
        self.assertEqual(watch.seen, {"windows": [{"pid": 1}]})
        watch.stop()

    def test_the_watch_skips_no_sample_that_arrives_while_it_reads(self):
        class Sampler:
            """Two samples, the first with a window, arrive just after the watch's first read."""
            samples = [{"windows": []}]
            arrived = False

            def since(self, mark):
                read = self.samples[max(mark - 1, 0):]
                if not self.arrived:
                    self.arrived = True
                    self.samples += [{"windows": [{"pid": 2}]}, {"windows": []}]
                return read

            def mark(self):
                return len(self.samples)

        abort = threading.Event()
        watch = run.Watch(Sampler(), abort)
        watch.start()
        self.assertTrue(abort.wait(3))
        self.assertEqual(watch.seen, {"windows": [{"pid": 2}]})
        watch.stop()


class StandInApp:
    """The app as the session ending sees it: sessions live in its memory; a quit writes their records and the next launch
    (any hook call while it is down) brings them back."""

    def __init__(self):
        self.running, self.live, self.written, self.launches = True, set(), set(), 0

    def start(self):
        if not self.running:
            self.running, self.launches = True, self.launches + 1
            self.live, self.written = self.live | self.written, set()

    def attach(self, session):
        self.start()
        self.live.add(session)

    def quit(self):
        self.written, self.live, self.running = set(self.live), set(), False

    def end(self, session):
        self.start()
        if session in self.live:
            self.live.remove(session)
            return {"ended": True}
        return {"error": "no such session"}

    def listed(self):
        self.start()  # status --json starts the app
        return set(self.live)


class SessionEndingTests(unittest.TestCase):
    def setUp(self):
        self.app = StandInApp()
        self.keeper = run.CaseSessions(end=self.app.end, listed=self.app.listed, running=lambda: self.app.running)
        self.run_ = SimpleNamespace(sessions=[], stop_helpers=lambda: None)
        self.cases = []

    def case(self, name, sessions, quits=False, raises=None):
        def function(_):
            for session in sessions:
                self.run_.sessions.append(session)
                self.app.attach(session)
            if quits:
                self.app.quit()  # as the sigkill case's cleanup does
            if raises:
                raise raises
            return {}

        return run.run_one_case(name, function, lambda facts: [criteria.check("x", True)], self.run_, self.keeper,
                                SimpleNamespace(before_case=lambda: ""), SimpleNamespace(seen=None), self.cases)

    def test_each_case_ends_its_sessions_when_it_ends(self):
        self.case("first", ["s1", "s2"])
        self.assertEqual(self.app.live, set())
        self.case("second", ["s3"])
        self.assertEqual((self.app.live, self.keeper.deferred), (set(), []))

    def test_sessions_of_a_last_case_that_quits_the_app_are_ended_after_the_run(self):
        self.case("first", ["s1", "s2"])
        self.case("last", ["s3", "s4"], quits=True)
        self.assertEqual(self.keeper.deferred, ["s3", "s4"])  # nothing was sent while the app was down
        self.assertEqual(self.app.written, {"s3", "s4"})
        check, problem = self.keeper.check(self.run_.sessions)
        self.assertEqual(problem, "")
        self.assertTrue(check["app_running"])
        self.assertEqual((self.app.live, self.app.written, self.app.launches), (set(), set(), 1))

    def test_a_case_that_raised_is_a_failed_case_and_its_sessions_still_end(self):
        record = self.case("broken", ["s1"], raises=RuntimeError("boom"))
        self.assertFalse(criteria.case_passed(record["checks"]))
        self.assertIn("boom", record["checks"][0]["detail"])
        self.assertEqual(self.app.live, set())

    def test_a_window_stops_the_run_after_recording_the_case(self):
        with self.assertRaises(auto.RunAborted):
            self.case("aborted", ["s1"], raises=auto.RunAborted("a window"))
        self.assertEqual(self.cases[-1]["checks"][0]["name"], "no Offstage window on a display")
        self.assertEqual(self.app.live, set())

    def test_a_session_the_case_ended_itself_is_not_sent_again(self):
        sent = []
        self.keeper.end = lambda session: (sent.append(session), self.app.end(session))[1]
        self.keeper.mark_ended("s1")
        self.case("first", ["s1", "s2"])
        self.assertEqual(sent, ["s2"])


class RecorderTests(unittest.TestCase):
    def record(self, passed=True):
        checks = [criteria.check("x", passed)]
        return run.case_record("attended-lock", 1, {"duration_s": 310, "notifyutil": 0}, checks)

    def test_no_recorder_runs_nothing(self):
        record = self.record()
        run.record_attended("lock", record, None, run_command=lambda *a, **k: self.fail("ran"))
        self.assertNotIn("recorder", record["facts"])

    def test_the_recorder_gets_the_check_id_the_result_and_the_note(self):
        seen = []
        record = self.record(passed=False)
        run.record_attended("lock", record, "/private/tmp/recorder --flag",
                            run_command=lambda command, **_: (seen.append(command), SimpleNamespace(returncode=0))[1])
        self.assertEqual(seen[0][:5], ["/private/tmp/recorder", "--flag", "reliability-lock", "--result", "fail"])
        self.assertEqual(seen[0][5], "--note")
        self.assertIn("notifyutil", seen[0][6])
        self.assertEqual(record["facts"]["recorder"], {"command": "/private/tmp/recorder", "status": 0})

    def test_a_failing_recorder_adds_a_failed_check(self):
        record = self.record()
        run.record_attended("lock", record, "/private/tmp/recorder", run_command=lambda *_, **__: SimpleNamespace(returncode=2))
        self.assertFalse(criteria.case_passed(record["checks"]))


class ResultTests(unittest.TestCase):
    def test_stamp_is_utc_and_sortable(self):
        self.assertEqual(run.utc_stamp(datetime(2027, 1, 2, 3, 4, 5, tzinfo=timezone.utc)), "20270102T030405Z")

    def test_write_document_round_trips(self):
        with tempfile.TemporaryDirectory() as folder:
            path = run.write_document(Path(folder) / "nested", "x.json", {"pass": True, "cases": []})
            self.assertEqual(json.loads(path.read_text()), {"cases": [], "pass": True})

    def test_a_case_that_raised_is_a_failed_case(self):
        case = run.error_case("sigkill", 1.234, "boom")
        self.assertFalse(case["checks"][0]["pass"])
        self.assertEqual(case["seconds"], 1.2)


if __name__ == "__main__":
    unittest.main()
