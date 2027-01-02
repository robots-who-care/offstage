"""Checks how the e2e runner ends the sessions its cases start and checks, after the last case, that none is left in the
person's menu (ofs-8d4): run `python3 -B -I harness/e2e/test_sessions.py`. A stand-in app keeps the sessions as the dev hooks
and `status --json` show them, and stand-in helpers tell the runner of each session as the real ones do; nothing is
started or sent, and the cases run on threads, as they do in a run."""

import contextlib
import io
import json
import shutil
import sys
import tempfile
import threading
import time
import types
import unittest
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import runner  # noqa: E402
import sessions  # noqa: E402
from context import CaseFailure, CaseSkipped, Context  # noqa: E402
from test_parallel import StandInApp, StandInSession  # noqa: E402

PERSON = "4f0c2a-the-persons-own-session"  # a session of the person's: listed by status, never named by the runner


class FakeApp:
    """The app's session records as the dev hooks and `status --json` see them: attached while a helper runs, detached
    when it stops (kept, as the app keeps them), gone once ended. `refuses` are sessions the end hook will not end."""

    def __init__(self, running=True, refuses=(), status_answers=True, starts_on_demand=False):
        self.lock = threading.Lock()
        self.starts_on_demand = starts_on_demand  # the end hook starts the app, as the real helper does (ofs-p26)
        self.records = {PERSON: "detached"}
        self.events = []
        self.running = running
        self.refuses = set(refuses)
        self.status_answers = status_answers
        self.status_reads = 0
        self.scenarios = self.make_scenarios()

    def make_scenarios(self):
        app = self

        class Helper:
            session_observers = []

            def __init__(self, session=None, persistent=False, arguments=(), **_):
                self.session = session or f"e2e-{uuid.uuid4().hex[:12]}"
                app.note("attach", self.session)
                with app.lock:
                    app.records[self.session] = "attached"
                for observer in list(type(self).session_observers):
                    observer(self.session)

            def handshake(self):
                return {"result": {}}

            def stop(self):
                app.note("stop", self.session)
                with app.lock:
                    if self.session in app.records:
                        app.records[self.session] = "detached"

        return types.SimpleNamespace(Helper=Helper, dev_session_hook=self.hook, status_report=self.status,
                                     dev_hosting=lambda session, mode: app.note("hosting", session, mode) or {"hosting": mode},
                                     dev_input_route=lambda session, route, missing=(): {"route": route})

    def note(self, *event):
        with self.lock:
            self.events.append(event)

    def state(self, session):
        with self.lock:
            return self.records.get(session)

    def hook(self, session, *arguments):
        self.note("end", session)
        self.note(*arguments)
        if not self.running and self.starts_on_demand:
            self.running = True  # a launch brings the sessions back from their records, as the relaunch restore does
        if not self.running:
            raise AssertionError("the runner asked an app that is not running: that would start it")
        with self.lock:
            if session in self.refuses:
                return {"error": f"exit 1: no Offstage session for Claude session {session}"}
            if session not in self.records:
                return {"error": f"exit 1: no Offstage session for Claude session {session}"}
            del self.records[session]
        return {"ended": True}

    def status(self, windows=False):
        if not self.running:
            raise AssertionError("the runner read the status of an app that is not running: that would start it")
        with self.lock:
            self.status_reads += 1
            if not self.status_answers:
                return None
            return {"app": {}, "sessions": [{"claude_session_id": session, "state": state} for session, state in self.records.items()]}

    def run_sessions(self):
        with self.lock:
            return sorted(session for session in self.records if session != PERSON)


class EndingSession(StandInSession):
    """A runner session on a StandInApp (counters, window samples) whose scenarios are a FakeApp's."""

    def __init__(self, fake, parallel=1):
        self.fake = fake
        super().__init__(StandInApp(), parallel=parallel)

    def setup_sessions(self):
        self.scenarios = self.fake.scenarios
        super().setup_sessions()

    def app_running(self):
        return self.fake.running


# MARK: The ledger


