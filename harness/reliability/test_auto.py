"""auto.py's cases against stand-ins for the app: the helper, the scenarios module, the invariants and the sampler."""

import signal
import sys
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[0] / "e2e"))
sys.path.insert(0, str(HERE))

import auto  # noqa: E402
import criteria  # noqa: E402
import invariants as real_invariants  # noqa: E402 - harness/e2e/invariants.py: CounterSegments and the findings


def result(text="ok", error=False):
    return {"result": {"content": [{"type": "text", "text": text}], "isError": error}}


class FakeHelper:
    counter = 0

    def __init__(self, **options):
        FakeHelper.counter += 1
        self.session = f"fake-{FakeHelper.counter}"
        self.calls = []
        self.fail_reads_after = options.get("fail_reads_after")
        self.stopped = False
        for observer in list(type(self).session_observers):
            observer(self.session)

    def handshake(self):
        return result()

    def call(self, tool, arguments=None, timeout=15):
        self.calls.append((tool, (arguments or {}).get("mode")))
        if self.fail_reads_after is not None and len(self.calls) > self.fail_reads_after:
            return None
        return result()

    def stop(self):
        self.stopped = True


class FakeReply:
    def __init__(self, response):
        self.is_error = bool((response or {}).get("result", {}).get("isError", response is None))


class FakeScenarios:
    Helper = FakeHelper
    HELPER = "offstage-mcp"

    def __init__(self):
        FakeHelper.session_observers = []

    def fixture_server(self):
        return SimpleNamespace(ORIGIN="http://127.0.0.1:1", Reply=FakeReply)

    def ensure(self):
        return [("bbc", "http://b"), ("wikipedia", "http://w")]


class FakeInvariants:
    COUNTER_KEYS = ("activations", "frontmost_changes", "own_windows_on_display", "active_outside_injection")

    @staticmethod
    def app_pid(label):
        return 42

    @staticmethod
    def read_counters(helper):
        return SimpleNamespace(counters={k: 0 for k in FakeInvariants.COUNTER_KEYS}, error="")

    @staticmethod
    def evaluate(before, after, samples, own):
        return [SimpleNamespace(as_dict=lambda n=n: {"name": n, "status": "ok", "detail": ""}) for n in criteria.INVARIANTS]


class FakeSampler:
    def mark(self):
        return 0

    def since(self, mark):
        return []


def make_run():
    scenarios = FakeScenarios()
    scenarios.fixture_server = lambda: SimpleNamespace(ORIGIN="http://127.0.0.1:1", Reply=FakeReply,
                                                       ensure_corpus_server=scenarios.ensure)
    return auto.Run(scenarios, FakeInvariants, FakeSampler(), "label", threading.Event())


class ContentionCaseTests(unittest.TestCase):
    def test_the_case_times_50_calls_alone_and_50_under_load_and_judges_as_passing(self):
        run = make_run()
        facts = auto.contention_case(run, calls=50)
        self.assertEqual((len(facts["solo_ms"]), len(facts["loaded_ms"]), facts["b_calls_made"]), (50, 50, 50))
        self.assertGreaterEqual(facts["a_calls"], 1)
        self.assertEqual((facts["b_unanswered"], facts["a_unanswered"]), (0, 0))
        checks = criteria.judge_contention(facts, 50)
        self.assertTrue(criteria.case_passed(checks), [c for c in checks if not c["pass"]])

    def test_the_helpers_are_stopped_and_sessions_noted(self):
        run = make_run()
        helpers = []
        original = FakeHelper.__init__

        def remember(self, **options):
            original(self, **options)
            helpers.append(self)

        FakeHelper.__init__ = remember
        try:
            auto.contention_case(run, calls=3)
        finally:
            FakeHelper.__init__ = original
        self.assertTrue(helpers and all(helper.stopped for helper in helpers))
        self.assertEqual(run.sessions, [helper.session for helper in helpers])

    def test_a_window_aborts_the_case(self):
        run = make_run()
        run.abort.set()
        with self.assertRaises(auto.RunAborted):
            auto.contention_case(run, calls=3)

    def test_the_corpus_without_wikipedia_is_reported_not_raised(self):
        run = make_run()
        run.scenarios.ensure = lambda: [("bbc", "http://b")]
        self.assertIn("problem", auto.contention_case(run, calls=3))


# MARK: SIGKILL, against a stand-in app


ZERO = {key: 0 for key in real_invariants.COUNTER_KEYS}
PAGE_MARKER = "nav-target.html"


