"""Checks the e2e runner's parallel groups, per-case timing and several suites in one run (ofs-2vk) with a stand-in app
(its counters and window samples) and stand-in cases, without the app: run `python3 -B -I harness/e2e/test_parallel.py`.
Starts no helper and sends nothing; the cases run on threads, as they do in a run."""

import argparse
import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import types
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import invariants  # noqa: E402
import runner  # noqa: E402
from context import CaseFailure  # noqa: E402

CLEAN = {"frontmost": {"pid": 100, "bundle": "com.googlecode.iterm2"}, "windows": []}
SHOWN = {"frontmost": {"pid": 100, "bundle": "com.googlecode.iterm2"}, "windows": [{"id": 7, "bounds": [0, 0, 10, 10]}]}
ALERT = {"time": "2026-12-31 10:00:00.000000-0800", "action_id": 4096, "pid": 4242, "name": "Offstage"}


class StandInApp:
    """The app's counters and the window server's samples as the runner reads them; the stand-in cases change them. It
    also knows how many cases run at the moment, so a case can act differently when it has company."""

    def __init__(self):
        self.lock = threading.Lock()
        self.counters = {key: 0 for key in invariants.COUNTER_KEYS}
        self.samples = [dict(CLEAN)]
        self.pid = 4242
        self.running = 0
        self.most_at_once = 0
        self.log = []  # (case id, "start" or "end", time)

    def show_window(self):
        """A window on a display for a moment: one sample with it, then a clean one (the probe samples every 50 ms)."""
        with self.lock:
            self.samples += [dict(SHOWN), dict(CLEAN)]

    def activate(self):
        with self.lock:
            self.counters["activations"] += 1

    @contextlib.contextmanager
    def case(self, case_id):
        with self.lock:
            self.running += 1
            self.most_at_once = max(self.most_at_once, self.running)
            self.log.append((case_id, "start", time.monotonic()))
        try:
            yield
        finally:
            with self.lock:
                self.running -= 1
                self.log.append((case_id, "end", time.monotonic()))

    def company(self):
        with self.lock:
            return self.running - 1


class StandInSampler:
    def __init__(self, app):
        self.app = app

    def wait_for_first_sample(self, timeout=5):
        return True

    def mark(self):
        with self.app.lock:
            return len(self.app.samples)

    def since(self, mark):
        with self.app.lock:
            return list(self.app.samples[max(mark - 1, 0):])

    def stop(self):
        pass


class StandInSession(runner.Session):
    """A runner session whose app is a StandInApp: no helper binary, no window probe, no settle."""

    def __init__(self, app, parallel=3, plays_silent_sound=False):
        self.app = app
        self.scenarios = types.SimpleNamespace()
        self.arguments = argparse.Namespace(route=None, provider="fixture", parallel=parallel)
        self.recorder = None
        self.helper_binary = Path("/nonexistent/offstage-mcp")
        self.activates_for_test = False
        self.plays_silent_sound = plays_silent_sound
        self.sampler = StandInSampler(app)
        self.agent_label = "stand-in"
        self.app_pids = set()
        self.provider = types.SimpleNamespace(before_case=lambda: "")
        self.notifications = types.SimpleNamespace(before_case=lambda: "")
        self.setup_groups(parallel)
        self.setup_sessions()

    def read_counters(self):
        with self.app.lock:
            return invariants.Reading(counters=dict(self.app.counters))

    def current_app_pid(self):
        return self.app.pid

    def settle(self):
        pass


def case(app, case_id, action=None, seconds=0.05, barrier=None):
    """A stand-in case: the first time it runs it waits at `barrier` (so a group's cases provably run at once; a run again
    alone does not wait), then runs `action(app)` and takes `seconds`."""
    runs = []

    def run(ctx):
        with app.case(case_id):
            if barrier is not None and not runs:
                barrier.wait(timeout=5)
            runs.append(time.monotonic())
            if action is not None:
                action(app)
            time.sleep(seconds)
    run.__name__ = case_id.replace("-", "_")
    return run


def findings_named(result, name, status="violated"):
    return [f for f in result["invariants"] if f["name"] == name and f["status"] == status]


def summary(results, session, parallel=3):
    for result in results:
        result.setdefault("required", True)
    arguments = argparse.Namespace(route=None, provider="fixture", suite="demo", parallel=parallel)
    return runner.summarize(results, "demo", arguments, groups=session.groups, suite_seconds={"demo": 1.0}, run_seconds=1.0)