class Ledger(unittest.TestCase):
    def test_each_session_goes_to_the_case_on_whose_thread_its_helper_started(self):
        ledger = sessions.SessionLedger()
        first, second = Context(None), Context(None)
        done = threading.Barrier(2)

        def run(context, session):
            ledger.bind(context)
            ledger.observe(session)
            done.wait(timeout=5)
            ledger.unbind(context)

        threads = [threading.Thread(target=run, args=(first, "e2e-a")), threading.Thread(target=run, args=(second, "e2e-b"))]
        [thread.start() for thread in threads]
        [thread.join() for thread in threads]
        self.assertEqual((first.sessions, second.sessions), (["e2e-a"], ["e2e-b"]))
        self.assertEqual(sorted(ledger.started), ["e2e-a", "e2e-b"])
        self.assertEqual(ledger.take_strays(), [])

    def test_a_helper_started_on_another_thread_goes_to_the_only_case_open(self):
        ledger = sessions.SessionLedger()
        context = Context(None)
        ledger.bind(context)
        worker = threading.Thread(target=ledger.observe, args=("e2e-from-a-thread",))
        worker.start()
        worker.join()
        self.assertEqual(context.sessions, ["e2e-from-a-thread"])
        ledger.unbind(context)

    def test_with_several_cases_open_it_is_a_stray_the_runner_ends_after_the_group(self):
        ledger = sessions.SessionLedger()
        first, second = Context(None), Context(None)
        ledger.bind(first)
        worker = threading.Thread(target=lambda: (ledger.bind(second), None))
        worker.start()
        worker.join()
        stray = threading.Thread(target=ledger.observe, args=("e2e-stray",))
        stray.start()
        stray.join()
        self.assertEqual((first.sessions, second.sessions), ([], []))
        self.assertEqual(ledger.take_strays(), ["e2e-stray"])
        self.assertEqual(ledger.take_strays(), [])
        self.assertEqual(ledger.started, ["e2e-stray"])

    def test_every_session_is_counted_once_in_order(self):
        ledger = sessions.SessionLedger()
        context = Context(None)
        ledger.bind(context)
        for session in ("e2e-a", "e2e-b", "e2e-a"):  # a reconnect starts a helper with the same session id
            ledger.observe(session)
        ledger.unbind(context)
        self.assertEqual(ledger.started, ["e2e-a", "e2e-b"])
        self.assertEqual(context.sessions, ["e2e-a", "e2e-b"])
        ledger.observe("e2e-after")  # no case open
        self.assertEqual(ledger.take_strays(), ["e2e-after"])


# MARK: Ending sessions


