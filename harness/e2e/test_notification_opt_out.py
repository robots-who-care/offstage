"""Checks the e2e runner's notification opt-out (ofs-ml8.5) against a fake app, without the app: run
`python3 -B -I harness/e2e/test_notification_opt_out.py`. Starts nothing and sends nothing."""

import argparse
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import runner  # noqa: E402
from notifications import OFF_FOR_TESTS, NotificationOptOut  # noqa: E402


class FakeApp:
    """The dev hook and launchd pid of an app that may refuse dev hooks, predate the hook, or restart."""

    def __init__(self, hooks=True, knows_hook=True, pid=100, has_center=True):
        self.hooks = hooks
        self.knows_hook = knows_hook
        self.pid = pid
        self.has_center = has_center
        self.off = False
        self.sent = []
        self.restart_on_send = None  # a pid launchd gives the app while the next send is in flight

    def send(self, state):
        self.sent.append(state)
        if self.pid is None:
            self.pid = 200  # the hook starts the app through launchd
        if not self.hooks:
            return {"error": "exit 1: dev hooks are disabled in this build"}
        if not self.knows_hook:
            return {"error": "exit 1: unknown command dev-notifications"}
        changed = False
        if state in ("off", "on"):
            changed = self.off != (state == "off")
            self.off = state == "off"
        posting = OFF_FOR_TESTS if self.off else ("on" if self.has_center else "unavailable")
        answer = {"posting": posting, "authorization": "not_determined", "authorization_requested": False, "waits": []}
        if state != "status":
            answer["changed"] = changed
        if self.restart_on_send is not None:  # the old process answered, then quit
            self.restart(self.restart_on_send)
            self.restart_on_send = None
        return answer

    def restart(self, pid):
        """launchd started a new process: it posts again."""
        self.pid, self.off = pid, False

    def opt_out(self):
        return NotificationOptOut(send=self.send, pid=lambda: self.pid)