class Groups(unittest.TestCase):
    def setUp(self):
        self.app = StandInApp()
        self.session = StandInSession(self.app)

    def test_session_local_cases_run_at_once_inside_one_window(self):
        barrier = threading.Barrier(3)
        members = [(name, case(self.app, name, barrier=barrier)) for name in ("a", "b", "c")]
        results = self.session.run_group("demo", members)
        self.assertEqual([r["status"] for r in results], ["pass"] * 3, [r["detail"] for r in results])
        self.assertEqual(self.app.most_at_once, 3)
        group = self.session.groups[0]
        self.assertEqual((group["id"], group["cases"], group["rerun"]), (1, ["a", "b", "c"], None))
        for result in results:
            self.assertEqual(result["group"], 1)
            self.assertNotIn("parallel_attempt", result)
            self.assertTrue(all(f["group"] == 1 and f["status"] == "ok" for f in result["invariants"]))
            # Each case keeps its own seconds and window, inside the group's.
            self.assertGreaterEqual(result["seconds"], 0.05)
            self.assertTrue(group["window"][0] <= result["window"][0] <= result["window"][1] <= group["window"][1])
        report = summary(results, self.session)
        self.assertTrue(report["ok"])
        self.assertEqual(report["invariants"], {"unattributed": 0, "attributed": 0, "logged": 0})

    def test_a_violation_in_the_groups_window_is_named_by_case(self):
        members = [("a", case(self.app, "a")), ("b", case(self.app, "b", StandInApp.show_window)), ("c", case(self.app, "c"))]
        results = self.session.run_group("demo", members)
        self.assertEqual([r["status"] for r in results], ["pass", "fail", "pass"])
        self.assertTrue(self.session.groups[0]["rerun"].startswith("invariants: no-window-on-display"))
        # Every case ran again alone; the group's run, which every case failed, is kept.
        for result in results:
            self.assertEqual(result["parallel_attempt"]["status"], "fail")
            self.assertEqual(result["group"], 1)
        own = findings_named(results[1], "no-window-on-display")
        self.assertEqual(len(own), 1)
        self.assertNotIn("group", own[0])
        self.assertEqual(findings_named(results[0], "no-window-on-display"), [])
        report = summary(results, self.session)
        self.assertFalse(report["ok"])
        self.assertEqual((report["counts"]["fail"], report["invariants"]["unattributed"]), (1, 1))
        self.assertEqual(report["run_again_alone"], 3)

    def test_an_activation_counted_in_the_group_is_named_by_case(self):
        members = [("a", case(self.app, "a", StandInApp.activate)), ("b", case(self.app, "b"))]
        results = self.session.run_group("demo", members)
        self.assertEqual([r["status"] for r in results], ["fail", "pass"])
        self.assertEqual(len(findings_named(results[0], "never-active")), 1)

    def test_a_violation_no_case_shows_alone_fails_every_case_of_the_group(self):
        # The window appears only while another case runs: no case shows it alone.
        def when_in_company(app):
            if app.company() > 0:
                app.show_window()
        barrier = threading.Barrier(3)
        members = [(name, case(self.app, name, when_in_company, barrier=barrier)) for name in ("a", "b", "c")]
        results = self.session.run_group("demo", members)
        self.assertEqual([r["status"] for r in results], ["fail"] * 3)
        for result in results:
            self.assertTrue(result["detail"].startswith("no-window-on-display was violated while parallel group 1"), result["detail"])
            self.assertEqual(result["parallel_attempt"]["status"], "fail")
            [finding] = findings_named(result, "no-window-on-display")
            self.assertEqual(finding["group"], 1)
            self.assertIn("parallel group 1 (a, b, c)", finding["detail"])
            self.assertIn("no case violated it when each ran alone, so every case of the group fails", finding["detail"])
        report = summary(results, self.session)
        self.assertEqual((report["counts"]["fail"], report["invariants"]["unattributed"]), (3, 1))

    def test_a_case_that_fails_in_the_group_runs_again_alone(self):
        def fails_in_company(ctx):
            with self.app.case("crowded"):
                time.sleep(0.05)
                if self.app.company() > 0:
                    raise CaseFailure("the page was slow with company")

        def always_fails(ctx):
            raise CaseFailure("broken")

        members = [("crowded", fails_in_company), ("steady", case(self.app, "steady", seconds=0.2)), ("broken", always_fails)]
        results = self.session.run_group("demo", members)
        crowded, steady, broken = results
        self.assertEqual((crowded["status"], crowded["parallel_attempt"]["status"]), ("pass", "fail"))
        self.assertEqual(crowded["parallel_attempt"]["detail"], "the page was slow with company")
        self.assertNotIn("parallel_attempt", steady)
        self.assertEqual((broken["status"], broken["detail"], broken["parallel_attempt"]["status"]), ("fail", "broken", "fail"))
        self.assertEqual(self.session.groups[0]["rerun_cases"], ["crowded", "broken"])
        self.assertIsNone(self.session.groups[0]["rerun"])
        report = summary(results, self.session)
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            runner.print_text(report)
        self.assertIn("parallel: 2 case(s) ran again alone; failed in their group and passed alone: demo/crowded", printed.getvalue())
        self.assertIn("run again alone after parallel group 1, where it was fail: the page was slow with company", printed.getvalue())

    def test_a_session_local_case_that_quits_the_app_is_told_to_be_app_global(self):
        def quits(ctx):
            ctx.app_will_quit()

        results = self.session.run_group("demo", [("quits", quits), ("b", case(self.app, "b"))])
        attempt = results[0]["parallel_attempt"]
        self.assertEqual(attempt["status"], "fail")
        self.assertIn("its SCOPES entry says session-local: classify it app-global", attempt["detail"])

    def test_the_silent_sound_hook_is_noted_per_case(self):
        session = StandInSession(self.app, plays_silent_sound=True)
        original = runner.invariants.play_silent_sound
        runner.invariants.play_silent_sound = lambda helper: ""
        try:
            results = session.run_group("demo", [("a", case(self.app, "a")), ("b", case(self.app, "b"))])
        finally:
            runner.invariants.play_silent_sound = original
        self.assertEqual([r["silent_sound_played"] for r in results], [True, True])