class EndSessions(unittest.TestCase):
    def end(self, app, session_ids):
        return sessions.end_sessions(session_ids, lambda session: app.hook(session, "--dev-end-session"),
                                     lambda: sessions.listed_in(app.status()), lambda: app.running)

    def test_each_session_is_ended_through_the_dev_hook(self):
        app = FakeApp()
        app.records.update({"e2e-a": "detached", "e2e-b": "attached"})
        outcome = self.end(app, ["e2e-a", "e2e-b", "e2e-a"])
        self.assertEqual(outcome, {"started": 2, "ended": 2, "gone": 0, "left": 0, "errors": [], "deferred": []})
        self.assertEqual(app.run_sessions(), [])
        self.assertEqual([event for event in app.events if event[0] == "end"], [("end", "e2e-a"), ("end", "e2e-b")])
        self.assertIn(("--dev-end-session",), app.events)
        self.assertEqual(app.status_reads, 0, "the status is read only when a session would not end")

    def test_nothing_is_sent_when_the_app_is_not_running_and_the_sessions_are_deferred(self):
        app = FakeApp(running=False)
        outcome = self.end(app, ["e2e-a"])
        self.assertEqual(outcome, {"started": 1, "ended": 0, "gone": 0, "left": 0, "errors": [], "deferred": ["e2e-a"]})
        self.assertEqual(app.events, [])

    def test_a_session_the_app_no_longer_has_is_gone_and_one_still_listed_is_left(self):
        app = FakeApp(refuses={"e2e-stuck"})
        app.records.update({"e2e-stuck": "detached"})
        outcome = self.end(app, ["e2e-ended-by-the-case", "e2e-stuck"])
        self.assertEqual((outcome["ended"], outcome["gone"], outcome["left"]), (0, 1, 1))
        self.assertEqual(len(outcome["errors"]), 1)
        self.assertTrue(outcome["errors"][0].startswith("e2e-stuck: exit 1: no Offstage session"), outcome["errors"])
        self.assertTrue(outcome["errors"][0].endswith("(still listed)"))
        self.assertNotIn(PERSON, json.dumps(outcome))
        self.assertEqual(app.status_reads, 1)

    def test_without_a_status_a_refused_session_counts_as_left(self):
        app = FakeApp(refuses={"e2e-a"}, status_answers=False)
        app.records["e2e-a"] = "detached"
        outcome = self.end(app, ["e2e-a"])
        self.assertEqual(outcome["left"], 1)
        self.assertIn("whether it ended is unknown", outcome["errors"][0])

    def test_a_hook_that_raises_leaves_the_session_and_ends_the_others(self):
        app = FakeApp()
        app.records.update({"e2e-a": "detached", "e2e-b": "detached"})

        def hook(session):
            if session == "e2e-a":
                raise TimeoutError("offstage-mcp did not exit")
            return app.hook(session, "--dev-end-session")

        outcome = sessions.end_sessions(["e2e-a", "e2e-b"], hook, lambda: sessions.listed_in(app.status()), lambda: True)
        self.assertEqual((outcome["ended"], outcome["left"]), (1, 1))
        self.assertIn("TimeoutError: offstage-mcp did not exit", outcome["errors"][0])

    def test_no_sessions_reads_and_sends_nothing(self):
        app = FakeApp()
        self.assertEqual(self.end(app, []), {"started": 0, "ended": 0, "gone": 0, "left": 0, "errors": [], "deferred": []})
        self.assertEqual((app.events, app.status_reads), ([], 0))


class RunCheck(unittest.TestCase):
    def check(self, app, started):
        return sessions.run_check(started, lambda: sessions.listed_in(app.status()), lambda session: app.hook(session, "--dev-end-session"),
                                  lambda: app.running)

    def test_none_left_passes_and_the_persons_sessions_are_not_counted(self):
        app = FakeApp()
        check, problem = self.check(app, ["e2e-a", "e2e-b"])
        self.assertEqual(problem, "")
        self.assertEqual(check, {"started": 2, "listed_after_cases": 0, "ended_after_run": 0, "still_listed": 0, "app_running": True})
        self.assertEqual(app.state(PERSON), "detached", "the person's session is never ended")

    def test_a_session_left_fails_the_run_by_count_and_is_ended_then(self):
        app = FakeApp()
        app.records.update({"e2e-a": "detached", "e2e-b": "detached"})
        check, problem = self.check(app, ["e2e-a", "e2e-b", "e2e-c"])
        self.assertEqual((check["listed_after_cases"], check["ended_after_run"], check["still_listed"]), (2, 2, 0))
        self.assertEqual(problem, "2 of the run's 3 session(s) were still listed in status --json after the last case (each "
                                  "case's sessions end when it ends); the runner ended 2 of them now")
        self.assertEqual(app.run_sessions(), [])
        self.assertEqual(app.state(PERSON), "detached")
        for session in ("e2e-a", "e2e-b", PERSON):
            self.assertNotIn(session, problem)

    def test_a_session_that_will_not_end_is_counted(self):
        app = FakeApp(refuses={"e2e-a"})
        app.records["e2e-a"] = "detached"
        check, problem = self.check(app, ["e2e-a"])
        self.assertEqual((check["listed_after_cases"], check["ended_after_run"], check["still_listed"]), (1, 0, 1))
        self.assertTrue(problem.endswith("the runner ended 0 of them now, and 1 would not end"), problem)

    def test_an_app_that_is_not_running_holds_none_and_is_not_started(self):
        app = FakeApp(running=False)
        check, problem = self.check(app, ["e2e-a"])
        self.assertEqual((problem, check["app_running"]), ("", False))
        self.assertEqual((app.events, app.status_reads), ([], 0))

    def test_a_run_that_started_no_session_reads_nothing(self):
        app = FakeApp()
        check, problem = self.check(app, [])
        self.assertEqual((problem, check["started"], app.status_reads), ("", 0, 0))

    def test_a_status_that_does_not_answer_fails_the_check(self):
        app = FakeApp(status_answers=False)
        check, problem = self.check(app, ["e2e-a"])
        self.assertIn("status --json did not answer after the last case", problem)
        self.assertNotIn("e2e-a", problem)


