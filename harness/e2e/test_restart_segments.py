"""Checks the e2e runner's restart-aware counters (ofs-5mq.15) on synthetic readings, without the app: run
`python3 -B -I harness/e2e/test_restart_segments.py`. Starts nothing."""

import sys
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import invariants  # noqa: E402
from invariants import CounterSegments, Reading  # noqa: E402

CLEAN = [{"frontmost": {"pid": 100, "bundle": "com.googlecode.iterm2"}, "windows": []}]


def reading(**counts):
    return Reading(counters={**{key: 0 for key in invariants.COUNTER_KEYS}, **counts})


def names(findings, status):
    return sorted(f.name for f in findings if f.status == status)


def judged(segments):
    delta, problem = segments.result()
    return invariants.evaluate_delta(delta, problem, CLEAN, own_pids=frozenset(segments.pids))


class SegmentArithmetic(unittest.TestCase):
    def test_no_quit_is_the_plain_difference_and_matches_evaluate(self):
        before, after = reading(activations=2, frontmost_changes=1), reading(activations=2, frontmost_changes=4)
        segments = CounterSegments(before, 10)
        segments.finish(after, 10)
        delta, problem = segments.result()
        self.assertEqual(problem, "")
        self.assertEqual(delta["frontmost_changes"], 3)
        self.assertEqual(delta["activations"], 0)
        expected = [f.as_dict() for f in invariants.evaluate(before, after, CLEAN, own_pids=frozenset({10}))]
        self.assertEqual([f.as_dict() for f in judged(segments)], expected)

    def test_one_quit_sums_the_processes_with_the_new_one_starting_at_zero(self):
        segments = CounterSegments(reading(activations=5), 10)
        segments.announce_quit(reading(activations=5, frontmost_changes=1), 10)
        segments.finish(reading(own_windows_on_display=2), 11)
        delta, problem = segments.result()
        self.assertEqual(problem, "")
        # (5,1) - (5,0) in the first process, then 2 windows from zero in the second.
        self.assertEqual((delta["activations"], delta["frontmost_changes"], delta["own_windows_on_display"]), (0, 1, 2))
        self.assertEqual(segments.pids, {10, 11})

    def test_two_quits_and_a_restart_between_them(self):
        segments = CounterSegments(reading(), 10)
        segments.announce_quit(reading(activations=1), 10)
        segments.announce_quit(reading(activations=2), 11)
        segments.finish(reading(activations=4), 12)
        self.assertEqual(segments.result()[0]["activations"], 1 + 2 + 4)
        self.assertEqual(segments.pids, {10, 11, 12})

    def test_an_activation_in_a_later_process_is_not_hidden_by_the_before_reading(self):
        # A plain after - before would be 1 - 7 = -6 and pass; the segments see the 1.
        segments = CounterSegments(reading(activations=7), 10)
        segments.announce_quit(reading(activations=7), 10)
        segments.finish(reading(activations=1), 11)
        self.assertEqual(names(judged(segments), "violated"), ["never-active"])

    def test_a_quit_that_leaves_the_app_stopped_has_an_empty_last_segment(self):
        segments = CounterSegments(reading(), 10)
        segments.announce_quit(reading(frontmost_changes=2), 10)
        segments.finish(None, None)
        delta, problem = segments.result()
        self.assertEqual((problem, delta["frontmost_changes"]), ("", 2))
        self.assertEqual(names(judged(segments), "violated"), ["frontmost-unchanged"])

    def test_a_clean_case_that_quit_and_left_the_app_stopped_passes(self):
        segments = CounterSegments(reading(activations=3), 10)
        segments.announce_quit(reading(activations=3), 10)
        segments.finish(None, None)
        self.assertEqual(names(judged(segments), "violated"), [])

    def test_a_quit_that_did_not_happen_continues_the_process_instead_of_adding_it_twice(self):
        segments = CounterSegments(reading(frontmost_changes=1), 10)
        segments.announce_quit(reading(frontmost_changes=3), 10)
        segments.finish(reading(frontmost_changes=4), 10)  # same pid: still the first process
        self.assertEqual(segments.result(), (segments.result()[0], ""))
        self.assertEqual(segments.result()[0]["frontmost_changes"], 3)  # 4 - 1, not 2 + 4

    def test_a_second_announcement_of_the_same_process_continues_it_too(self):
        segments = CounterSegments(reading(), 10)
        segments.announce_quit(reading(activations=1), 10)
        segments.announce_quit(reading(activations=3), 10)  # the first quit did not happen
        segments.finish(None, None)
        self.assertEqual(segments.result()[0]["activations"], 3)


class RestartEdgeCases(unittest.TestCase):
    def test_a_restart_the_case_did_not_announce_is_violated_and_says_so(self):
        segments = CounterSegments(reading(), 10)
        segments.finish(reading(), 11)
        delta, problem = segments.result()
        self.assertIsNone(delta)
        self.assertIn("restarted without the case announcing a quit (pid 10 -> 11)", problem)
        findings = judged(segments)
        self.assertEqual(names(findings, "violated"), ["frontmost-unchanged", "never-active", "no-window-on-display"])
        self.assertIn("restarted without", findings[0].detail)

    def test_an_unannounced_restart_after_an_announced_quit_is_violated(self):
        segments = CounterSegments(reading(), 10)
        segments.announce_quit(reading(), 11)  # the app was no longer pid 10 at the announcement
        segments.finish(reading(), 12)
        self.assertIn("restarted without", segments.result()[1])

    def test_an_app_that_stopped_without_an_announcement_cannot_be_read(self):
        segments = CounterSegments(reading(), 10)
        segments.finish(None, None)
        self.assertIn("not running at the end", segments.result()[1])
        self.assertEqual(len(names(judged(segments), "violated")), 3)

    def test_a_reading_error_anywhere_is_counters_unavailable(self):
        for build in (
            lambda: (CounterSegments(Reading(error="no answer"), 10), "finish"),
            lambda: (CounterSegments(reading(), 10), "announce"),
            lambda: (CounterSegments(reading(), 10), "last"),
        ):
            segments, where = build()
            if where == "finish":
                segments.finish(reading(), 10)
            elif where == "announce":
                segments.announce_quit(Reading(error="no answer"), 10)
                segments.finish(None, None)
            else:
                segments.announce_quit(reading(), 10)
                segments.finish(Reading(error="no answer"), 11)
            self.assertIn("counters unavailable: no answer", segments.result()[1], where)

    def test_the_text_for_an_unreadable_before_matches_evaluate(self):
        before, after = Reading(error="down"), reading()
        segments = CounterSegments(before, 10)
        segments.finish(after, 10)
        self.assertEqual([f.as_dict() for f in judged(segments)],
                         [f.as_dict() for f in invariants.evaluate(before, after, CLEAN)])

    def test_unknown_pids_are_not_compared(self):
        segments = CounterSegments(reading(), None)
        segments.finish(reading(activations=1), None)
        self.assertEqual(names(judged(segments), "violated"), ["never-active"])
        self.assertEqual(segments.result()[1], "")


if __name__ == "__main__":
    unittest.main()