class Sound(unittest.TestCase):
    def setUp(self):
        self.app = StandInApp()
        self.session = StandInSession(self.app)

    def reading(self, *epochs):
        return {"since": 0, "until": time.time() + 60, "pids": [4242], "unnamed": [], "other_count": 0, "error": None,
                "offstage": [dict(ALERT, epoch=epoch) for epoch in epochs]}

    def group_results(self, names=("a", "b", "c"), actions=None):
        actions = actions or {}
        results = self.session.run_group("demo", [(name, case(self.app, name, actions.get(name))) for name in names])
        for result in results:
            result["required"] = True
        return results

    def test_a_request_in_a_group_that_did_not_run_again_fails_every_case_named(self):
        results = self.group_results()
        group = self.session.groups[0]
        middle = (group["window"][0] + group["window"][1]) / 2
        self.assertEqual(runner.apply_sound_requests(results, self.reading(middle), self.session.groups), [])
        for result in results:
            [finding] = findings_named(result, "no-sound-request")
            self.assertEqual(finding["group"], 1)
            self.assertIn("while parallel group 1 (a, b, c) ran", finding["detail"])
            self.assertIn("the group did not run again alone, so every case of the group fails", finding["detail"])
        report = summary(results, self.session)
        self.assertEqual((report["counts"]["fail"], report["invariants"]["unattributed"]), (3, 1))

    def test_a_group_with_a_request_runs_again_alone_and_the_case_is_named(self):
        results = self.group_results()
        group = self.session.groups[0]
        in_group = (group["window"][0] + group["window"][1]) / 2
        rerun = self.session.rerun_groups_for_sound(results, self.reading(in_group))
        self.assertEqual([g["id"] for g in rerun], [1])
        self.assertEqual(group["rerun"], "sound-server request")
        self.assertTrue(all("parallel_attempt" in r and r["required"] for r in results))
        # After the run, the reading holds the group's request and b's own, in b's window alone.
        b = results[1]
        alone = (b["window"][0] + b["window"][1]) / 2
        self.assertEqual(runner.apply_sound_requests(results, self.reading(in_group, alone), self.session.groups), [])
        self.assertEqual([r["status"] for r in results], ["pass", "fail", "pass"])
        [finding] = findings_named(b, "no-sound-request")
        self.assertNotIn("group", finding)

    def test_a_group_that_ran_again_with_no_request_alone_fails_every_case(self):
        results = self.group_results(("a", "b"))
        group = self.session.groups[0]
        in_group = (group["window"][0] + group["window"][1]) / 2
        self.session.rerun_groups_for_sound(results, self.reading(in_group))
        runner.apply_sound_requests(results, self.reading(in_group), self.session.groups)
        self.assertEqual([r["status"] for r in results], ["fail", "fail"])
        self.assertIn("no case asked for one when each ran alone, so every case of the group fails", results[0]["detail"])

    def test_a_request_in_a_case_alone_or_between_cases_is_judged_as_before(self):
        alone = self.session.run_case("demo", "solo", case(self.app, "solo"))
        alone["required"] = True
        results = [alone] + self.group_results(("a", "b"))
        inside = (alone["window"][0] + alone["window"][1]) / 2
        self.assertEqual(self.session.rerun_groups_for_sound(results, self.reading(inside)), [])
        outside = runner.apply_sound_requests(results, self.reading(inside, 1.0), self.session.groups)
        self.assertEqual(len(outside), 1)
        self.assertTrue(outside[0].startswith("sound-server request from an Offstage process between cases:"))
        self.assertEqual([r["status"] for r in results], ["fail", "pass", "pass"])

    def test_an_unreadable_log_runs_nothing_again(self):
        results = self.group_results(("a", "b"))
        self.assertEqual(self.session.rerun_groups_for_sound(results, {"error": "exited 64"}), [])
        self.assertTrue(all("parallel_attempt" not in r for r in results))


