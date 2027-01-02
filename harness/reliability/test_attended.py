import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import attended  # noqa: E402
import criteria  # noqa: E402


class ParseTests(unittest.TestCase):
    def test_parse_notifyutil(self):
        self.assertEqual(attended.parse_notifyutil("com.apple.sessionagent.shieldWindowIsShowing 0\n"), 0)
        self.assertEqual(attended.parse_notifyutil("com.apple.sessionagent.shieldWindowIsShowing 1"), 1)
        self.assertIsNone(attended.parse_notifyutil(""))
        self.assertIsNone(attended.parse_notifyutil("no such key"))
        self.assertIsNone(attended.parse_notifyutil(None))

    def test_read_shield_runs_notifyutil_read_only(self):
        seen = []

        class Result:
            returncode, stdout = 0, f"{attended.SHIELD_KEY} 0\n"

        def runner(command, **_):
            seen.append(command)
            return Result()

        self.assertEqual(attended.read_shield(runner), 0)
        self.assertEqual(seen, [["/usr/bin/notifyutil", "-g", attended.SHIELD_KEY]])

    def test_read_shield_failure_is_none(self):
        def runner(command, **_):
            raise OSError("no notifyutil")

        self.assertIsNone(attended.read_shield(runner))

    def test_slept_seconds(self):
        self.assertEqual(attended.slept_seconds(1000.0, 1300.0, 50.0, 60.0), 290.0)
        self.assertEqual(attended.slept_seconds(1000.0, 1001.0, 50.0, 51.0), 0.0)
        self.assertEqual(attended.slept_seconds(1000.0, 1000.0, 50.0, 55.0), 0.0)


class FakeWorld:
    """Stand-ins for the terminal, the clocks, the shield key and the app: one tick of the clock per sleep. The person locks
    `lock_after` seconds after the first Enter, unlocks `locked_for` seconds later and presses Enter `enter_after` seconds
    after that. The key reads 1 while locked and `shield` otherwise (1 after the unlock is WebKit bug 44801)."""

    def __init__(self, answers, locked_for=300, reads_fail=False, shield=0, sleeping=0, lock_after=20, enter_after=10,
                 page_created=True):
        self.answers, self.locked_for, self.reads_fail, self.shield_value, self.sleeping = list(answers), locked_for, reads_fail, shield, sleeping
        self.lock_after, self.enter_after, self.page_created = lock_after, enter_after, page_created
        self.now, self.uptime_now, self.said, self.asked, self.reads = 1000.0, 50.0, [], [], []
        self.pages = []
        self.started = None

    def deps(self):
        return attended.Deps(sessions=["a", "b"], read=self.read, invariants=lambda: [
            {"name": n, "status": "ok", "detail": ""} for n in criteria.INVARIANTS], ask=self.ask, line_ready=self.line_ready,
            say=self.said.append, sleep=self.sleep, wall=lambda: self.now, uptime=lambda: self.uptime_now, shield=self.shield,
            create_page=self.create_page)

    def locked(self):
        if self.started is None or self.sleeping:  # the sleep flow has no lock
            return False
        return self.started + self.lock_after <= self.now < self.started + self.lock_after + self.locked_for

    def shield(self):
        return 1 if self.locked() else self.shield_value

    def read(self, session):
        self.reads.append((self.now, self.locked()))
        return not self.reads_fail

    def create_page(self):
        self.pages.append((self.now, self.locked()))
        return {"created": self.page_created, "url": "http://127.0.0.1:1/nav-target.html?while-locked=1"}

    def ask(self, prompt):
        self.asked.append(prompt)
        if prompt == "" and self.sleeping:  # the wake Enter of the sleep flow
            self.now += self.sleeping
        if self.started is None:
            self.started = self.now
        return self.answers.pop(0) if self.answers else None

    def line_ready(self):
        return self.now >= self.started + self.lock_after + self.locked_for + self.enter_after

    def sleep(self, seconds):
        self.now += seconds
        self.uptime_now += seconds


