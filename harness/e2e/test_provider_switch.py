"""Checks the e2e runner's credential-provider switch (ofs-57v.3) against a fake app, without the app: run
`python3 -B -I harness/e2e/test_provider_switch.py`. Starts nothing and sends nothing."""

import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from provider import ProviderSwitch  # noqa: E402


class FakeApp:
    """The dev hook, status and launchd pid of an app that may carry the fixture provider and may refuse dev hooks."""

    def __init__(self, has_fixture=True, hooks=True, provider="1password", pid=100, fixture_state="ready"):
        self.has_fixture = has_fixture
        self.hooks = hooks
        self.provider = provider
        self.pid = pid
        self.fixture_state = fixture_state
        self.sent = []

    def select(self, name):
        self.sent.append(name)
        if self.pid is None:
            self.pid = 200  # the hook starts the app through launchd
        if not self.hooks:
            return {"error": "dev hooks are disabled in this build"}
        if name == "fixture" and not self.has_fixture:
            return {"error": "this build has no fixture provider: only dev builds carry it"}
        previous, self.provider = self.provider, name
        state = self.fixture_state if name == "fixture" else "needs_approval"
        return {"provider": name, "previous": previous, "state": state, "available": ["1password", "fixture"]}

    def status(self):
        return {"app": {"credentials": {"provider": self.provider, "state": "ready"}}}

    def restart(self, pid):
        """launchd started a new process: it begins on 1password."""
        self.pid, self.provider = pid, "1password"

    def switch(self, wanted):
        return ProviderSwitch(wanted, select=self.select, status=self.status, pid=lambda: self.pid)


class FixtureRuns(unittest.TestCase):
    def test_a_run_switches_to_fixture_at_the_start_and_back_at_the_end(self):
        app = FakeApp()
        switch = app.switch("fixture")
        self.assertEqual(switch.start(), "")
        self.assertEqual(app.provider, "fixture")
        self.assertEqual(switch.before_case(), "")
        self.assertEqual(switch.before_case(), "")
        self.assertEqual(app.sent, ["fixture"], "an unchanged app process is not asked again")
        self.assertEqual(switch.finish(), "")
        self.assertEqual(app.provider, "1password")
        self.assertEqual(app.sent, ["fixture", "1password"])
        self.assertEqual([event["to"] for event in switch.events], ["fixture", "1password"])
        self.assertIn("fixture (start of the run), 1password (end of the run)", switch.summary())

    def test_a_restarted_app_is_switched_again_before_the_next_case(self):
        app = FakeApp()
        switch = app.switch("fixture")
        switch.start()
        app.restart(pid=101)
        self.assertEqual(switch.before_case(), "")
        self.assertEqual(app.provider, "fixture")
        self.assertEqual(switch.events[-1]["why"], "the app restarted")
        self.assertEqual(switch.finish(), "")
        self.assertEqual(app.sent, ["fixture", "fixture", "1password"])

    def test_a_stopped_or_new_app_is_left_alone_at_the_end(self):
        app = FakeApp()
        switch = app.switch("fixture")
        switch.start()
        app.pid = None
        self.assertEqual(switch.finish(), "")
        self.assertEqual(app.sent, ["fixture"], "asking a stopped app would start it")

        app = FakeApp()
        switch = app.switch("fixture")
        switch.start()
        app.restart(pid=300)
        self.assertEqual(switch.finish(), "")
        self.assertEqual(app.sent, ["fixture"], "a process the run did not switch is on 1password already")

    def test_without_a_readable_pid_every_case_switches_and_the_end_still_puts_1password_back(self):
        app = FakeApp()
        switch = ProviderSwitch("fixture", select=app.select, status=app.status, pid=lambda: None)
        self.assertEqual(switch.start(), "")
        self.assertEqual(switch.before_case(), "")
        self.assertEqual(switch.finish(), "")
        self.assertEqual(app.sent, ["fixture", "fixture", "1password"])
        self.assertEqual(app.provider, "1password")

    def test_an_app_that_is_not_running_is_started_by_the_switch(self):
        app = FakeApp(pid=None)
        switch = app.switch("fixture")
        self.assertEqual(switch.start(), "")
        self.assertEqual(switch.switched_pid, 200)
        self.assertEqual(switch.before_case(), "")
        self.assertEqual(app.sent, ["fixture"])

    def test_a_build_without_the_fixture_provider_fails_the_start_with_its_reason(self):
        app = FakeApp(has_fixture=False)
        switch = app.switch("fixture")
        problem = switch.start()
        self.assertIn("this build has no fixture provider", problem)
        self.assertEqual(app.provider, "1password")
        self.assertEqual(switch.finish(), "", "nothing to put back")
        self.assertEqual(app.sent, ["fixture"])

    def test_a_signature_that_refuses_dev_hooks_fails_the_start(self):
        app = FakeApp(hooks=False)
        self.assertIn("dev hooks are disabled", app.switch("fixture").start())

    def test_a_fixture_provider_that_is_not_ready_fails_the_start(self):
        app = FakeApp(fixture_state="unavailable")
        self.assertIn("the fixture provider is not ready", app.switch("fixture").start())

    def test_a_fixture_provider_that_switched_but_is_not_ready_is_put_back_at_the_end(self):
        app = FakeApp(fixture_state="unavailable")
        switch = app.switch("fixture")
        self.assertIn("the fixture provider is not ready", switch.start())
        self.assertEqual(app.provider, "fixture", "the app switched even though the provider is not ready")
        self.assertEqual(switch.finish(), "")
        self.assertEqual(app.sent, ["fixture", "1password"])
        self.assertEqual(app.provider, "1password")

    def test_a_restarted_app_that_switched_but_is_not_ready_is_put_back_at_the_end(self):
        app = FakeApp()
        switch = app.switch("fixture")
        switch.start()
        app.restart(pid=103)
        app.fixture_state = "unavailable"
        self.assertIn("the fixture provider is not ready", switch.before_case())
        self.assertEqual(switch.finish(), "", "the new process is the one switched, so it is the one put back")
        self.assertEqual(app.sent, ["fixture", "fixture", "1password"])
        self.assertEqual(app.provider, "1password")

    def test_a_refused_switch_before_a_case_is_the_problem(self):
        app = FakeApp()
        switch = app.switch("fixture")
        switch.start()
        app.restart(pid=102)
        app.hooks = False
        self.assertIn("dev hooks are disabled", switch.before_case())


class OnePasswordRuns(unittest.TestCase):
    def test_a_1password_run_sends_nothing(self):
        app = FakeApp()
        switch = app.switch("1password")
        self.assertEqual(switch.start(), "")
        self.assertEqual(switch.before_case(), "")
        self.assertEqual(switch.finish(), "")
        self.assertEqual(app.sent, [])
        self.assertEqual(switch.summary(), "")

    def test_a_1password_run_puts_back_an_app_left_on_fixture(self):
        app = FakeApp(provider="fixture")
        switch = app.switch("1password")
        self.assertEqual(switch.start(), "")
        self.assertEqual(app.provider, "1password")
        self.assertEqual(app.sent, ["1password"])
        self.assertEqual(switch.events[0]["why"], "the app was still on the fixture provider from an earlier run")
        self.assertEqual(switch.finish(), "")
        self.assertEqual(app.sent, ["1password"])

    def test_an_app_without_credentials_in_status_is_left_alone(self):
        app = FakeApp()
        switch = ProviderSwitch("1password", select=app.select, status=lambda: None, pid=lambda: app.pid)
        self.assertEqual(switch.start(), "")
        self.assertEqual(app.sent, [])


if __name__ == "__main__":
    unittest.main()