class Suites(unittest.TestCase):
    """run_suite with a stand-in suite: the plan, the order of results and where each case ran."""

    def setUp(self):
        self.app = StandInApp()
        self.root = Path(tempfile.mkdtemp(prefix="offstage-parallel-test-"))
        self.original = runner.load_suite

    def tearDown(self):
        runner.load_suite = self.original
        shutil.rmtree(self.root, ignore_errors=True)

    def suite(self, required, cases, table, extra=""):
        (self.root / "demo.required").write_text("\n".join(required) + "\n" + extra)
        runner.load_suite = lambda suites_dir, name: types.SimpleNamespace(CASES=cases, SCOPES=table)

    def test_app_global_cases_run_alone_between_groups_and_results_keep_the_order(self):
        names = ["a", "b", "G", "c", "d", "e", "H"]
        cases = {name: case(self.app, name, seconds=0.05) for name in names}
        cases["unwritten"] = None
        table = {name: ("app-global: stand-in" if name.isupper() else "session-local") for name in names}
        self.suite(names + ["unwritten", "missing"], cases, table)
        session = StandInSession(self.app, parallel=2)
        results = runner.run_suite(session, self.root, "demo")
        self.assertEqual([r["id"] for r in results], names + ["unwritten", "missing"])
        self.assertEqual([r.get("group") for r in results], [1, 1, None, 2, 2, None, None, None, None])
        self.assertEqual([r["status"] for r in results][-2:], ["unimplemented", "missing"])
        # An app-global case had the app to itself.
        log = self.app.log
        for name in ("G", "H"):
            start = next(t for case_id, kind, t in log if case_id == name and kind == "start")
            end = next(t for case_id, kind, t in log if case_id == name and kind == "end")
            others = [(c, k, t) for c, k, t in log if c != name and start <= t <= end]
            self.assertEqual(others, [], f"{name} shared the app with {others}")

    def test_without_parallel_every_case_runs_alone(self):
        cases = {name: case(self.app, name, seconds=0.01) for name in ("a", "b", "c")}
        self.suite(["a", "b", "c"], cases, {name: "session-local" for name in cases})
        results = runner.run_suite(StandInSession(self.app, parallel=1), self.root, "demo")
        self.assertTrue(all("group" not in r for r in results))
        self.assertEqual(self.app.most_at_once, 1)

    def test_only_and_cases_beyond_the_required_list(self):
        cases = {name: case(self.app, name, seconds=0.01) for name in ("a", "b", "extra")}
        self.suite(["a", "b"], cases, {name: "session-local" for name in cases})
        session = StandInSession(self.app, parallel=3)
        self.assertEqual([r["id"] for r in runner.run_suite(session, self.root, "demo")], ["a", "b", "extra"])
        self.assertEqual([r["id"] for r in runner.run_suite(session, self.root, "demo", only={"b"})], ["b"])

    def test_known_durations_put_the_slow_cases_together(self):
        cases = {name: case(self.app, name, seconds=0.01) for name in ("a", "b", "c", "d")}
        self.suite(["a", "b", "c", "d"], cases, {name: "session-local" for name in cases})
        durations = {"demo/a": 1, "demo/b": 20, "demo/c": 2, "demo/d": 10}
        session = StandInSession(self.app, parallel=2)
        results = runner.run_suite(session, self.root, "demo", durations=durations)
        self.assertEqual([r["id"] for r in results], ["a", "b", "c", "d"])
        self.assertEqual([g["cases"] for g in session.groups], [["b", "d"], ["c", "a"]])