class LockTests(unittest.TestCase):
    def test_a_five_minute_lock_is_read_every_poll_and_passes(self):
        world = FakeWorld(["", "", "y"], locked_for=310)
        facts = attended.run_lock(world.deps(), poll_seconds=15)
        self.assertEqual(facts["notifyutil"], 0)
        self.assertEqual(facts["duration_s"], 309)  # the first locked reading to the last, one second apart
        self.assertEqual(facts["between_enters_s"], 340)
        self.assertEqual(facts["calls_during"], facts["answers_during"])
        self.assertEqual(facts["calls_during"], 2 * 20)  # polls at 30, 45, ..., 315 s of the 20-330 s lock
        self.assertEqual(facts["calls_total"], 2 * 23)  # and at 0, 15 and 330 s, outside it
        self.assertTrue(facts["page_created_while_locked"])
        self.assertTrue(facts["person_confirmed"])
        self.assertTrue(criteria.case_passed(criteria.judge_attended("lock", facts)))

    def test_only_reads_made_while_locked_count(self):
        world = FakeWorld(["", "", "y"], locked_for=310, lock_after=100, enter_after=100)
        facts = attended.run_lock(world.deps(), poll_seconds=15)
        during = [at for at, locked in world.reads if locked]
        self.assertEqual(facts["calls_during"], len(during))
        self.assertLess(facts["calls_during"], facts["calls_total"])
        self.assertEqual(facts["duration_s"], 309)

    def test_a_page_is_made_once_at_the_first_locked_reading(self):
        world = FakeWorld(["", "", "y"], locked_for=310)
        attended.run_lock(world.deps(), poll_seconds=15)
        self.assertEqual(world.pages, [(world.started + 20, True)])

    def test_no_locked_reading_is_no_lock_and_no_page(self):
        world = FakeWorld(["", "", "y"], locked_for=0)
        facts = attended.run_lock(world.deps(), poll_seconds=15)
        self.assertEqual((facts["duration_s"], facts["calls_during"], facts["page_created_while_locked"]), (0, 0, False))
        self.assertEqual(world.pages, [])
        self.assertFalse(criteria.case_passed(criteria.judge_attended("lock", facts)))

    def test_a_page_that_failed_to_load_fails_the_lock(self):
        world = FakeWorld(["", "", "y"], locked_for=310, page_created=False)
        facts = attended.run_lock(world.deps(), poll_seconds=15)
        self.assertFalse(facts["page_created_while_locked"])
        self.assertFalse(criteria.case_passed(criteria.judge_attended("lock", facts)))

    def test_unanswered_reads_fail_the_lock(self):
        world = FakeWorld(["", "", "y"], locked_for=310, reads_fail=True)
        facts = attended.run_lock(world.deps(), poll_seconds=15)
        self.assertFalse(facts["sessions_after_ok"])
        self.assertFalse(criteria.case_passed(criteria.judge_attended("lock", facts)))

    def test_shield_left_at_1_fails(self):
        world = FakeWorld(["", "", "y"], locked_for=310, shield=1)
        self.assertFalse(criteria.case_passed(criteria.judge_attended("lock", attended.run_lock(world.deps(), poll_seconds=15))))

    def test_the_person_saying_no_fails(self):
        world = FakeWorld(["", "", "n"], locked_for=310)
        self.assertFalse(attended.run_lock(world.deps(), poll_seconds=15)["person_confirmed"])

    def test_no_input_is_an_error_not_a_pass(self):
        world = FakeWorld([])
        self.assertEqual(attended.run_lock(world.deps()), {"error": "no input"})

    def test_it_only_prints_steps_and_never_acts_on_the_mac(self):
        world = FakeWorld(["", "", "y"], locked_for=310)
        attended.run_lock(world.deps(), poll_seconds=15)
        self.assertIn("Control-Command-Q", world.said[0])


class SleepTests(unittest.TestCase):
    def test_a_sleep_seen_by_the_clocks_passes(self):
        world = FakeWorld(["", "", "y"], sleeping=90)
        facts = attended.run_sleep(world.deps())
        self.assertEqual(facts["duration_s"], 90)
        self.assertTrue(facts["slept_seen"])
        self.assertTrue(criteria.case_passed(criteria.judge_attended("sleep", facts)))

    def test_yes_without_a_sleep_in_the_clocks_is_not_confirmed(self):
        world = FakeWorld(["", "", "y"], sleeping=0)
        facts = attended.run_sleep(world.deps())
        self.assertFalse(facts["person_confirmed"])
        self.assertFalse(criteria.case_passed(criteria.judge_attended("sleep", facts)))


class NoteTests(unittest.TestCase):
    def test_note_names_the_reading_and_the_failures(self):
        facts = {"duration_s": 310, "notifyutil": 1, "sessions_after_ok": True, "calls_during": 4, "answers_during": 4,
                 "page_created_while_locked": True, "person_confirmed": True, "invariants": []}
        checks = criteria.judge_attended("lock", facts)
        note = attended.note_for("lock", facts, checks)
        self.assertIn("reads 1", note)
        self.assertIn("page made while locked: True", note)
        self.assertIn("failed:", note)


if __name__ == "__main__":
    unittest.main()