# MARK: A case's context


class ContextClose(unittest.TestCase):
    def context(self, app, route=None):
        ended = []

        def end(session_ids):
            ended.append(list(session_ids))
            return sessions.end_sessions(session_ids, lambda session: app.hook(session, "--dev-end-session"),
                                         lambda: sessions.listed_in(app.status()), lambda: app.running)
        return Context(app.scenarios, route=route, end_sessions=end), ended

    def test_helpers_stop_first_then_every_session_of_the_case_ends(self):
        app = FakeApp()
        ctx, ended = self.context(app)
        first = ctx.helper()
        second = ctx.helper()
        ctx.close()
        self.assertEqual(ended, [[first.session, second.session]])
        kinds = [event[0] for event in app.events if event[0] in ("stop", "end")]
        self.assertEqual(kinds, ["stop", "stop", "end", "end"])
        self.assertEqual(app.run_sessions(), [])
        self.assertEqual(ctx.session_end["ended"], 2)
        self.assertEqual(ctx.helpers, [])

    def test_a_reconnect_ends_its_session_once_after_the_checks(self):
        app = FakeApp()
        ctx, ended = self.context(app)
        helper = ctx.helper()
        helper.stop()
        self.assertEqual(app.state(helper.session), "detached", "the case sees its session detached, as before")
        again = ctx.helper(session=helper.session)
        self.assertEqual(app.state(again.session), "attached")
        ctx.close()
        self.assertEqual(ended, [[helper.session]])
        self.assertIsNone(app.state(helper.session))

    def test_on_nsevent_the_hosting_goes_back_before_the_helper_stops_and_the_session_ends(self):
        app = FakeApp()
        ctx, _ = self.context(app, route="nsevent")
        helper = ctx.helper()
        ctx.close()
        order = [event[0] for event in app.events if event[0] in ("hosting", "stop", "end")]
        self.assertEqual(order, ["hosting", "stop", "end"])
        self.assertIn(("hosting", helper.session, "hidden"), app.events)

    def test_the_sessions_end_even_when_a_helper_will_not_stop(self):
        app = FakeApp()
        ctx, ended = self.context(app)
        helper = ctx.helper()

        def stuck():
            raise TimeoutError("the helper did not exit")
        helper.stop = stuck
        with self.assertRaises(TimeoutError):
            ctx.close()
        self.assertEqual(ended, [[helper.session]])
        self.assertIsNone(app.state(helper.session))

    def test_without_an_ender_close_only_stops_the_helpers(self):
        app = FakeApp()
        ctx = Context(app.scenarios)
        helper = ctx.helper()
        ctx.close()
        self.assertEqual(app.state(helper.session), "detached")
        self.assertIsNone(ctx.session_end)


# MARK: The runner


def starts_helpers(count=1, then=None):
    """A case that starts `count` helpers through its context, then runs `then(ctx, helpers)`."""
    def run(ctx):
        helpers = [ctx.helper() for _ in range(count)]
        if then is not None:
            then(ctx, helpers)
    return run