class CommandLine(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="offstage-parallel-test-"))
        for name in ("act", "tools-power", "skeleton"):
            (self.root / f"{name}.required").write_text("case-a\n")

    def tearDown(self):
        shutil.rmtree(self.root, ignore_errors=True)

    def names(self, requested):
        with contextlib.redirect_stderr(io.StringIO()):
            return runner.suite_names(self.root, requested)

    def test_several_suites_in_the_order_given(self):
        self.assertEqual(self.names("tools-power,act"), ["tools-power", "act"])
        self.assertEqual(self.names(" act , act,skeleton "), ["act", "skeleton"])
        self.assertEqual(self.names("all"), ["act", "skeleton", "tools-power"])

    def test_unknown_or_mixed_suites_are_usage_errors(self):
        for requested in ("act,nope", "all,act", ",", "nope"):
            with self.subTest(suite=requested):
                with self.assertRaises(SystemExit) as raised:
                    self.names(requested)
                self.assertEqual(raised.exception.code, 2)

    def test_parallel_and_durations_are_checked_before_anything_starts(self):
        with contextlib.redirect_stderr(io.StringIO()) as errors:
            self.assertEqual(runner.main(["--suite", "act", "--suites-dir", str(self.root), "--parallel", "0"]), 2)
            self.assertEqual(runner.main(["--suite", "act", "--suites-dir", str(self.root), "--parallel", "9"]), 2)
            self.assertEqual(runner.main(["--suite", "act", "--suites-dir", str(self.root), "--durations",
                                          str(self.root / "no-such-report.json")]), 2)
        self.assertIn("--parallel takes 1 to 8, not 0", errors.getvalue())
        self.assertIn("--durations: cannot read", errors.getvalue())
        self.assertNotIn("mcp_relay_scenarios", sys.modules, "the helper must not run for a usage error")
        self.assertEqual(runner.parse_arguments(["--suite", "act"]).parallel, 1)

    def test_durations_come_from_an_earlier_report(self):
        report = {"results": [{"suite": "act", "id": "a", "status": "pass", "seconds": 4.5},
                              {"suite": "act", "id": "b", "status": "fail", "seconds": 12},
                              {"suite": "act", "id": "c", "status": "unimplemented", "seconds": 0}]}
        path = self.root / "earlier.json"
        path.write_text(json.dumps(report))
        self.assertEqual(runner.load_durations(path), {"act/a": 4.5, "act/b": 12.0})
        path.write_text("{}")
        with self.assertRaises(ValueError):
            runner.load_durations(path)