class OptOut(unittest.TestCase):
    def test_a_run_turns_notifications_off_at_the_start_and_back_on_at_the_end(self):
        app = FakeApp()
        opt_out = app.opt_out()
        self.assertEqual(opt_out.start(), "")
        self.assertTrue(app.off)
        self.assertEqual(opt_out.before_case(), "")
        self.assertEqual(opt_out.before_case(), "")
        self.assertEqual(app.sent, ["off"], "an unchanged app process is not asked again")
        self.assertEqual(opt_out.finish(), "")
        self.assertFalse(app.off)
        self.assertEqual(app.sent, ["off", "on"])
        self.assertEqual([event["to"] for event in opt_out.events], ["off", "on"])
        self.assertIn("off (start of the run), on (end of the run)", opt_out.summary())

    def test_a_restarted_app_is_turned_off_again_before_the_next_case(self):
        app = FakeApp()
        opt_out = app.opt_out()
        opt_out.start()
        app.restart(101)
        self.assertEqual(opt_out.before_case(), "")
        self.assertTrue(app.off)
        self.assertEqual(opt_out.events[-1]["why"], "the app restarted")
        self.assertEqual(opt_out.confirmed_pid, 101)

    def test_an_app_that_restarts_during_the_send_is_sent_off_again(self):
        app = FakeApp()
        app.restart_on_send = 101
        opt_out = app.opt_out()
        self.assertEqual(opt_out.start(), "")
        self.assertEqual(app.sent, ["off", "off"], "the first answer came from a process that is gone")
        self.assertTrue(app.off)
        self.assertEqual(opt_out.confirmed_pid, 101)

    def test_a_stopped_or_new_app_is_left_alone_at_the_end(self):
        app = FakeApp()
        opt_out = app.opt_out()
        opt_out.start()
        app.pid = None
        self.assertEqual(opt_out.finish(), "")
        self.assertEqual(app.sent, ["off"], "asking an app that quit would start it, and a new one posts already")
        app = FakeApp()
        opt_out = app.opt_out()
        opt_out.start()
        app.pid = 300
        self.assertEqual(opt_out.finish(), "")
        self.assertEqual(app.sent, ["off"])

    def test_without_a_readable_pid_every_case_sends_off_and_the_end_still_sends_on(self):
        app = FakeApp(pid=None)
        opt_out = NotificationOptOut(send=app.send, pid=lambda: None)
        self.assertEqual(opt_out.start(), "")
        self.assertEqual(opt_out.before_case(), "")
        self.assertEqual(app.sent, ["off", "off"])
        self.assertEqual(opt_out.events[-1]["why"], "the app's pid cannot be read")
        self.assertEqual(opt_out.finish(), "")
        self.assertEqual(app.sent, ["off", "off", "on"])

    def test_a_signature_that_refuses_dev_hooks_fails_the_start_and_the_end_sends_nothing(self):
        app = FakeApp(hooks=False)
        opt_out = app.opt_out()
        problem = opt_out.start()
        self.assertIn("did not confirm that its notifications are off", problem)
        self.assertIn("dev hooks are disabled", problem)
        self.assertEqual(opt_out.finish(), "")
        self.assertEqual(app.sent, ["off"])

    def test_an_app_that_predates_the_hook_fails_the_start(self):
        self.assertIn("unknown command", FakeApp(knows_hook=False).opt_out().start())

    def test_an_answer_that_is_not_off_for_tests_fails_the_start(self):
        for answer in [{"posting": "on"}, {"posting": "unavailable"}, {}, None, "off"]:
            opt_out = NotificationOptOut(send=lambda state, answer=answer: answer, pid=lambda: 100)
            self.assertIn("did not confirm", opt_out.start(), answer)
            self.assertFalse(opt_out.confirmed)

    def test_a_refused_send_before_a_case_is_the_problem_and_keeps_asking(self):
        app = FakeApp()
        opt_out = app.opt_out()
        opt_out.start()
        app.restart(101)
        app.hooks = False
        self.assertIn("the app restarted", opt_out.before_case())
        self.assertFalse(opt_out.confirmed)
        app.hooks = True
        self.assertEqual(opt_out.before_case(), "", "the next case asks again")
        self.assertTrue(app.off)

    def test_an_app_that_stays_off_at_the_end_fails_the_run(self):
        app = FakeApp()
        opt_out = app.opt_out()
        opt_out.start()
        app.hooks = False
        self.assertIn("did not turn its notifications back on", opt_out.finish())
        opt_out = NotificationOptOut(send=lambda state: {"posting": OFF_FOR_TESTS}, pid=lambda: 100)
        opt_out.start()
        self.assertIn("did not turn its notifications back on", opt_out.finish())

    def test_a_run_that_never_sent_has_no_summary(self):
        self.assertEqual(FakeApp().opt_out().summary(), "")

    def test_a_process_turned_off_is_turned_back_on_after_a_later_check_failed(self):
        """The confirmation is lost (the pid could not be read once, and the send then got no answer), but the process the
        run turned off is still the app: the end turns it back on and does not forget it."""
        app = FakeApp()
        unreadable = []  # pid reads that fail before the app's own pid is read again
        opt_out = NotificationOptOut(send=app.send, pid=lambda: unreadable.pop() if unreadable else app.pid)
        self.assertEqual(opt_out.start(), "")
        unreadable.append(None)
        send = app.send
        opt_out._send_hook = lambda state: {"error": "exit 1: offstage-mcp: the app did not answer in time", "no_answer": True}
        self.assertIn("did not answer in time", opt_out.before_case())
        self.assertFalse(opt_out.confirmed)
        self.assertTrue(app.off, "the process is still off")
        opt_out._send_hook = send
        self.assertEqual(opt_out.finish(), "")
        self.assertFalse(app.off, "the person's app stayed silent after the run")
        self.assertEqual(app.sent[-1], "on")

    def test_a_process_left_off_by_a_restart_during_the_sends_is_turned_back_on(self):
        """The app restarts during both sends: the run stops, and the process that took the second `off` is turned back on."""
        app = FakeApp()
        restarts = iter([101, 102])

        def send(state):
            answer = app.send(state)
            if state == "off":
                new = next(restarts, None)
                if new is not None:
                    app.pid = new  # launchd's new process, which took this off before the pid was read
                    app.off = True
            return answer
        opt_out = NotificationOptOut(send=send, pid=lambda: app.pid)
        self.assertIn("the app restarted while its notifications were turned off", opt_out.start())
        self.assertTrue(app.off)
        self.assertEqual(opt_out.finish(), "")
        self.assertFalse(app.off)
        self.assertEqual(app.sent, ["off", "off", "on"])

    def test_a_send_that_raises_is_not_a_confirmation_and_is_turned_back_on(self):
        app = FakeApp()

        def send(state):
            if state == "off":
                app.send(state)  # applied, then the helper hung past its time limit
                raise TimeoutError("offstage-mcp did not exit in 60 s")
            return app.send(state)
        opt_out = NotificationOptOut(send=send, pid=lambda: app.pid)
        problem = opt_out.start()
        self.assertIn("TimeoutError", problem)
        self.assertEqual(opt_out.events[0]["answer"]["no_answer"], True)
        self.assertEqual(opt_out.finish(), "")
        self.assertFalse(app.off)

    def test_the_apps_own_refusal_is_not_a_process_to_turn_back_on(self):
        for answer in [{"error": "dev hooks are disabled in this build"}, {"posting": "on", "changed": False}]:
            sent = []
            opt_out = NotificationOptOut(send=lambda state, answer=answer: sent.append(state) or answer, pid=lambda: 100)
            self.assertIn("did not confirm", opt_out.start())
            self.assertEqual(opt_out.finish(), "", answer)
            self.assertEqual(sent, ["off"], f"{answer}: the end asked an app that never turned off")

    def test_an_on_that_raises_fails_the_run(self):
        app = FakeApp()
        opt_out = app.opt_out()
        opt_out.start()
        opt_out._send_hook = lambda state: (_ for _ in ()).throw(OSError("no helper"))
        self.assertIn("OSError: no helper", opt_out.finish())


