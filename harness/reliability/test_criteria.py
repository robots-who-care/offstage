import copy
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import criteria  # noqa: E402

OK_INVARIANTS = [{"name": n, "status": "ok", "detail": ""} for n in criteria.INVARIANTS]


def good_helper(after=2.5, reconnect="relay"):
    helper = {"session": "s", "reconnect": reconnect, "answered_after_s": after, "retryable_errors": 3, "timed_out": False,
              "reply_is_error": False, "restoration": "empty", "usable_after": True}
    if reconnect == "mcp":
        helper.update(handshake_ok=True, handshake_answered_after_s=after - 0.1)
    return helper


def good_sigkill():
    return {"app_killed": True, "pid_before": 100, "pid_after": 200, "sessions_before": 3, "web_content_before": [11, 12, 13],
            "web_content_alive": [], "helpers": [good_helper(reconnect="mcp"), good_helper(3.1), good_helper(4.0)],
            "relaunch_notifications_problem": "", "login": {"persistent_cookie_kept": True},
            "invariants": copy.deepcopy(OK_INVARIANTS)}


def good_contention():
    return {"solo_ms": [20.0] * 50, "loaded_ms": [30.0] * 49 + [35.0], "b_calls_made": 50, "b_unanswered": 0, "a_calls": 9,
            "a_unanswered": 0, "invariants": copy.deepcopy(OK_INVARIANTS)}


def failed(checks):
    return [item["name"] for item in checks if not item["pass"]]


class SigkillTests(unittest.TestCase):
    def test_a_good_run_passes(self):
        checks = criteria.judge_sigkill(good_sigkill())
        self.assertTrue(criteria.case_passed(checks), failed(checks))

    def test_a_web_content_process_left_fails(self):
        facts = good_sigkill()
        facts["web_content_alive"] = [12]
        self.assertIn("0 Offstage WebContent processes 5 s after the kill", failed(criteria.judge_sigkill(facts)))

    def test_no_web_content_before_the_kill_fails_the_check_of_nothing(self):
        facts = good_sigkill()
        facts["web_content_before"] = []
        self.assertEqual(len(failed(criteria.judge_sigkill(facts))), 1)

    def test_a_slow_or_missing_reconnect_fails(self):
        facts = good_sigkill()
        facts["helpers"][1]["answered_after_s"] = 25.0
        facts["helpers"][2].update(answered_after_s=None, timed_out=True)
        names = failed(criteria.judge_sigkill(facts))
        self.assertEqual(sum("its next call succeeded" in name for name in names), 2)

    def test_the_bound_is_a_parameter(self):
        facts = good_sigkill()
        self.assertFalse(criteria.case_passed(criteria.judge_sigkill(facts, reconnect_bound_s=3.0)))

    def test_a_session_on_another_page_or_in_error_fails(self):
        for restoration in ("other", "error"):
            facts = good_sigkill()
            facts["helpers"][0]["restoration"] = restoration
            self.assertEqual(failed(criteria.judge_sigkill(facts)),
                             ["helper 1: the session came back on its own page or empty, never on another page"])

    def test_a_restored_session_passes(self):
        facts = good_sigkill()
        facts["helpers"][1]["restoration"] = "restored"
        self.assertTrue(criteria.case_passed(criteria.judge_sigkill(facts)))

    def test_a_tool_error_as_the_next_answer_is_not_success(self):
        facts = good_sigkill()
        facts["helpers"][2]["reply_is_error"] = True
        names = failed(criteria.judge_sigkill(facts))
        self.assertEqual(len(names), 1)
        self.assertIn("helper 3: its next call succeeded", names[0])

    def test_without_the_mcp_reconnect_the_case_fails(self):
        facts = good_sigkill()
        facts["helpers"][0] = good_helper()
        self.assertEqual(failed(criteria.judge_sigkill(facts)), ["the /mcp reconnect was played: a new offstage-mcp on a session of the run"])

    def test_an_unanswered_initialize_of_the_new_helper_fails(self):
        facts = good_sigkill()
        facts["helpers"][0]["handshake_ok"] = False
        self.assertEqual(failed(criteria.judge_sigkill(facts)), ["helper 1: the new offstage-mcp's initialize was answered"])

    def test_a_problem_comes_first_as_a_failed_check(self):
        facts = good_sigkill()
        facts["problem"] = "the launchd job's pid 5 is not the app's own pid 6; nothing was killed"
        checks = criteria.judge_sigkill(facts)
        self.assertEqual((checks[0]["name"], checks[0]["pass"]), ("the case ran its steps", False))
        self.assertIn("nothing was killed", checks[0]["detail"])

    def test_a_relaunched_app_without_the_notification_opt_out_fails(self):
        facts = good_sigkill()
        facts["relaunch_notifications_problem"] = "the app did not confirm"
        self.assertEqual(failed(criteria.judge_sigkill(facts)), ["the relaunched app turned its notifications off for the run"])

    def test_two_sessions_is_not_three(self):
        facts = good_sigkill()
        facts["helpers"] = facts["helpers"][:2]
        self.assertTrue(failed(criteria.judge_sigkill(facts)))

    def test_same_pid_after_means_no_relaunch(self):
        facts = good_sigkill()
        facts["pid_after"] = 100
        self.assertTrue(failed(criteria.judge_sigkill(facts)))

    def test_lost_login_fails_and_untested_login_fails(self):
        for login in ({"persistent_cookie_kept": False}, {}):
            facts = good_sigkill()
            facts["login"] = login
            self.assertEqual(len(failed(criteria.judge_sigkill(facts))), 1)

    def test_a_violated_invariant_fails(self):
        facts = good_sigkill()
        facts["invariants"][1] = {"name": "no-window-on-display", "status": "violated", "detail": "a window"}
        self.assertEqual(failed(criteria.judge_sigkill(facts)), ["invariant no-window-on-display"])

    def test_a_logged_frontmost_change_does_not_fail(self):
        facts = good_sigkill()
        facts["invariants"][2] = {"name": "frontmost-unchanged", "status": "logged", "detail": "the person switching apps"}
        self.assertTrue(criteria.case_passed(criteria.judge_sigkill(facts)))