class RunnerEndsEachCasesSessions(unittest.TestCase):
    def setUp(self):
        self.app = FakeApp()
        self.session = EndingSession(self.app)

    def tearDown(self):
        self.session.close()

    def test_a_passing_a_failing_a_skipped_and_a_crashing_case_each_end_their_sessions(self):
        def fail(ctx, helpers):
            raise CaseFailure("a check did not hold")

        def skip(ctx, helpers):
            raise CaseSkipped("not on this build")

        def crash(ctx, helpers):
            raise KeyError("boom")

        for case_id, function, status in (("passes", starts_helpers(2), "pass"), ("fails", starts_helpers(1, fail), "fail"),
                                          ("skips", starts_helpers(1, skip), "skipped"), ("crashes", starts_helpers(1, crash), "fail")):
            with self.subTest(case=case_id):
                result = self.session.run_case("demo", case_id, function)
                self.assertEqual(result["status"], status, result["detail"])
                self.assertEqual(result["sessions"]["left"], 0)
                self.assertEqual(result["sessions"]["ended"], result["sessions"]["started"])
                self.assertEqual(self.app.run_sessions(), [])
        self.assertEqual(len(self.session.ledger.started), 5)
        self.assertEqual(self.session.check_sessions(), ({"started": 5, "listed_after_cases": 0, "ended_after_run": 0,
                                                          "still_listed": 0, "app_running": True}, ""))

    def test_a_helper_a_suite_starts_on_its_own_is_ended_too(self):
        def direct(ctx):
            helper = ctx.scenarios.Helper(persistent=True, arguments=("--profile", "e2e-direct"))
            helper.stop()
        result = self.session.run_case("demo", "direct", direct)
        self.assertEqual((result["status"], result["sessions"]["ended"]), ("pass", 1), result)
        self.assertEqual(self.app.run_sessions(), [])

    def test_a_case_that_tests_a_detached_session_checks_it_before_it_ends(self):
        seen = []

        def detach_and_check(ctx, helpers):
            helpers[0].stop()
            seen.append(self.app.state(helpers[0].session))
            ctx.expect(seen[-1] == "detached", "the session did not detach")

        result = self.session.run_case("demo", "detached", starts_helpers(1, detach_and_check))
        self.assertEqual((result["status"], seen), ("pass", ["detached"]))
        self.assertEqual(self.app.run_sessions(), [])

    def test_a_session_a_case_left_with_the_app_quit_is_ended_by_the_next_case_once_the_app_runs(self):
        def quits_the_app(ctx, helpers):
            self.app.running = False  # the records stay: the next launch brings the session back (ofs-p26)

        result = self.session.run_case("demo", "quits", starts_helpers(1, quits_the_app))
        self.assertEqual((result["sessions"]["ended"], result["sessions"]["deferred"]), (0, [self.session.ledger.started[0]]))
        left = self.session.ledger.started[0]
        self.assertEqual(self.app.state(left), "detached", "nothing was sent to an app that is not running")

        self.app.running = True
        result = self.session.run_case("demo", "next", starts_helpers(1))
        self.assertEqual(result["sessions"]["ended"], 1, "the next case's own session")
        self.assertIsNone(self.app.state(left), "the earlier case's session was ended before the next case's")
        self.assertEqual((self.session.deferred_sessions, self.session.deferred_ends[-1]["ended"]), ([], 1))

    def test_a_session_left_with_the_app_quit_after_the_last_case_is_ended_by_starting_the_app(self):
        self.app.starts_on_demand = True

        def quits_the_app(ctx, helpers):
            self.app.running = False

        self.session.run_case("demo", "quits", starts_helpers(1, quits_the_app))
        left = self.session.ledger.started[0]
        check, problem = self.session.check_sessions()
        self.assertTrue(self.app.running, "the end hook started the app")
        self.assertIsNone(self.app.state(left))
        self.assertEqual((problem, check["listed_after_cases"], self.session.deferred_sessions), ("", 0, []))

    def test_a_session_the_case_ended_itself_counts_as_gone(self):
        def ends_its_own(ctx, helpers):
            ctx.expect(ctx.scenarios.dev_session_hook(helpers[0].session, "--dev-end-session").get("ended"), "not ended")

        result = self.session.run_case("demo", "ends-its-own", starts_helpers(1, ends_its_own))
        self.assertEqual(result["status"], "pass")
        self.assertEqual((result["sessions"]["ended"], result["sessions"]["gone"], result["sessions"]["left"]), (0, 1, 0))

    def test_a_session_that_will_not_end_does_not_fail_its_case_but_fails_the_run(self):
        stuck = []

        def remember(ctx, helpers):
            stuck.append(helpers[0].session)
            self.app.refuses.add(helpers[0].session)

        result = self.session.run_case("demo", "stuck", starts_helpers(1, remember))
        self.assertEqual(result["status"], "pass")
        self.assertEqual(result["sessions"]["left"], 1)
        check, problem = self.session.check_sessions()
        self.assertEqual((check["listed_after_cases"], check["still_listed"]), (1, 1))
        self.assertTrue(problem.startswith("1 of the run's 1 session(s) were still listed"), problem)
        report = runner.summarize([dict(result, required=True)], "demo", types.SimpleNamespace(route=None, provider="fixture"),
                                  sessions_check=check, sessions_problem=problem)
        self.assertFalse(report["ok"])
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            runner.print_text(report)
        text = printed.getvalue()
        self.assertIn("sessions: 1 of the case's 1 would not end", text)
        self.assertIn(f"sessions: {problem}", text)
        self.assertNotIn(PERSON, text)

    def test_the_observer_is_removed_when_the_session_closes(self):
        observers = self.app.scenarios.Helper.session_observers
        self.assertIn(self.session.ledger.observe, observers)
        self.session.close()
        self.assertNotIn(self.session.ledger.observe, observers)