class FakeClock:
    """Time for the case without waiting: `sleep` moves the calling thread's clock on. A thread's clock starts from the main
    thread's at its first reading, so each reconnect thread counts its own waits from about the kill."""

    def __init__(self):
        self.shared = 1000.0
        self.local = threading.local()

    def _now(self):
        if not hasattr(self.local, "now"):
            self.local.now = self.shared
        return self.local.now

    def monotonic(self):
        return self._now()

    def time(self):
        return self._now()

    def sleep(self, seconds):
        self.local.now = self._now() + max(0.0, seconds)
        if threading.current_thread() is threading.main_thread():
            self.shared = self.local.now


class FakeApp:
    """The app across a SIGKILL: its launchd pid, counters that start at 0 in each process, the sessions and pages it knows
    (lost with the process), its WebContent pids, and the profile's cookie on disk (kept)."""

    def __init__(self, clock):
        self.clock = clock
        self.lock = threading.Lock()
        self.pid, self.next_pid = 500, 600
        self.counters = dict(ZERO)
        self.sessions, self.pages = set(), {}
        self.web_content = {11, 12}
        self.cookie = None
        self.killed = False
        self.events = []
        # Knobs for the tests.
        self.status_offset = 0  # app_status's appPID differs from launchd's
        self.launchd_answers = []  # app_pid_from_launchd's answers, in order, before the real pid
        self.silent = set()  # sessions whose calls get no answer after the kill
        self.activate_in_first_process = False  # a navigate in the first process counts an activation
        self.counter_error_after_relaunch = False
        self.failing = {}  # scenario function name -> exception to raise

    def ensure_up(self):
        with self.lock:
            if self.pid is None:
                self.pid, self.next_pid = self.next_pid, self.next_pid + 100
                self.counters, self.sessions, self.pages = dict(ZERO), set(), {}
                self.events.append(("relaunch", self.pid))

    def kill(self, pid, sig):
        self.events.append(("kill", pid, sig))
        if pid != self.pid:
            raise ProcessLookupError(pid)
        self.pid, self.killed, self.web_content = None, True, set()


def reply(text="ok", error=False, url=None, body=""):
    return {"result": {"content": [{"type": "text", "text": text}], "isError": error, "_url": url, "_body": body}}


class SigkillHelper:
    """offstage-mcp as the case drives it: a new helper connects (starting the app); an old one whose app went away answers a
    retryable error once and reconnects, as its relay does."""

    session_observers = []
    app = None
    counter = 0
    made = []

    def __init__(self, session=None, persistent=False, arguments=(), **_):
        SigkillHelper.counter += 1
        self.session = session or f"h-{SigkillHelper.counter}"
        self.persistent, self.arguments = persistent, tuple(arguments)
        self.connected, self.stopped, self.handshakes = None, False, 0
        type(self).made.append(self)
        for observer in list(type(self).session_observers):
            observer(self.session)

    def handshake(self):
        app = type(self).app
        app.ensure_up()
        self.connected, self.handshakes = app.pid, self.handshakes + 1
        app.sessions.add(self.session)
        return reply("initialized")

    def call(self, tool, arguments=None, timeout=15):
        app, arguments = type(self).app, arguments or {}
        assert not self.stopped, "a call through a stopped helper"
        if app.killed and self.session in app.silent:
            app.clock.sleep(timeout)
            return None
        if self.connected != app.pid or app.pid is None:
            app.ensure_up()
            self.connected = app.pid
            app.sessions.add(self.session)
            return {"jsonrpc": "2.0", "error": {"code": -32050, "message": "retry", "data": {"retryable": True}}}
        if tool == "navigate":
            url = arguments["url"]
            if "/api/set-cookie" in url:
                app.cookie = url.split("value=")[1].split("&")[0]
            if app.activate_in_first_process and not app.killed:
                app.counters["activations"] += 1
            app.pages[self.session] = url
            return reply("Navigated", url=url)
        url = app.pages.get(self.session)
        if url is None:
            return reply("Read the page", url="about:blank", body="")
        if url.endswith("/api/cookies"):
            body = f"{auto.COOKIE_NAME}={app.cookie}" if self.persistent and app.cookie else ""
            return reply("Read the page", url=url, body=body)
        return reply(f"Read the page\nurl: {url}", url=url, body="fixture text")

    def stop(self):
        self.stopped = True


class RawReply:
    def __init__(self, response):
        result = (response or {}).get("result") or {}
        self.is_error = bool(result.get("isError"))
        self.text = ((result.get("content") or [{}])[0]).get("text", "")
        self.url = result.get("_url")
        self.body = result.get("_body", "")