class WholeRun(unittest.TestCase):
    """runner.main end to end with a stand-in scenarios module, session and sound log: two suites in one run, --parallel 2,
    a sound request in a group's window that runs the group again before the run ends, and the one JSON report."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="offstage-parallel-test-"))
        self.saved = (runner.load_suite, runner.Session, runner.sound_requests.collect)
        self.app = StandInApp()
        (self.root / "act.required").write_text("a\nb\nG\n")
        (self.root / "tools.required").write_text("t1\nt2\n")
        suites = {
            "act": types.SimpleNamespace(CASES={"a": case(self.app, "a"), "b": case(self.app, "b"), "G": case(self.app, "G")},
                                         SCOPES={"a": "session-local", "b": "session-local", "G": "app-global: stand-in"}),
            "tools": types.SimpleNamespace(CASES={"t1": case(self.app, "t1"), "t2": case(self.app, "t2")},
                                           SCOPES={"t1": "session-local", "t2": "session-local"}),
        }
        runner.load_suite = lambda suites_dir, name: suites[name]
        scenarios = types.ModuleType("mcp_relay_scenarios")
        scenarios.SCRATCH = self.root / "scratch"
        scenarios.SCRATCH.mkdir()
        scenarios.dev_pause = lambda state: {"paused": False, "changed": False}
        scenarios.status_report = lambda windows=False: {}
        sys.modules["mcp_relay_scenarios"] = scenarios
        self.sessions = []

        def stand_in(scenarios, arguments, activates, plays_silent_sound, recorder):
            session = StandInSession(self.app, parallel=arguments.parallel)
            session.provider = types.SimpleNamespace(start=lambda: "", before_case=lambda: "", finish=lambda: "", events=[],
                                                     summary=lambda: "")
            session.notifications = types.SimpleNamespace(start=lambda: "", before_case=lambda: "", finish=lambda: "", events=[],
                                                          summary=lambda: "")
            self.sessions.append(session)
            return session
        runner.Session = stand_in
        self.readings = []

        def collect(since, until=None, pids=(), **_):
            # The first reading (before the run ends) holds a request in the act group's window; the last holds it too.
            groups = self.sessions[0].groups
            epoch = (groups[0]["window"][0] + groups[0]["window"][1]) / 2
            self.readings.append(since)
            return {"since": since, "until": time.time(), "pids": [4242], "unnamed": [], "other_count": 0, "error": None,
                    "offstage": [dict(ALERT, epoch=epoch)]}
        runner.sound_requests.collect = collect

    def tearDown(self):
        runner.load_suite, runner.Session, runner.sound_requests.collect = self.saved
        sys.modules.pop("mcp_relay_scenarios", None)
        shutil.rmtree(self.root, ignore_errors=True)

    def test_two_suites_in_parallel_groups_with_one_report(self):
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            code = runner.main(["--suite", "act,tools", "--suites-dir", str(self.root), "--parallel", "2", "--json"])
        report = json.loads(printed.getvalue())
        self.assertEqual([f"{r['suite']}/{r['id']}" for r in report["results"]], ["act/a", "act/b", "act/G", "tools/t1", "tools/t2"])
        self.assertEqual([(g["suite"], g["cases"]) for g in report["groups"]], [("act", ["a", "b"]), ("tools", ["t1", "t2"])])
        # The request in the act group's window ran that group again alone; no case asked for a sound alone, so both fail.
        self.assertEqual(report["groups"][0]["rerun"], "sound-server request")
        self.assertIsNone(report["groups"][1]["rerun"])
        self.assertEqual([r["status"] for r in report["results"]], ["fail", "fail", "pass", "pass", "pass"])
        self.assertTrue(all(r["required"] for r in report["results"]))
        self.assertEqual((report["invariants"]["unattributed"], report["run_again_alone"]), (1, 2))
        self.assertEqual(sorted(report["timing"]["suites"]), ["act", "tools"])
        self.assertEqual((report["timing"]["suites"]["act"]["groups"], report["timing"]["suites"]["tools"]["groups"]), (1, 1))
        self.assertIsNotNone(report["timing"]["run_seconds"])
        self.assertEqual(code, 1)
        self.assertEqual(len(self.readings), 2)
        self.assertGreaterEqual(self.readings[0], report["groups"][0]["window"][0] - 0.001)
        self.assertFalse((self.root / "scratch").exists(), "the run's scratch folder is removed")

    def test_a_provider_put_back_that_raises_still_turns_notifications_back_on(self):
        """ofs-ml8.5: the end of the run puts the provider and the notifications back on their own, so a provider switch that
        raises cannot leave the person's app silent; both failures are reported and fail the run."""
        finished = []
        stand_in = runner.Session

        def raising(*arguments):
            session = stand_in(*arguments)

            def provider_finish():
                raise TimeoutError("offstage-mcp did not exit")
            session.provider.finish = provider_finish
            session.notifications.finish = lambda: finished.append("notifications") or "the app did not turn them back on"
            return session
        runner.Session = raising
        with contextlib.redirect_stdout(io.StringIO()) as printed, contextlib.redirect_stderr(io.StringIO()):
            code = runner.main(["--suite", "tools", "--suites-dir", str(self.root), "--parallel", "2", "--json"])
        report = json.loads(printed.getvalue())
        self.assertEqual(finished, ["notifications"])
        self.assertEqual(report["provider_problem"], "TimeoutError: offstage-mcp did not exit")
        self.assertEqual(report["notifications_problem"], "the app did not turn them back on")
        self.assertFalse(report["ok"])
        self.assertEqual(code, 1)


