"""harness/e2e.zsh's runner: runs suite cases through the real offstage-mcp helper and checks the
invisibility invariants around each one (ofs-faf.15), or around each parallel group of session-local cases with
--parallel (ofs-2vk). See harness/e2e.zsh for usage and exit codes."""

import argparse
import importlib.util
import json
import os
import shutil
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "scripts/e2e"))
sys.path.insert(0, str(ROOT / "harness/lib/python"))

import invariants  # noqa: E402
import scopes  # noqa: E402
import sound_requests  # noqa: E402
from context import CaseFailure, CaseSkipped, Context  # noqa: E402
from notifications import NotificationOptOut  # noqa: E402
from provider import ProviderSwitch  # noqa: E402
from record import RunRecorder, folder_problem  # noqa: E402
from sessions import SessionLedger, end_sessions, listed_in, run_check  # noqa: E402

PASSING = "pass"
STATUSES_NOT_RUN = ("unimplemented", "missing")
MAX_PARALLEL = 8
SLOWEST_SHOWN = 5  # the slowest cases each suite's timing line names
# One provider switch at a time: the cases of a parallel group each ask before they start (`ProviderSwitch.before_case`).
PROVIDER_LOCK = threading.Lock()


def parse_arguments(argv):
    parser = argparse.ArgumentParser(prog="e2e.zsh", description="Run e2e suites through the real offstage-mcp helper.")
    parser.add_argument("--suite", required=True,
                        help="a suite name, several separated by commas (run in that order, sharing the app and the fixture "
                             "server), or 'all'")
    parser.add_argument("--parallel", type=int, default=1, metavar="N",
                        help="run up to N session-local cases at once, each in its own sessions, inside one invariant window; "
                             "app-global cases still run alone (default 1: every case alone)")
    parser.add_argument("--durations", metavar="REPORT",
                        help="a --json report of an earlier run: with --parallel, the session-local cases are grouped by its "
                             "seconds, slowest first (so session-local cases must not depend on their order)")
    parser.add_argument("--route", choices=["spi", "nsevent", "js"],
                        help="pin each case's sessions to one input route, through the app's dev hook (ofs-5uz.3)")
    parser.add_argument("--provider", choices=["fixture", "1password"], default="fixture",
                        help="credential provider: fixture switches the app to it for the run through its dev hook (dev builds "
                             "only) and puts 1password back at the end; 1password sends nothing (ofs-57v.3)")
    parser.add_argument("--json", action="store_true", help="print one JSON document instead of text")
    parser.add_argument("--only", help="comma-separated case ids: run just these cases of the suite (others are neither run nor reported)")
    parser.add_argument("--suites-dir", default=str(ROOT / "harness/suites"), help="where <name>.required and <name>.py live")
    parser.add_argument("--record", metavar="DIR",
                        help="keep what the run could have leaked into (tool responses, helper traces, spill and downloads "
                             "copies, process ids, case windows) in DIR, a new folder, for harness/leaks.zsh (ofs-57v.10)")
    return parser.parse_args(argv)


# MARK: Suites


def suite_names(suites_dir: Path, requested: str):
    """The suites `--suite` names, in its order without repeats: one name, several separated by commas, or 'all' (alone).
    An unknown name is a usage error (exit 2)."""
    available = sorted(path.stem for path in suites_dir.glob("*.required"))
    parts = [part.strip() for part in requested.split(",") if part.strip()]
    if parts == ["all"]:
        return available
    if "all" in parts or not parts:
        print(f"e2e.zsh: --suite takes 'all' alone, or suite names separated by commas (have: {', '.join(available)})",
              file=sys.stderr)
        raise SystemExit(2)
    unknown = [part for part in parts if part not in available]
    if unknown:
        print(f"e2e.zsh: no suite '{unknown[0]}' (have: {', '.join(available)})", file=sys.stderr)
        raise SystemExit(2)
    return list(dict.fromkeys(parts))


def required_ids(suites_dir: Path, name: str):
    lines = (suites_dir / f"{name}.required").read_text().splitlines()
    return [line.strip() for line in lines if line.strip() and not line.lstrip().startswith("#")]


def load_suite(suites_dir: Path, name: str):
    """The suite's scenario module (CASES, and SCOPES for --parallel), or None when it has no scenario file yet."""
    path = suites_dir / f"{name}.py"
    if not path.exists():
        return None
    spec = importlib.util.spec_from_file_location(f"offstage_suite_{name}", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_cases(suites_dir: Path, name: str):
    """The suite's case functions by id, or None when the suite has no scenario file yet."""
    module = load_suite(suites_dir, name)
    return None if module is None else dict(module.CASES)


def load_durations(path):
    """"suite/id" -> seconds from an earlier --json report, for `--durations`; raises ValueError when it cannot be read."""
    try:
        report = json.loads(Path(path).read_text())
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"cannot read {path}: {error}") from error
    results = report.get("results") if isinstance(report, dict) else None
    if not isinstance(results, list):
        raise ValueError(f"{path} is not a harness/e2e.zsh --json report (no results)")
    return {f"{r['suite']}/{r['id']}": float(r["seconds"]) for r in results
            if isinstance(r, dict) and r.get("suite") and r.get("id") and isinstance(r.get("seconds"), (int, float))
            and r.get("status") not in STATUSES_NOT_RUN}


# MARK: Running cases


@dataclass
class Window:
    """One invariant window: a case run alone, or a parallel group. The counters are read at its start and its end; the
    window sampler's samples between the two marks, and the sound server's log between `start` and `end`, belong to it."""
    start: float
    segments: object
    mark: int
    end: float = 0.0


