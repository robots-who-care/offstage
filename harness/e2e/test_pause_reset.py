"""Checks the e2e runner's pause reset at the start of a run (ofs-ml8.13) against a fake app, without the app: run
`python3 -B -I harness/e2e/test_pause_reset.py`. Starts nothing and sends nothing."""

import argparse
import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import runner  # noqa: E402


class FakeApp:
    """The pause dev hook and status of an app that may be paused and may refuse dev hooks."""

    def __init__(self, paused=False, hooks=True, status=True):
        self.paused = paused
        self.hooks = hooks
        self.answers_status = status
        self.sent = []

    def answer(self, changed=None):
        reply = {"paused": self.paused, "refused_by_tool": {}, "refused_calls": 0, "refused_since_paused": 0}
        if changed is not None:
            reply["changed"] = changed
        return reply

    def dev_pause(self, state):
        self.sent.append(state)
        if not self.hooks:
            return {"error": "dev hooks are disabled in this build"}
        before = self.paused
        self.paused = state == "on" if state in ("on", "off") else self.paused
        return self.answer(changed=before != self.paused if state in ("on", "off") else None)

    def status_report(self, windows=False):
        if not self.answers_status:
            return None
        return {"app": {"pause": self.answer()}}


class PauseResetTests(unittest.TestCase):
    def test_a_paused_dev_app_is_resumed_and_the_answer_kept(self):
        app = FakeApp(paused=True)
        answer, problem = runner.reset_pause(app)
        self.assertEqual(problem, "")
        self.assertEqual(app.sent, ["off"])
        self.assertFalse(app.paused)
        self.assertEqual(answer["changed"], True)

    def test_an_app_that_is_not_paused_is_left_as_it_is(self):
        app = FakeApp()
        answer, problem = runner.reset_pause(app)
        self.assertEqual((problem, answer["changed"], answer["paused"]), ("", False, False))

    def test_a_build_without_dev_hooks_runs_unless_it_is_paused(self):
        answer, problem = runner.reset_pause(FakeApp(hooks=False))
        self.assertEqual(problem, "")
        self.assertIn("dev hooks are disabled", answer["error"])
        self.assertEqual(runner.reset_pause(FakeApp(hooks=False, status=False))[1], "")
        _, problem = runner.reset_pause(FakeApp(paused=True, hooks=False))
        self.assertIn("choose Resume All Sessions", problem)

    def test_the_report_carries_the_reset(self):
        arguments = argparse.Namespace(route=None, provider="fixture", suite="act")
        report = runner.summarize([], "act", arguments, pause_reset={"paused": False, "changed": True})
        self.assertEqual(report["pause_reset"], {"paused": False, "changed": True})
        self.assertIsNone(runner.summarize([], "act", arguments)["pause_reset"])


if __name__ == "__main__":
    unittest.main()