class SigkillScenarios:
    Helper = SigkillHelper
    HELPER = "offstage-mcp"

    def __init__(self, app):
        self.app = app
        SigkillHelper.session_observers, SigkillHelper.app, SigkillHelper.counter, SigkillHelper.made = [], app, 0, []

    def _maybe_fail(self, name):
        if name in self.app.failing:
            raise self.app.failing[name]

    def fixture_server(self):
        return SimpleNamespace(ORIGIN="http://127.0.0.1:1", Reply=RawReply, ReadReply=RawReply)

    def app_pid_from_launchd(self):
        return self.app.launchd_answers.pop(0) if self.app.launchd_answers else self.app.pid

    def app_status(self):
        self.app.ensure_up()
        return {"appPID": self.app.pid + self.app.status_offset,
                "sessions": [{"claudeSessionID": session} for session in sorted(self.app.sessions)]}

    def elapsed_seconds(self, pid):
        return 30

    def app_web_content_pids(self):
        self._maybe_fail("app_web_content_pids")
        return sorted(self.app.web_content)

    def is_web_content(self, pid):
        return pid in self.app.web_content

    def process_exists(self, pid):
        return pid == self.app.pid

    def wait_until(self, condition, timeout=10, interval=0.02):
        return bool(condition())

    def dev_forget_profile_store(self, session):
        self.app.events.append(("forget", session))
        return "STORE"

    def dev_quit_and_wait(self):
        self.app.events.append(("quit",))
        self.app.pid = None
        return "quit", True

    def delete_store(self, store):
        self.app.events.append(("delete", store))

    def store_folders(self, store):
        return []


class SigkillInvariants:
    """The real CounterSegments and findings over the stand-in app's counters."""
    CounterSegments = real_invariants.CounterSegments
    evaluate_delta = staticmethod(real_invariants.evaluate_delta)
    app = None

    @classmethod
    def app_pid(cls, label):
        return cls.app.pid

    @classmethod
    def read_counters(cls, helper):
        cls.app.ensure_up()  # --counters starts the app
        if cls.app.counter_error_after_relaunch and cls.app.killed:
            return real_invariants.Reading(error="--counters exited 1")
        return real_invariants.Reading(counters=dict(cls.app.counters))


class FakeKeeper:
    def __init__(self, app):
        self.app, self.ended, self.marked = app, [], []

    def end_case(self, sessions):
        self.app.events.append(("end", tuple(sessions)))
        self.ended.append(list(sessions))
        return {"ended": len(sessions), "deferred": [], "left": 0}

    def mark_ended(self, session):
        self.marked.append(session)


class FakeNotifications:
    def __init__(self, app, problem=""):
        self.app, self.problem, self.calls = app, problem, []

    def before_case(self):
        self.calls.append(self.app.pid)
        return self.problem