@dataclass
class Outcome:
    """What running one case's function gave, before the invariants of its window are judged."""
    status: str
    detail: str
    seconds: float
    window: list  # [start, end] of the case's own run, epoch seconds
    context: object = None
    notes: dict = field(default_factory=dict)


def ran_alone(result):
    """True for a result whose window held that case alone: every case without --parallel, and a case of a parallel group
    that was run again alone (it keeps the group's run in `parallel_attempt`)."""
    return "group" not in result or "parallel_attempt" in result


class Session:
    """What every case in a run shares: the helper binary, the window sampler and the options.

    `run_case` runs one case alone in its own window, as every case runs without --parallel. `run_group` runs a parallel
    group of session-local cases, each on its own thread in its own sessions, inside one window: the counters, the window
    sampler and (after the run) the sound server's log are judged once for the group. When an invariant is violated in a
    group's window, every case of the group runs again alone, so the violation is named by case; when no case violates it
    alone, every case of the group fails with it. A case that fails in a group runs again alone, and its result is that run's,
    with the group's in `parallel_attempt`."""

    def __init__(self, scenarios, arguments, activates_for_test, plays_silent_sound=False, recorder=None):
        self.scenarios = scenarios
        self.arguments = arguments
        self.recorder = recorder  # --record (record.py): told when each case ends, before its helpers stop
        self.helper_binary = scenarios.HELPER
        self.activates_for_test = activates_for_test
        self.plays_silent_sound = plays_silent_sound
        self.sampler = invariants.WindowSampler(find_probe())
        # For the sound invariant: the app's launchd pids seen around each case (it also matches by name).
        self.agent_label = invariants.run_helper_command(self.helper_binary, "--identifiers").get("launchAgentLabel", "")
        self.app_pids = set()
        # The run's credential provider (ofs-57v.3): switched at the start, again after the app restarts, back at the end.
        self.provider = ProviderSwitch(arguments.provider, select=lambda name: scenarios.dev_credential_provider(name),
                                       status=lambda: scenarios.status_report(windows=False),
                                       pid=lambda: invariants.app_pid(self.agent_label))
        # The notification opt-out (ofs-ml8.5): turned off at the start, again after the app restarts, back on at the end. A run
        # that cannot confirm it stops before its first case, and a case that cannot does not run (harness/e2e/notifications.py).
        self.notifications = NotificationOptOut(send=lambda state: scenarios.dev_notifications(state),
                                                pid=lambda: invariants.app_pid(self.agent_label))
        self.setup_groups(getattr(arguments, "parallel", 1))
        self.setup_sessions()

    def setup_groups(self, parallel):
        """The state of --parallel: how many cases may run at once, the lock the group's threads share, and the groups run."""
        self.parallel = max(1, int(parallel or 1))
        self.lock = threading.RLock()  # app_pids, the recorder and a group's counter segments, across a group's threads
        self.groups = []  # every parallel group: its suite, cases, window and findings, and why it ran again alone
        self.group_members = {}  # group id -> [(case id, function)], to run them again alone

    def setup_sessions(self):
        """The ledger of the sessions the run's helpers start (ofs-8d4; harness/e2e/sessions.py), told of each helper as it
        starts, so that each case's sessions end when the case does and the run can check after its last case that none
        is left. Session.close stops the telling."""
        self.ledger = SessionLedger()
        self.stray_ends = []  # what became of the sessions started on a thread no case owned, ended after their window
        self.deferred_sessions = []  # sessions a case could not end because the app had quit; they come back at its launch
        self.deferred_ends = []  # what became of them once ended
        observers = getattr(getattr(self.scenarios, "Helper", None), "session_observers", None)
        self.session_observers = observers if isinstance(observers, list) else None
        if self.session_observers is not None:
            self.session_observers.append(self.ledger.observe)

    # Ending sessions (ofs-8d4), through the scenarios module's dev hook and status (the runner's tests give a stand-in app).

    def end_session(self, session):
        """Ends `session` as `/clear` does, through the dev hook (dev-signed apps only, as every run needs). Returns the
        app's answer."""
        return self.scenarios.dev_session_hook(session, "--dev-end-session")

    def listed_sessions(self):
        """The Claude session ids `status --json` lists, or None when the app did not answer. Starts the app when it is not
        running, so callers ask only while it runs."""
        return listed_in(self.scenarios.status_report(windows=False))

    def app_running(self):
        return self.current_app_pid() is not None

    def end_sessions(self, sessions):
        """Ends `sessions` in the app, unless it is not running (harness/e2e/sessions.py, `end_sessions`): then they are
        kept to end once it runs again. Sessions an earlier case left that way are ended first, if the app runs now."""
        self.end_deferred()
        outcome = end_sessions(sessions, self.end_session, self.listed_sessions, self.app_running)
        if outcome["deferred"]:
            with self.lock:
                self.deferred_sessions.extend(outcome["deferred"])
        return outcome

    def end_deferred(self, starting_the_app=False):
        """Ends the sessions cases left while the app was down (ofs-p26): a quit writes their records and the next launch
        brings them back. Only while the app runs, unless `starting_the_app`: after the last case the end hook starts it,
        so no session of the run comes back in the person's menu at a later launch."""
        with self.lock:
            carried, self.deferred_sessions = self.deferred_sessions, []
        if not carried:
            return
        running = (lambda: True) if starting_the_app else self.app_running
        outcome = end_sessions(carried, self.end_session, self.listed_sessions, running)
        with self.lock:
            self.deferred_sessions.extend(outcome["deferred"])
            self.deferred_ends.append(outcome)

    def end_strays(self):
        """Ends the sessions started on a thread no case owned while a group ran (a thread a case made); none otherwise."""
        strays = self.ledger.take_strays()
        if strays:
            outcome = self.end_sessions(strays)
            with self.lock:
                self.stray_ends.append(outcome)

    def check_sessions(self):
        """After the last case: (the check, the problem) of `run_check`, which ends any session of the run still listed.
        Sessions left while the app was down are ended first, starting the app if it must."""
        self.end_deferred(starting_the_app=True)
        return run_check(self.ledger.started, self.listed_sessions, self.end_session, self.app_running)

    # The app, read around each window. A stand-in session for the runner's tests replaces these four.

    def read_counters(self):
        return invariants.read_counters(self.helper_binary)

    def current_app_pid(self):
        return invariants.app_pid(self.agent_label)

    def settle(self):
        time.sleep(invariants.SETTLE_SECONDS)

    def note_app_pid(self):
        pid = self.current_app_pid()
        if pid:
            with self.lock:
                self.app_pids.add(pid)

    # Windows.

    def open_window(self):
        start = time.time()
        before = self.read_counters()
        self.note_app_pid()
        segments = invariants.CounterSegments(before, self.current_app_pid())
        self.sampler.wait_for_first_sample()
        return Window(start=start, segments=segments, mark=self.sampler.mark())

    def close_window(self, window):
        """Judges the window's invariants: the counters over it (summed over the app's processes when a case announced a
        quit) and the window sampler's samples. Returns the findings as dicts."""
        self.settle()
        # The app may be down (a case that quit it): reading the counters would start it, so only a running app is read.
        pid_after = self.current_app_pid()
        window.segments.finish(self.read_counters() if pid_after else None, pid_after)
        self.note_app_pid()
        with self.lock:
            self.app_pids |= window.segments.pids
            own = frozenset(self.app_pids)
        delta, problem = window.segments.result()
        window.end = time.time()
        return [finding.as_dict() for finding in
                invariants.evaluate_delta(delta, problem, self.sampler.since(window.mark), own_pids=own)]

    def announce_quit(self, segments):
        """The case is about to quit the app: read its counters now, from the process about to end. Reads nothing when
        the app is not running (a `--counters` call would start it)."""
        pid = self.current_app_pid()
        if pid is None:
            return
        reading = self.read_counters()
        with self.lock:
            segments.announce_quit(reading, pid)
            self.app_pids.add(pid)

    # One case alone.

    def run_case(self, suite, case_id, function):
        window = self.open_window()
        outcome = self.run_function(function, on_quit=lambda: self.announce_quit(window.segments))
        self.end_strays()
        findings = self.close_window(window)
        return self.result(suite, case_id, outcome, findings, [window.start, window.end])

    def run_function(self, function, on_quit):
        """Runs one case's function with a context of its own, then stops its helpers and ends its sessions (ofs-8d4),
        whatever its outcome. Never raises: a crash, in the case or around it, is a failed outcome. A session that would
        not end does not fail the case (what it checks is its own); it is in the result, and the run's check after its
        last case fails for it."""
        started_at, started = time.time(), time.monotonic()
        context, notes = None, {}
        try:
            context = Context(self.scenarios, route=self.arguments.route, provider=self.arguments.provider,
                              on_app_will_quit=on_quit, ensure_provider=self.ensure_provider, end_sessions=self.end_sessions)
            self.ledger.bind(context)
            status, detail = self.execute(context, function, notes)
        except Exception as error:  # noqa: BLE001 - only the context's creation can get here
            status, detail = "fail", f"{type(error).__name__}: {error}"
        seconds = round(time.monotonic() - started, 2)
        if context is not None:
            try:
                if self.recorder:
                    with self.lock:
                        # Before the sessions end: the app deletes a session's spill folder when it ends.
                        self.recorder.case_ending(context.sessions)
            finally:
                try:
                    context.close()
                except Exception as error:  # noqa: BLE001 - a helper that would not stop fails its case, not the run
                    if status == PASSING:
                        status, detail = "fail", f"stopping the case's helpers failed: {type(error).__name__}: {error}"
                finally:
                    self.ledger.unbind(context)
            if context.session_end is not None:
                notes["sessions"] = context.session_end
        return Outcome(status, detail, seconds, [started_at, time.time()], context, notes)

    def ensure_provider(self):
        """After a case restarted the app: the provider and the notification opt-out, which the app keeps in memory."""
        with PROVIDER_LOCK:
            problem = self.provider.before_case()
            notifications = self.notifications.before_case()
        if notifications:
            problem = "; ".join(filter(None, [problem, f"notifications: {notifications}"]))
        return problem

    def execute(self, context, function, notes=None):
        with PROVIDER_LOCK:
            problem = self.provider.before_case()
            notifications = self.notifications.before_case()
        if notifications:
            # Checked first: without the opt-out a wait on the person would post a real notification.
            return "fail", f"notifications: {notifications}"
        if problem:
            return "fail", f"--provider {self.arguments.provider}: {problem}"
        if self.activates_for_test:
            problem = invariants.force_activation(self.helper_binary)
            if problem:
                return "fail", f"OFFSTAGE_TEST_ACTIVATE=1 but the activation hook refused: {problem}"
        if self.plays_silent_sound:
            problem = invariants.play_silent_sound(self.helper_binary)
            if problem:
                return "fail", f"OFFSTAGE_TEST_SILENT_SOUND=1 but the silent sound hook refused: {problem}"
            if notes is not None:  # result() reads this per-case note, so parallel cases do not share state
                notes["silent_sound_played"] = True
        try:
            function(context)
            return PASSING, ""
        except CaseSkipped as skipped:
            return "skipped", str(skipped)
        except CaseFailure as failure:
            return "fail", str(failure)
        except Exception as error:  # a crashing case is a failed case, not a crashed run
            return "fail", f"{type(error).__name__}: {error}"

    def result(self, suite, case_id, outcome, findings, window):
        status, detail = outcome.status, outcome.detail
        if any(finding["status"] == "violated" for finding in findings) and status == PASSING:
            status, detail = "fail", "; ".join(finding["detail"] for finding in findings if finding["status"] == "violated")
        result = {"suite": suite, "id": case_id, "status": status, "detail": detail, "seconds": outcome.seconds,
                  "invariants": findings, "window": [round(window[0], 3), round(window[1], 3)]}
        if self.plays_silent_sound:
            result["silent_sound_played"] = bool(outcome.notes.get("silent_sound_played"))
        if self.arguments.route:
            result["route_pins"] = outcome.context.route_pins if outcome.context is not None else []
        if outcome.context is not None and outcome.context.measurements:
            result["measurements"] = outcome.context.measurements
        if outcome.notes.get("sessions") is not None:
            # The case's sessions, ended as it ended (ofs-8d4): started, ended, gone already, left, and the app's answers.
            result["sessions"] = outcome.notes["sessions"]
        if self.recorder:
            with self.lock:
                self.recorder.case_done(result)
        return result

    # A parallel group.

    def run_group(self, suite, members):
        """Runs `members` ([(case id, function)], session-local cases) at once, each on its own thread, inside one window.
        Returns their results in member order: each case's own, or its run alone when the group ran again."""
        group = {"id": len(self.groups) + 1, "suite": suite, "cases": [case_id for case_id, _ in members]}
        self.groups.append(group)
        self.group_members[group["id"]] = list(members)
        # Once for the group, so that its threads find the provider and the notification opt-out in place (a restarted app is
        # switched here). Each member checks both again in `execute` and does not run when either fails.
        with PROVIDER_LOCK:
            self.provider.before_case()
            self.notifications.before_case()
        window = self.open_window()
        outcomes, quits = [None] * len(members), set()

        def run(index, case_id, function):
            def on_quit():
                quits.add(case_id)
                self.announce_quit(window.segments)
            started = time.time()
            try:
                outcomes[index] = self.run_function(function, on_quit)
            except Exception as error:  # noqa: BLE001 - the recorder, say: the case fails, the group goes on
                outcomes[index] = Outcome("fail", f"{type(error).__name__}: {error}", 0, [started, time.time()])

        threads = [threading.Thread(target=run, args=(index, case_id, function), name=f"e2e {suite}/{case_id}", daemon=True)
                   for index, (case_id, function) in enumerate(members)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.end_strays()
        findings = self.close_window(window)
        group.update(window=[round(window.start, 3), round(window.end, 3)], seconds=round(window.end - window.start, 2),
                     findings=findings, rerun=None, rerun_cases=[])
        tagged = [dict(finding, group=group["id"]) for finding in findings]
        results = []
        for (case_id, _), outcome in zip(members, outcomes):
            if case_id in quits and outcome.status == PASSING:
                outcome.status = "fail"
                outcome.detail = ("the case announced an app quit while it ran in a parallel group, but its SCOPES entry says "
                                  "session-local: classify it app-global")
            result = self.result(suite, case_id, outcome, [dict(finding) for finding in tagged], outcome.window)
            result["group"] = group["id"]
            results.append(result)
        violated = [finding for finding in findings if finding["status"] == "violated"]
        if violated:
            return self.rerun_alone(group, results, violated, "invariants: " + ", ".join(f["name"] for f in violated))
        final = []
        for result, (case_id, function) in zip(results, members):
            if result["status"] != "fail":
                final.append(result)
                continue
            group["rerun_cases"].append(case_id)
            final.append(self.again_alone(group, result, function))
        return final

    def again_alone(self, group, result, function):
        """Runs a case of `group` again alone; its result keeps the group's run in `parallel_attempt`."""
        again = self.run_case(group["suite"], result["id"], function)
        again["group"] = group["id"]
        again["parallel_attempt"] = {key: result.get(key) for key in ("status", "detail", "seconds", "window")}
        return again

    def rerun_alone(self, group, results, violated, reason):
        """Runs every case of `group` again alone, one after another (those already run again alone keep that run), so a
        violation seen in the group's window is named by case. Each violated finding of the group that no case shows
        alone fails every case of the group, naming them. Returns the results in the group's order."""
        group["rerun"] = reason
        members = dict(self.group_members[group["id"]])
        final = [result if "parallel_attempt" in result else self.again_alone(group, result, members[result["id"]])
                 for result in results]
        for finding in violated:
            if any(f["name"] == finding["name"] and f["status"] == "violated" and "group" not in f
                   for result in final for f in result["invariants"]):
                continue
            detail = (f"{finding['name']} was violated while parallel group {group['id']} ({', '.join(group['cases'])}) ran: "
                      f"{finding['detail']}; no case violated it when each ran alone, so every case of the group fails")
            for result in final:
                fail_case(result, finding["name"], detail, group=group["id"])
        return final

    def rerun_groups_for_sound(self, results, reading):
        """Before a --parallel run ends: each parallel group in whose window the sound server logged a request from an
        Offstage process (outside every window that held one case alone) runs again one case at a time, so the reading
        after the run names the case. Replaces the group's results in `results` and returns the groups run again."""
        if not self.groups or not isinstance(reading, dict) or reading.get("error"):
            return []
        wanted = []
        for request in reading.get("offstage", []):
            epoch = request["epoch"]
            if any(ran_alone(r) and r.get("window") and r["window"][0] <= epoch <= r["window"][1] for r in results):
                continue
            group = next((g for g in self.groups if not g.get("rerun") and g.get("window")
                          and g["window"][0] <= epoch <= g["window"][1]), None)
            if group is not None and group not in wanted:
                wanted.append(group)
        for group in wanted:
            positions = [index for index, r in enumerate(results) if r.get("group") == group["id"]]
            final = self.rerun_alone(group, [results[index] for index in positions], [], "sound-server request")
            for index, result in zip(positions, final):
                result["required"] = results[index].get("required", result.get("required"))
                results[index] = result
        return wanted

    def close(self):
        self.sampler.stop()
        if self.session_observers is not None and self.ledger.observe in self.session_observers:
            self.session_observers.remove(self.ledger.observe)


def find_probe() -> Path:
    probe = ROOT / "build/harness/e2e-probe"
    if not probe.exists():
        raise SystemExit("e2e.zsh: build/harness/e2e-probe is missing; run harness/e2e.zsh, not the runner directly")
    return probe


# MARK: Suites to results


def run_suite(session, suites_dir: Path, name: str, only=None, durations=None):
    """Runs the suite's cases: the required ones in their order (with `only`, just those named), then any the scenario
    file has that the .required file does not list. With `session.parallel` above 1 the session-local cases run in
    parallel groups (scopes.plan). Returns one result per case, in that order."""
    required = required_ids(suites_dir, name)
    module = load_suite(suites_dir, name)
    cases = None if module is None else dict(module.CASES)
    table = getattr(module, "SCOPES", None)
    order, fixed, runnable = [], {}, []
    for case_id in required:
        if only is not None and case_id not in only:
            continue
        order.append(case_id)
        if cases is None:
            fixed[case_id] = not_run(name, case_id, "unimplemented", "the suite has no scenario file yet")
        elif case_id not in cases:
            fixed[case_id] = not_run(name, case_id, "missing", "listed in the .required file, but the scenario file has no such case")
        elif cases[case_id] is None:
            fixed[case_id] = not_run(name, case_id, "unimplemented", "the scenario file lists the case without a function yet")
        else:
            runnable.append(case_id)
    for case_id, function in (cases or {}).items():
        if case_id not in required and only is None and function is not None:
            order.append(case_id)
            runnable.append(case_id)
    planned = [scopes.Planned(name, case_id, scopes.scope_of(table, case_id)) for case_id in dict.fromkeys(runnable)]
    for step in scopes.plan(planned, session.parallel, durations):
        if len(step) == 1:
            fixed[step[0].id] = session.run_case(name, step[0].id, cases[step[0].id])
            continue
        for result in session.run_group(name, [(case.id, cases[case.id]) for case in step]):
            fixed[result["id"]] = result
    return [fixed[case_id] for case_id in dict.fromkeys(order)]


def not_run(suite, case_id, status, detail):
    return {"suite": suite, "id": case_id, "status": status, "detail": detail, "seconds": 0, "invariants": []}


# MARK: The sound invariant (ofs-285.15)


def apply_sound_requests(results, reading, groups=()):
    """Fails each case in whose window an Offstage process asked the sound server for a sound, with a violated
    `no-sound-request` finding naming the request; returns the run-level failures (requests outside every case's
    window, or an unreadable log). A case in which the app played its silent sound (OFFSTAGE_TEST_SILENT_SOUND=1) and
    whose window holds no such request fails too, with a violated `silent-sound-logged` finding: the demonstration
    showed nothing there.

    With --parallel, `groups` are the parallel groups (Session.groups). A request in a group's window is the group's: when
    the group ran again one case at a time (Session.rerun_groups_for_sound) and a case asked for a sound alone, that case
    has failed for it already; otherwise every case of the group fails with it, named."""
    if not isinstance(reading, dict) or reading.get("error"):
        return sound_requests.failures(reading)
    outside, in_groups = [], []
    for request in reading.get("offstage", []):
        line = sound_requests.Request(**request).describe()
        epoch = request["epoch"]
        owner = next((r for r in results if ran_alone(r) and r.get("window") and r["window"][0] <= epoch <= r["window"][1]), None)
        if owner is not None:
            fail_case(owner, "no-sound-request", f"sound-server request from an Offstage process: {line}")
            continue
        group = next((g for g in groups if g.get("window") and g["window"][0] <= epoch <= g["window"][1]), None)
        if group is None:
            outside.append(f"sound-server request from an Offstage process between cases: {line}")
            continue
        in_groups.append((group, line))
    for group, line in in_groups:
        members = [r for r in results if r.get("group") == group["id"]]
        if group.get("rerun") and any(f["name"] == "no-sound-request" and "group" not in f
                                      for r in members if "parallel_attempt" in r for f in r["invariants"]):
            continue  # the cases' runs alone named the one that asks for sounds
        cases = ", ".join(group.get("cases") or [r["id"] for r in members])
        why = "no case asked for one when each ran alone" if group.get("rerun") else "the group did not run again alone"
        detail = (f"sound-server request from an Offstage process while parallel group {group['id']} ({cases}) ran: {line}; "
                  f"{why}, so every case of the group fails")
        for result in members:
            fail_case(result, "no-sound-request", detail, group=group["id"])
    for result in results:
        if result.get("silent_sound_played") and not any(f["name"] == "no-sound-request" for f in result["invariants"]):
            fail_case(result, "silent-sound-logged", sound_requests.silent_sound_unseen("in this case's window"))
    return outside


def fail_case(result, name, detail, group=None):
    """Adds a violated finding to a case's result and fails the case if it had passed. `group`: the parallel group whose
    window the finding is about, so the summary counts it once for the group."""
    finding = {"name": name, "status": "violated", "detail": detail}
    if group is not None:
        finding["group"] = group
    result["invariants"].append(finding)
    if result["status"] == PASSING:
        result["status"], result["detail"] = "fail", detail


# MARK: Report


def reset_pause(scenarios):
    """Turns off the pause of every session (ofs-ml8.13) at the start of a run: the app stores it in settings.json, so a
    pause left by an earlier, killed run, or set from the status menu, would refuse every action. Returns the app's answer
    to `--dev-pause off` and a problem, empty unless the app stays paused (a build without dev hooks cannot be resumed by
    the runner: the person chooses Resume Agents)."""
    answer = scenarios.dev_pause("off")
    if "error" not in answer:
        return answer, "" if answer.get("paused") is False else f"--dev-pause off left the app paused: {answer}"
    report = scenarios.status_report(windows=False) or {}
    pause = (report.get("app") or {}).get("pause") or {}
    if pause.get("paused") is True:
        return answer, ("every session is paused in the app (Pause Agents) and the runner cannot resume it "
                        f"({answer['error']}); choose Resume Agents in Offstage's menu, then run again")
    return answer, ""


def unique_findings(results):
    """Every invariant finding of the run, a finding about a parallel group's window counted once for the group, however
    many of its cases carry it."""
    seen, found = set(), []
    for result in results:
        for finding in result["invariants"]:
            if finding.get("group") is not None:
                key = (finding["group"], finding["name"], finding["status"], finding["detail"])
                if key in seen:
                    continue
                seen.add(key)
            found.append(finding)
    return found


def timing(results, suite_seconds=None, groups=(), run_seconds=None, slowest=SLOWEST_SHOWN):
    """Where the run's time went (ofs-2vk): per suite, the cases that ran, their seconds summed, the suite's wall time (with
    --parallel, under the sum), its parallel groups and its slowest cases. A case run again alone after its group counts
    its run alone; its run in the group is in its result's `parallel_attempt`."""
    suites = {}
    for result in results:
        if result["status"] in STATUSES_NOT_RUN:
            continue
        entry = suites.setdefault(result["suite"], {"cases": 0, "case_seconds": 0.0, "slowest": []})
        entry["cases"] += 1
        entry["case_seconds"] += result.get("seconds") or 0
        entry["slowest"].append({"id": result["id"], "seconds": result.get("seconds") or 0})
    for name, entry in suites.items():
        entry["case_seconds"] = round(entry["case_seconds"], 2)
        entry["slowest"] = sorted(entry["slowest"], key=lambda case: -case["seconds"])[:slowest]
        entry["wall_seconds"] = (suite_seconds or {}).get(name)
        entry["groups"] = sum(1 for group in groups if group.get("suite") == name)
        entry["groups_run_again"] = sum(1 for group in groups if group.get("suite") == name and group.get("rerun"))
    return {"run_seconds": run_seconds, "suites": suites}


def summarize(results, requested_suite, arguments, sound_reading=None, sound_failures=(), provider_switches=(),
              provider_problem="", pause_reset=None, groups=(), suite_seconds=None, run_seconds=None, notification_opt_out=(),
              notifications_problem="", sessions_check=None, sessions_problem=""):
    ran = [r for r in results if r["status"] not in STATUSES_NOT_RUN]
    findings = unique_findings(results)
    required_total = sum(1 for r in results if r["required"])
    counts = {status: sum(1 for r in results if r["status"] == status)
              for status in (PASSING, "fail", "skipped", "unimplemented", "missing")}
    unattributed = sum(1 for f in findings if f["status"] == "violated")
    attributed = sum(1 for f in findings if f["status"] == "attributed")
    logged = sum(1 for f in findings if f["status"] == "logged")
    ok = (all(r["status"] == PASSING for r in results) and unattributed == 0 and not sound_failures and not provider_problem
          and not notifications_problem and not sessions_problem)
    line = (f"cases={len(ran)} required={required_total} skipped={counts['skipped']} passed={counts[PASSING]} "
            f"failed={counts['fail']} unimplemented={counts['unimplemented']} missing={counts['missing']} "
            f"invariants_unattributed={unattributed} invariants_attributed={attributed} invariants_logged={logged}")
    return {"suite": requested_suite, "route": arguments.route, "provider": arguments.provider, "ok": ok,
            # Every switch of the app's credential provider and the app's answer (ofs-57v.3), and a failure to put 1password
            # back at the end, which fails the run: the app would otherwise stay on fixture data.
            "provider_switches": list(provider_switches), "provider_problem": provider_problem,
            # The app's answer to the pause reset at the start of the run (ofs-ml8.13; `reset_pause`).
            "pause_reset": pause_reset,
            # Every send of the notification opt-out and the app's answer (ofs-ml8.5), and a failure to turn notifications
            # back on at the end, which fails the run: the app would otherwise stay silent until it quits.
            "notification_opt_out": list(notification_opt_out), "notifications_problem": notifications_problem,
            # The run's sessions after its last case (ofs-8d4; sessions.run_check): how many it started, how many status --json
            # still listed, ended then, and still listed after that; a session left fails the run. Counts only.
            "sessions_check": sessions_check, "sessions_problem": sessions_problem,
            # Read by the persistence suite's cookie-quit alone, which stubs those symbols in the app that writes the
            # cookie (harness/suites/persistence.py); named here so a red demonstration run is labeled.
            "spi_disable": os.environ.get("OFFSTAGE_SPI_DISABLE", ""),
            "cookie_quit_variants": os.environ.get("OFFSTAGE_COOKIE_QUIT_VARIANTS", ""),
            "summary": line, "cases": len(ran), "required": required_total, "skipped": counts["skipped"],
            "counts": counts, "invariants": {"unattributed": unattributed, "attributed": attributed, "logged": logged}, "results": results,
            "sound_requests": sound_reading, "sound_request_failures": list(sound_failures),
            # --parallel (ofs-2vk): how many cases could run at once, and every parallel group with its window and findings.
            "parallel": getattr(arguments, "parallel", 1) or 1, "groups": list(groups),
            "run_again_alone": sum(1 for r in results if "parallel_attempt" in r),
            "timing": timing(results, suite_seconds, groups, run_seconds)}


def where_ran(result):
    """How a case ran, for its line: nothing when alone without --parallel."""
    if "group" not in result:
        return ""
    attempt = result.get("parallel_attempt")
    if attempt is None:
        return f"  [parallel group {result['group']}]"
    return (f"  [run again alone after parallel group {result['group']}, where it was {attempt['status']}"
            + (f": {attempt['detail']}" if attempt.get("detail") else "") + "]")


def print_timing(report):
    """One line per suite: its wall time, its cases' seconds summed, its parallel groups and its slowest cases."""
    for name, entry in (report.get("timing") or {}).get("suites", {}).items():
        wall = f"{entry['wall_seconds']:.1f} s" if entry.get("wall_seconds") is not None else "?"
        groups = ""
        if entry.get("groups"):
            plural = "" if entry["groups"] == 1 else "s"
            groups = f", {entry['groups']} parallel group{plural} ({entry.get('groups_run_again', 0)} run again alone)"
        slowest = ", ".join(f"{case['id']} {case['seconds']:.1f} s" for case in entry["slowest"])
        print(f"timing: {name}: {entry['cases']} cases in {wall} (cases {entry['case_seconds']:.1f} s summed{groups}); "
              f"slowest: {slowest}")
    run_seconds = (report.get("timing") or {}).get("run_seconds")
    if run_seconds is not None:
        parallel = report.get("parallel") or 1
        mode = f"up to {parallel} session-local cases at once" if parallel > 1 else "every case alone"
        print(f"timing: the cases took {run_seconds:.1f} s from the first to the last, {mode}")


def sessions_summary(check, problem):
    """The text output's line about the run's sessions after its last case (ofs-8d4), or '' when it started none."""
    if problem:
        return f"sessions: {problem}"
    if not check or not check.get("started"):
        return ""
    where = ("the app was not running after the last case, so it holds none of them" if check.get("app_running") is False
             else "status --json lists none of them after the last case")
    return f"sessions: the run started {check['started']} session(s), each ended with its case; {where}"


def print_text(report, provider_line="", notifications_line=""):
    if report["route"]:
        print(f"route: {report['route']} (each case's sessions pinned through the app's dev-input-route hook)")
    if provider_line:
        print(provider_line)
    if notifications_line:
        print(notifications_line)
    for result in report["results"]:
        mark = {PASSING: "PASS"}.get(result["status"], result["status"].upper())
        pins = result.get("route_pins")
        pinned = f"  [{len(pins)} session(s) pinned to {pins[0]['route']}]" if pins else ""
        took = f" ({result['seconds']:.1f} s)" if result["status"] not in STATUSES_NOT_RUN else ""
        print(f"{mark:<12} {result['suite']}/{result['id']}{took}" + (f"  {result['detail']}" if result["detail"] else "")
              + pinned + where_ran(result))
        if result.get("measurements"):
            print(f"             measurements: {json.dumps(result['measurements'], sort_keys=True)}")
        ended = result.get("sessions") or {}
        if ended.get("left"):
            print(f"             sessions: {ended['left']} of the case's {ended['started']} would not end: "
                  + "; ".join(ended.get("errors") or []))
        for finding in result["invariants"]:
            if finding["status"] != "ok":
                print(f"             invariant {finding['name']}: {finding['status']}: {finding['detail']}")
    for group in report.get("groups") or []:
        if group.get("rerun"):
            print(f"parallel group {group['id']} ({group['suite']}: {', '.join(group['cases'])}) ran again one case at a time "
                  f"({group['rerun']})")
    attempts = [r for r in report["results"] if "parallel_attempt" in r]
    if attempts:
        passed_alone = [f"{r['suite']}/{r['id']}" for r in attempts
                        if r["status"] == PASSING and r["parallel_attempt"].get("status") == "fail"]
        print(f"parallel: {len(attempts)} case(s) ran again alone; failed in their group and passed alone: "
              + (", ".join(passed_alone) if passed_alone else "none"))
    if report.get("spi_disable"):
        print(f"spi_disable={report['spi_disable']} (sent to the app by the cookie-quit case only, through --dev-spi-disable)")
    if report.get("cookie_quit_variants"):
        print(f"cookie_quit_variants={report['cookie_quit_variants']}")
    if report.get("provider_problem"):
        print(f"provider: {report['provider_problem']}")
    if report.get("notifications_problem"):
        print(f"notifications: {report['notifications_problem']}")
    if (report.get("pause_reset") or {}).get("changed"):
        print("pause: every session was paused at the start of the run; the runner resumed them (--dev-pause off)")
    sessions_line = sessions_summary(report.get("sessions_check"), report.get("sessions_problem"))
    if sessions_line:
        print(sessions_line)
    print_timing(report)
    print(report["summary"])
    if report.get("sound_requests") is not None:
        print(sound_requests.summary_line(report["sound_requests"]))
    for failure in report.get("sound_request_failures") or []:
        print(f"  - {failure}")
    print("OK" if report["ok"] else "FAILED")


# MARK: Main


def main(argv):
    arguments = parse_arguments(argv)
    suites_dir = Path(arguments.suites_dir)
    names = suite_names(suites_dir, arguments.suite)
    if not 1 <= arguments.parallel <= MAX_PARALLEL:
        print(f"e2e.zsh: --parallel takes 1 to {MAX_PARALLEL}, not {arguments.parallel}", file=sys.stderr)
        return 2
    durations = None
    if arguments.durations:
        try:
            durations = load_durations(arguments.durations)
        except ValueError as error:
            print(f"e2e.zsh: --durations: {error}", file=sys.stderr)
            return 2
    if arguments.record:
        problem = folder_problem(Path(arguments.record))
        if problem:
            print(f"e2e.zsh: --record: {problem}", file=sys.stderr)
            return 2
    run_start = time.time()  # the sound invariant's window opens before anything touches the helper or the app
    import mcp_relay_scenarios as scenarios  # imported late: it runs the bundle's helper at import

    activates = os.environ.get("OFFSTAGE_TEST_ACTIVATE") == "1"
    plays_silent_sound = os.environ.get("OFFSTAGE_TEST_SILENT_SOUND") == "1"
    only = None
    if arguments.only:
        only = {case_id.strip() for case_id in arguments.only.split(",") if case_id.strip()}
        known = {case_id for name in names for case_id in required_ids(suites_dir, name)}
        unknown = sorted(only - known)
        if unknown:
            print(f"e2e.zsh: --only names no required case: {', '.join(unknown)}", file=sys.stderr)
            return 2
    recorder = None
    if arguments.record:
        recorder = RunRecorder(arguments.record, scenarios.SCRATCH, arguments.suite, arguments.provider, arguments.route,
                               status=lambda: scenarios.status_report(windows=False),
                               app_running=lambda: invariants.app_pid(scenarios.LABEL) is not None,
                               identifiers=scenarios.IDENTIFIERS)
    session = Session(scenarios, arguments, activates, plays_silent_sound, recorder)
    results = []
    provider_problem = ""
    notifications_problem = ""
    sessions_check, sessions_problem = None, ""
    pause_reset = None
    suite_seconds, cases_started, cases_ended = {}, None, None
    try:
        problem = session.provider.start()
        if problem:
            print(f"e2e.zsh: --provider {arguments.provider}: {problem}", file=sys.stderr)
            if arguments.provider == "fixture":
                print("e2e.zsh: the fixture provider needs a dev-signed build of scripts/swiftpm.zsh build and scripts/bundle.zsh dev; "
                      "run a build without it with --provider 1password", file=sys.stderr)
            return 2
        problem = session.notifications.start()
        if problem:
            print(f"e2e.zsh: notifications: {problem}", file=sys.stderr)
            print("e2e.zsh: the runner turns the app's notifications off for every run through its dev-notifications hook, which "
                  "needs a dev-signed build of scripts/swiftpm.zsh build and scripts/bundle.zsh dev", file=sys.stderr)
            return 2
        pause_reset, problem = reset_pause(scenarios)
        if problem:
            print(f"e2e.zsh: {problem}", file=sys.stderr)
            return 2
        cases_started = time.monotonic()
        for name in names:
            required = set(required_ids(suites_dir, name))
            suite_started = time.monotonic()
            for result in run_suite(session, suites_dir, name, only, durations):
                result["required"] = result["id"] in required
                results.append(result)
            suite_seconds[name] = round(time.monotonic() - suite_started, 2)
        if session.groups:
            # A sound request in a parallel group's window names no case: such a group runs again one case at a time now,
            # while the app and the fixture server are still up, and the reading after the run judges those runs.
            first_group = min(group["window"][0] for group in session.groups)
            session.rerun_groups_for_sound(results, sound_requests.collect(first_group, pids=session.app_pids))
        cases_ended = time.monotonic()
    finally:
        # First, while the scratch folder the dev hooks run in is there: no session the run started may be left in the
        # person's menu (ofs-8d4). Each case's ended with it; any still listed fails the run, and is ended now.
        try:
            sessions_check, sessions_problem = session.check_sessions()
        except Exception as error:  # noqa: BLE001 - reported, and the run fails
            sessions_problem = f"checking the run's sessions raised {type(error).__name__}: {error}"
        if sessions_problem:
            print(f"e2e.zsh: sessions: {sessions_problem}", file=sys.stderr)
        # Each is put back on its own: a provider switch that raises must not leave the app's notifications off.
        try:
            provider_problem = session.provider.finish()
        except Exception as error:  # noqa: BLE001 - reported, and the run fails
            provider_problem = f"{type(error).__name__}: {error}"
        if provider_problem:
            print(f"e2e.zsh: could not put 1password back: {provider_problem}", file=sys.stderr)
        try:
            notifications_problem = session.notifications.finish()
        except Exception as error:  # noqa: BLE001 - reported, and the run fails
            notifications_problem = f"turning them back on raised {type(error).__name__}: {error}"
        if notifications_problem:
            print(f"e2e.zsh: notifications: {notifications_problem}", file=sys.stderr)
        session.close()
        if recorder:
            # The helpers' folders are copied before the scratch folder goes; run.json and report.json follow below.
            recorder.copy_helpers()
        shutil.rmtree(scenarios.SCRATCH, ignore_errors=True)
    sound_reading = sound_requests.collect(run_start, pids=session.app_pids)
    sound_failures = apply_sound_requests(results, sound_reading, session.groups)
    run_seconds = round(cases_ended - cases_started, 2) if cases_started is not None and cases_ended is not None else None
    report = summarize(results, arguments.suite, arguments, sound_reading, sound_failures, session.provider.events, provider_problem,
                       pause_reset, groups=session.groups, suite_seconds=suite_seconds, run_seconds=run_seconds,
                       notification_opt_out=session.notifications.events, notifications_problem=notifications_problem,
                       sessions_check=sessions_check, sessions_problem=sessions_problem)
    if recorder:
        recorder.finish(report, session.app_pids)
    if arguments.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print_text(report, session.provider.summary(), session.notifications.summary())
    if recorder:
        print(f"recorded the run in {arguments.record}; check it with harness/leaks.zsh {arguments.record}",
              file=sys.stderr if arguments.json else sys.stdout)
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
