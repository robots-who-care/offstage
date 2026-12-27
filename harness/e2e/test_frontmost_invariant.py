"""Checks the e2e runner's frontmost invariant (ofs-jx1) on synthetic samples, without the app: run
`python3 -B -I harness/e2e/test_frontmost_invariant.py`. Starts nothing."""

import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import invariants  # noqa: E402

APP = 4242
ZERO = {key: 0 for key in invariants.COUNTER_KEYS}


def sample(pid, bundle):
    return {"frontmost": {"pid": pid, "bundle": bundle}, "windows": []}


def finding(samples, counted=0, own=frozenset({APP})):
    before = invariants.Reading(counters=dict(ZERO))
    after = invariants.Reading(counters={**ZERO, "frontmost_changes": counted})
    found = {f.name: f for f in invariants.evaluate(before, after, samples, own_pids=own)}
    return found["frontmost-unchanged"]


class FrontmostTests(unittest.TestCase):
    def test_unchanged_is_ok(self):
        self.assertEqual(finding([sample(100, "com.googlecode.iterm2")] * 3).status, "ok")

    def test_the_user_switching_apps_is_logged_not_violated(self):
        result = finding([sample(100, "com.googlecode.iterm2"), sample(200, "com.apple.Safari"),
                          sample(300, "com.apple.mail")])
        self.assertEqual(result.status, "logged", result.detail)
        self.assertIn("another app", result.detail)

    def test_offstage_taking_the_front_is_violated(self):
        result = finding([sample(100, "com.googlecode.iterm2"), sample(APP, "io.github.robots-who-care.Offstage")])
        self.assertEqual(result.status, "violated", result.detail)
        self.assertIn("Offstage took the front", result.detail)

    def test_offstage_after_another_app_is_still_violated(self):
        result = finding([sample(100, "com.googlecode.iterm2"), sample(200, "com.apple.Safari"), sample(APP, None)])
        self.assertEqual(result.status, "violated", result.detail)

    def test_a_change_the_app_counted_is_violated_even_unseen(self):
        # The app counts only a change to itself (or a process it is responsible for), which can be shorter than 50 ms.
        result = finding([sample(100, "com.googlecode.iterm2")], counted=1)
        self.assertEqual(result.status, "violated", result.detail)
        self.assertIn("counted a change to Offstage", result.detail)

    def test_a_user_switch_with_a_count_is_violated(self):
        result = finding([sample(100, "com.googlecode.iterm2"), sample(200, "com.apple.Safari")], counted=1)
        self.assertEqual(result.status, "violated", result.detail)

    def test_a_password_or_permission_prompt_is_attributed(self):
        result = finding([sample(100, "com.googlecode.iterm2"), sample(500, "com.1password.1password"),
                          sample(100, "com.googlecode.iterm2")])
        self.assertEqual(result.status, "attributed", result.detail)

    def test_a_prompt_and_another_app_is_logged(self):
        result = finding([sample(100, "com.googlecode.iterm2"), sample(600, "com.apple.SecurityAgent"),
                          sample(200, "com.apple.Safari")])
        self.assertEqual(result.status, "logged", result.detail)

    def test_without_known_app_pids_another_app_is_logged(self):
        # A run that never saw the app's pid judges by the counter alone.
        result = finding([sample(100, "com.googlecode.iterm2"), sample(200, "com.apple.Safari")], own=frozenset())
        self.assertEqual(result.status, "logged", result.detail)


if __name__ == "__main__":
    unittest.main(verbosity=1)