class ClassifyTests(unittest.TestCase):
    def test_restored_empty_error_other(self):
        url = "http://127.0.0.1:1/p?client=0"
        self.assertEqual(criteria.classify_restoration(url, f"Read the page\nurl: {url}", url, False), "restored")
        self.assertEqual(criteria.classify_restoration(None, f"Read the page\nurl: {url}", url, False), "restored")
        self.assertEqual(criteria.classify_restoration("about:blank", "Read the page", url, False), "empty")
        self.assertEqual(criteria.classify_restoration(None, "Read the page", url, False), "empty")
        self.assertEqual(criteria.classify_restoration(url, "Nothing was read", url, True), "error")
        self.assertEqual(criteria.classify_restoration(None, None, url, False), "error")
        self.assertEqual(criteria.classify_restoration("http://127.0.0.1:1/p?client=1", "Read", url, False), "other")


class ContentionTests(unittest.TestCase):
    def test_a_good_run_passes(self):
        checks = criteria.judge_contention(good_contention())
        self.assertTrue(criteria.case_passed(checks), failed(checks))

    def test_over_250_ms_fails_the_ceiling_only_when_the_ratio_holds(self):
        facts = good_contention()
        facts["solo_ms"] = [200.0] * 50
        facts["loaded_ms"] = [300.0] * 50
        self.assertEqual(failed(criteria.judge_contention(facts)), ["B's p95 under load is at most 250 ms"])

    def test_over_twice_solo_fails_the_ratio_only_when_under_the_ceiling(self):
        facts = good_contention()
        facts["loaded_ms"] = [50.0] * 50
        self.assertEqual(failed(criteria.judge_contention(facts)), ["B's p95 under load is at most 2x its solo p95"])

    def test_exactly_at_both_bounds_passes(self):
        facts = good_contention()
        facts["solo_ms"] = [125.0] * 50
        facts["loaded_ms"] = [250.0] * 50
        self.assertTrue(criteria.case_passed(criteria.judge_contention(facts)))

    def test_one_slow_call_in_fifty_is_inside_p95(self):
        facts = good_contention()
        facts["loaded_ms"] = [30.0] * 49 + [900.0]
        self.assertTrue(criteria.case_passed(criteria.judge_contention(facts)))

    def test_three_slow_calls_are_not(self):
        facts = good_contention()
        facts["loaded_ms"] = [30.0] * 47 + [900.0] * 3
        self.assertFalse(criteria.case_passed(criteria.judge_contention(facts)))

    def test_an_unanswered_call_fails(self):
        facts = good_contention()
        facts["loaded_ms"] = facts["loaded_ms"][:49]
        facts["b_unanswered"] = 1
        self.assertEqual(failed(criteria.judge_contention(facts)), ["every call answered, none timed out, none an error"])

    def test_a_problem_is_a_failed_check(self):
        facts = good_contention()
        facts["problem"] = "the corpus has no wikipedia page, so session A has nothing to read"
        self.assertEqual(failed(criteria.judge_contention(facts))[0], "the case ran its steps")

    def test_a_never_reading_A_fails(self):
        facts = good_contention()
        facts["a_calls"] = 0
        self.assertIn("session A was reading snapshots the whole time (at least one answered call)",
                      failed(criteria.judge_contention(facts)))

    def test_bound_is_the_tighter_of_the_two(self):
        self.assertEqual(criteria.p95_bound_ms(200.0), 250)
        self.assertEqual(criteria.p95_bound_ms(50.0), 100.0)
        self.assertEqual(criteria.p95_bound_ms(None), 250)