class SigkillCaseTests(unittest.TestCase):
    def setUp(self):
        self.clock = FakeClock()
        self.app = FakeApp(self.clock)
        SigkillInvariants.app = self.app
        self.keeper = FakeKeeper(self.app)
        self.notifications = FakeNotifications(self.app)
        self.run_ = auto.Run(SigkillScenarios(self.app), SigkillInvariants, FakeSampler(), "label", threading.Event(),
                             keeper=self.keeper, notifications=self.notifications)

    def sigkill(self):
        with mock.patch.object(auto, "time", self.clock), mock.patch.object(auto.os, "kill", side_effect=self.app.kill) as kill:
            self.kill = kill
            return auto.sigkill_case(self.run_, tag="t")

    def test_a_good_stand_in_run_judges_as_passing(self):
        facts = self.sigkill()
        checks = criteria.judge_sigkill(facts)
        self.assertTrue(criteria.case_passed(checks), [c for c in checks if not c["pass"]])
        self.kill.assert_called_once_with(500, signal.SIGKILL)
        for key in ("sessions_before", "web_content_alive", "pid_after", "helpers", "login", "invariants"):
            self.assertIn(key, facts)
        self.assertEqual((facts["sessions_before"], facts["pid_before"], facts["pid_after"]), (3, 500, 600))
        self.assertTrue(all(helper["usable_after"] for helper in facts["helpers"]))
        self.assertTrue(facts["login"]["persistent_cookie_kept"])

    def test_the_first_session_reconnects_through_a_new_helper_with_its_own_initialize(self):
        facts = self.sigkill()
        first = facts["helpers"][0]
        self.assertEqual((first["reconnect"], first["session"], first["handshake_ok"]), ("mcp", "h-1", True))
        self.assertEqual([helper["reconnect"] for helper in facts["helpers"][1:]], ["relay", "relay"])
        self.assertEqual([helper["restoration"] for helper in facts["helpers"]], ["empty"] * 3)
        self.assertEqual(self.run_.sessions.count("h-1"), 3)  # the first helper, the new one after the kill, the cleaner

    def test_the_relaunched_app_gets_the_notification_opt_out(self):
        self.sigkill()
        self.assertEqual(self.notifications.calls, [600])

    def test_a_relaunched_app_that_refuses_the_opt_out_stops_the_case(self):
        self.notifications.problem = "the app did not confirm that its notifications are off"
        facts = self.sigkill()
        self.assertIn("did not confirm", facts["problem"])
        self.assertNotIn("usable_after", facts["helpers"][0])  # no call after the relaunch
        failed = [c["name"] for c in criteria.judge_sigkill(facts) if not c["pass"]]
        self.assertIn("the relaunched app turned its notifications off for the run", failed)

    def test_the_other_sessions_end_before_the_quit_and_the_profile_session_is_marked(self):
        facts = self.sigkill()
        events = [event[0] for event in self.app.events]
        self.assertLess(events.index("end"), events.index("quit"))
        self.assertEqual(self.keeper.ended, [["h-2", "h-3"]])
        self.assertEqual(self.keeper.marked, ["h-1"])
        self.assertEqual(facts["cleanup"], {"store_deleted": True})

    def test_a_launchd_pid_that_is_not_the_apps_own_kills_nothing(self):
        self.app.status_offset = 1
        facts = self.sigkill()
        self.kill.assert_not_called()
        self.assertIn("nothing was killed", facts["problem"])
        checks = criteria.judge_sigkill(facts)
        self.assertEqual((checks[0]["name"], checks[0]["pass"]), ("the case ran its steps", False))
        self.assertIn(("quit",), self.app.events)  # the cleanup ran

    def test_a_pid_that_changed_just_before_the_kill_kills_nothing(self):
        self.app.launchd_answers = [500, 777]
        facts = self.sigkill()
        self.kill.assert_not_called()
        self.assertIn("just before the kill", facts["problem"])

    def test_a_helper_that_never_answers_fails_its_reconnect_check(self):
        self.app.silent = {"h-2"}
        facts = self.sigkill()
        self.assertTrue(facts["helpers"][1]["timed_out"])
        names = [c["name"] for c in criteria.judge_sigkill(facts) if not c["pass"]]
        self.assertTrue(any(name.startswith("helper 2: its next call succeeded") for name in names), names)
        self.assertFalse(any(name.startswith(("helper 1:", "helper 3:")) for name in names), names)

    def test_an_exception_still_runs_the_cleanup(self):
        self.app.failing["app_web_content_pids"] = RuntimeError("status --json failed")
        with self.assertRaises(RuntimeError):
            self.sigkill()
        self.kill.assert_not_called()
        self.assertIn(("forget", "h-1"), self.app.events)
        self.assertIn(("quit",), self.app.events)
        self.assertEqual(self.keeper.ended, [["h-2", "h-3"]])
        self.assertTrue(SigkillHelper.made and all(helper.stopped for helper in SigkillHelper.made))

    def test_an_activation_in_the_first_process_is_seen(self):
        self.app.activate_in_first_process = True
        facts = self.sigkill()
        never_active = next(f for f in facts["invariants"] if f["name"] == "never-active")
        self.assertEqual(never_active["status"], "violated")

    def test_unreadable_counters_after_the_relaunch_violate_every_invariant(self):
        self.app.counter_error_after_relaunch = True
        facts = self.sigkill()
        self.assertEqual([f["status"] for f in facts["invariants"]], ["violated"] * 3)
        self.assertTrue(all("counters unavailable" in f["detail"] for f in facts["invariants"]))


class HelperTests(unittest.TestCase):
    def test_answers(self):
        self.assertTrue(auto.is_answer(result(error=True)))
        self.assertFalse(auto.is_clean_answer(result(error=True)))
        self.assertTrue(auto.is_clean_answer(result()))
        self.assertFalse(auto.is_answer(None))
        self.assertFalse(auto.is_answer({"error": {"code": -32050}}))
        self.assertEqual(auto.body_text(result("hello")), "hello")
        self.assertEqual(auto.body_text(None), "")


if __name__ == "__main__":
    unittest.main()