class FixtureServer(unittest.TestCase):
    """skeleton.ensure_fixture_server, which every page-loading case calls: one serve.zsh --start for a run's cases, however
    many start at once, and another only when the server this run saw is gone. serve.zsh is a stand-in here."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="offstage-fixture-test-"))
        self.skeleton = runner.load_suite(HERE.parent / "suites", "skeleton")
        self.skeleton.SERVER_PID = self.root / "server.pid"
        self.skeleton.START_LOCK = self.root / "start.lock"
        self.starts = []
        self.skeleton.subprocess = types.SimpleNamespace(run=self.fake_run)
        self.serving = os.getpid()  # a process that is alive for the whole test

    def tearDown(self):
        shutil.rmtree(self.root, ignore_errors=True)

    def fake_run(self, command, **_):
        self.starts.append(command[-1])
        time.sleep(0.05)
        self.skeleton.SERVER_PID.write_text(f"{self.serving}\n")
        return types.SimpleNamespace(returncode=0, stdout=f"serve: already running (pid {self.serving})", stderr="")

    def test_one_start_for_the_cases_of_a_group_and_none_after(self):
        threads = [threading.Thread(target=self.skeleton.ensure_fixture_server) for _ in range(5)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.skeleton.ensure_fixture_server()
        self.assertEqual(self.starts, ["--start"])

    def test_a_server_that_went_away_is_started_again(self):
        self.skeleton.ensure_fixture_server()
        gone = subprocess.Popen(["/usr/bin/true"])
        gone.wait()
        self.skeleton.SERVER_PID.write_text(f"{gone.pid}\n")
        self.skeleton.ensure_fixture_server()
        self.assertEqual(self.starts, ["--start", "--start"])


class Timing(unittest.TestCase):
    def results(self):
        def result(suite, case_id, seconds, **extra):
            return {"suite": suite, "id": case_id, "status": "pass", "detail": "", "seconds": seconds, "invariants": [],
                    "window": [0, seconds], "required": True, **extra}
        return [result("act", "settle-polling-page", 22.4), result("act", "nav", 1.2, group=1),
                result("act", "settle-never-quiet", 10.9, group=1), result("act", "click", 3.0),
                result("tools-power", "tool-tabs", 6.0),
                {"suite": "act", "id": "unwritten", "status": "unimplemented", "detail": "", "seconds": 0, "invariants": [],
                 "required": True}]

    def test_each_suite_has_its_wall_time_summed_seconds_and_slowest_cases(self):
        groups = [{"id": 1, "suite": "act", "cases": ["nav", "settle-never-quiet"], "rerun": None}]
        arguments = argparse.Namespace(route=None, provider="fixture", suite="act,tools-power", parallel=2)
        report = runner.summarize(self.results(), "act,tools-power", arguments, groups=groups,
                                  suite_seconds={"act": 30.5, "tools-power": 6.2}, run_seconds=36.7)
        act = report["timing"]["suites"]["act"]
        self.assertEqual((act["cases"], act["case_seconds"], act["wall_seconds"], act["groups"]), (4, 37.5, 30.5, 1))
        self.assertEqual([case["id"] for case in act["slowest"]], ["settle-polling-page", "settle-never-quiet", "click", "nav"])
        self.assertEqual(report["timing"]["run_seconds"], 36.7)
        self.assertEqual(report["parallel"], 2)
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            runner.print_text(report)
        text = printed.getvalue()
        self.assertIn("PASS         act/settle-polling-page (22.4 s)", text)
        self.assertIn("PASS         act/nav (1.2 s)  [parallel group 1]", text)
        self.assertIn("UNIMPLEMENTED act/unwritten", text)
        self.assertIn("timing: act: 4 cases in 30.5 s (cases 37.5 s summed, 1 parallel group (0 run again alone)); "
                      "slowest: settle-polling-page 22.4 s, settle-never-quiet 10.9 s, click 3.0 s, nav 1.2 s", text)
        self.assertIn("timing: the cases took 36.7 s from the first to the last, up to 2 session-local cases at once", text)
        json.dumps(report)  # the report stays one JSON document

    def test_a_serial_report_says_every_case_ran_alone(self):
        arguments = argparse.Namespace(route=None, provider="fixture", suite="act")
        report = runner.summarize(self.results()[:1], "act", arguments, suite_seconds={"act": 23.0}, run_seconds=23.0)
        self.assertEqual((report["parallel"], report["groups"], report["run_again_alone"]), (1, [], 0))
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            runner.print_text(report)
        self.assertIn("every case alone", printed.getvalue())


if __name__ == "__main__":
    unittest.main()