class RunnerInParallelGroups(unittest.TestCase):
    def setUp(self):
        self.app = FakeApp()
        self.session = EndingSession(self.app, parallel=3)

    def tearDown(self):
        self.session.close()

    def test_each_case_of_a_group_ends_its_own_sessions_and_a_stray_ends_after_the_group(self):
        barrier = threading.Barrier(3)
        spawned = threading.Event()

        def together(ctx, helpers):
            barrier.wait(timeout=5)
            spawned.wait(timeout=5)  # every case is open while the stray's helper starts
            # Every case's sessions are still there while the group runs.
            for helper in helpers:
                ctx.expect(self.app.state(helper.session) == "attached", f"{helper.session} ended while its case ran")

        def spawns(ctx, helpers):
            barrier.wait(timeout=5)
            worker = threading.Thread(target=lambda: ctx.scenarios.Helper().stop())
            worker.start()
            worker.join()
            spawned.set()

        members = [("a", starts_helpers(1, together)), ("b", starts_helpers(2, together)), ("c", starts_helpers(1, spawns))]
        results = self.session.run_group("demo", members)
        self.assertEqual([r["status"] for r in results], ["pass"] * 3, [r["detail"] for r in results])
        self.assertTrue(all("parallel_attempt" not in r for r in results))
        self.assertEqual([r["sessions"]["ended"] for r in results], [1, 2, 1])
        self.assertEqual(len(self.session.stray_ends), 1)
        self.assertEqual(self.session.stray_ends[0]["ended"], 1)
        self.assertEqual(self.app.run_sessions(), [])
        self.assertEqual(len(self.session.ledger.started), 5)