class RunnerWiring(unittest.TestCase):
    """runner.Session.execute checks the opt-out before each case, before the provider, and a case it cannot confirm for
    does not run."""

    def session(self, notifications_problem="", provider_problem=""):
        session = object.__new__(runner.Session)  # no window sampler, no helper: only execute() is used
        session.helper_binary = Path("/nonexistent/offstage-mcp")
        session.activates_for_test = False
        session.plays_silent_sound = False
        session.arguments = argparse.Namespace(route=None, provider="fixture")
        session.provider = argparse.Namespace(before_case=lambda: provider_problem)
        session.notifications = argparse.Namespace(before_case=lambda: notifications_problem)
        return session

    def test_a_case_runs_when_the_opt_out_holds(self):
        ran = []
        self.assertEqual(self.session().execute(None, lambda context: ran.append(True)), ("pass", ""))
        self.assertEqual(ran, [True])

    def test_a_case_does_not_run_when_the_opt_out_cannot_be_confirmed(self):
        ran = []
        status, detail = self.session("the app restarted: refused", "also refused").execute(None, lambda context: ran.append(True))
        self.assertEqual((status, ran), ("fail", []))
        self.assertEqual(detail, "notifications: the app restarted: refused")

    def test_ensure_provider_turns_notifications_off_again_too(self):
        self.assertEqual(self.session().ensure_provider(), "")
        self.assertEqual(self.session("refused").ensure_provider(), "notifications: refused")
        self.assertEqual(self.session("refused", "no fixture").ensure_provider(), "no fixture; notifications: refused")

    def test_a_failure_to_turn_notifications_back_on_fails_the_report(self):
        arguments = argparse.Namespace(route=None, provider="fixture", parallel=1)
        report = runner.summarize([], "demo", arguments, notifications_problem="the app did not turn its notifications back on")
        self.assertFalse(report["ok"])
        self.assertEqual(report["notifications_problem"], "the app did not turn its notifications back on")
        self.assertTrue(runner.summarize([], "demo", arguments, notification_opt_out=[{"to": "off"}])["ok"])


if __name__ == "__main__":
    unittest.main()