class AttendedTests(unittest.TestCase):
    def lock_facts(self):
        return {"person_confirmed": True, "duration_s": 312, "sessions_after_ok": True, "notifyutil": 0, "calls_during": 40,
                "answers_during": 40, "page_created_while_locked": True, "page_while_locked": {"created": True},
                "invariants": copy.deepcopy(OK_INVARIANTS)}

    def test_lock_passes(self):
        self.assertTrue(criteria.case_passed(criteria.judge_attended("lock", self.lock_facts())))

    def test_a_short_lock_fails(self):
        facts = self.lock_facts()
        facts["duration_s"] = 120
        self.assertEqual(len(failed(criteria.judge_attended("lock", facts))), 1)

    def test_notifyutil_1_or_unread_fails(self):
        for reading in (1, None):
            facts = self.lock_facts()
            facts["notifyutil"] = reading
            self.assertEqual(len(failed(criteria.judge_attended("lock", facts))), 1)

    def test_an_unanswered_read_while_locked_fails(self):
        facts = self.lock_facts()
        facts["answers_during"] = 39
        self.assertEqual(len(failed(criteria.judge_attended("lock", facts))), 1)

    def test_no_page_made_while_locked_fails(self):
        facts = self.lock_facts()
        facts["page_created_while_locked"] = False
        self.assertEqual(failed(criteria.judge_attended("lock", facts)),
                         ["a new session loaded a page while the screen was locked (the precondition of WebKit bug 44801)"])

    def test_the_person_must_confirm(self):
        facts = self.lock_facts()
        facts["person_confirmed"] = False
        self.assertFalse(criteria.case_passed(criteria.judge_attended("lock", facts)))

    def test_sleep_needs_no_reads_while_asleep_and_20_s(self):
        facts = {"person_confirmed": True, "duration_s": 25, "sessions_after_ok": True, "notifyutil": 0,
                 "invariants": copy.deepcopy(OK_INVARIANTS)}
        self.assertTrue(criteria.case_passed(criteria.judge_attended("sleep", facts)))
        facts["duration_s"] = 5
        self.assertFalse(criteria.case_passed(criteria.judge_attended("sleep", facts)))


class ReportTests(unittest.TestCase):
    def test_the_run_passes_only_when_every_case_does(self):
        good = {"name": "a", "seconds": 1, "facts": {}, "checks": [criteria.check("x", True)]}
        bad = {"name": "b", "seconds": 1, "facts": {}, "checks": [criteria.check("y", False, "why")]}
        self.assertTrue(criteria.build_report([good], "t0", "t1")["pass"])
        report = criteria.build_report([good, bad], "t0", "t1", {"stamp": "s"})
        self.assertFalse(report["pass"])
        self.assertEqual([case["pass"] for case in report["cases"]], [True, False])
        self.assertEqual(report["stamp"], "s")

    def test_no_cases_is_not_a_pass(self):
        self.assertFalse(criteria.build_report([], "t0", "t1")["pass"])
        self.assertFalse(criteria.case_passed([]))

    def test_a_missing_invariant_is_a_failed_check(self):
        self.assertEqual(len(failed(criteria.judge_invariants([]))), 3)


if __name__ == "__main__":
    unittest.main()