class WholeRun(unittest.TestCase):
    """runner.main with a stand-in scenarios module and session: each case's sessions end with it, and the check after the
    last case passes, or fails by count when one is left, without naming the person's session."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="offstage-sessions-test-"))
        self.saved = (runner.load_suite, runner.Session, runner.sound_requests.collect)
        self.app = FakeApp()
        (self.root / "demo.required").write_text("one\ntwo\n")
        self.suite = types.SimpleNamespace(CASES={"one": starts_helpers(1), "two": starts_helpers(2)},
                                           SCOPES={"one": "session-local", "two": "session-local"})
        runner.load_suite = lambda suites_dir, name: self.suite
        scenarios = types.ModuleType("mcp_relay_scenarios")
        scenarios.SCRATCH = self.root / "scratch"
        scenarios.SCRATCH.mkdir()
        scenarios.dev_pause = lambda state: {"paused": False, "changed": False}
        scenarios.status_report = self.app.status
        scenarios.Helper = self.app.scenarios.Helper
        scenarios.dev_session_hook = self.app.hook
        sys.modules["mcp_relay_scenarios"] = scenarios
        self.sessions = []

        def stand_in(scenarios, arguments, activates, plays_silent_sound, recorder):
            session = EndingSession(self.app, parallel=arguments.parallel)
            session.provider = types.SimpleNamespace(start=lambda: "", before_case=lambda: "", finish=lambda: "", events=[],
                                                     summary=lambda: "")
            session.notifications = types.SimpleNamespace(start=lambda: "", before_case=lambda: "", finish=lambda: "", events=[],
                                                          summary=lambda: "")
            self.sessions.append(session)
            return session
        runner.Session = stand_in
        runner.sound_requests.collect = lambda since, until=None, pids=(), **_: {
            "since": since, "until": time.time(), "pids": [], "unnamed": [], "other_count": 0, "error": None, "offstage": []}

    def tearDown(self):
        runner.load_suite, runner.Session, runner.sound_requests.collect = self.saved
        sys.modules.pop("mcp_relay_scenarios", None)
        shutil.rmtree(self.root, ignore_errors=True)

    def run_main(self, *extra):
        with contextlib.redirect_stdout(io.StringIO()) as printed, contextlib.redirect_stderr(io.StringIO()) as errors:
            code = runner.main(["--suite", "demo", "--suites-dir", str(self.root), *extra])
        return code, printed.getvalue(), errors.getvalue()

    def test_a_run_whose_cases_end_their_sessions_passes_the_check(self):
        code, printed, _ = self.run_main("--json")
        report = json.loads(printed)
        self.assertEqual(code, 0, report)
        self.assertTrue(report["ok"])
        self.assertEqual(report["sessions_problem"], "")
        self.assertEqual(report["sessions_check"]["started"], 3)
        self.assertEqual([r["sessions"]["ended"] for r in report["results"]], [1, 2])
        self.assertEqual(self.app.run_sessions(), [])
        self.assertNotIn(PERSON, printed)
        self.assertEqual(self.sessions[0].session_observers, [], "the runner stops listening when the run ends")

    def test_the_text_output_says_none_is_left(self):
        code, printed, _ = self.run_main("--parallel", "2")
        self.assertEqual(code, 0, printed)
        self.assertIn("sessions: the run started 3 session(s), each ended with its case; status --json lists none of them "
                      "after the last case", printed)

    def test_a_session_left_after_the_last_case_fails_the_run_naming_only_the_count(self):
        def leaves_one(ctx):
            helper = ctx.helper()
            self.app.refuses.add(helper.session)  # the end hook will not end it while the case closes
            ctx.helper()

        def lets_go(ctx):
            self.app.refuses.clear()  # the check after the last case can end it
        self.suite.CASES = {"one": leaves_one, "two": lets_go}
        code, printed, errors = self.run_main("--json")
        report = json.loads(printed)
        self.assertEqual(code, 1)
        self.assertFalse(report["ok"])
        self.assertEqual([r["status"] for r in report["results"]], ["pass", "pass"], "what a case checks is unchanged")
        self.assertEqual(report["results"][0]["sessions"]["left"], 1)
        check = report["sessions_check"]
        self.assertEqual((check["started"], check["listed_after_cases"], check["ended_after_run"], check["still_listed"]), (2, 1, 1, 0))
        self.assertTrue(report["sessions_problem"].startswith("1 of the run's 2 session(s) were still listed"))
        self.assertIn("e2e.zsh: sessions: 1 of the run's 2 session(s)", errors)
        self.assertNotIn(PERSON, printed + errors)
        self.assertEqual(self.app.run_sessions(), [], "the runner ended the one left")
        self.assertEqual(self.app.state(PERSON), "detached")


if __name__ == "__main__":
    unittest.main()
