"""harness/reliability.zsh's runner: crash, contention, lock and sleep (ofs-285.3). See harness/reliability.zsh for usage.

Exit 0 when every case passed, 1 when one failed, 2 for usage or a setup the run cannot start from (no dev-signed app, the
pause or the notification opt-out not confirmed, no window probe). Nothing here orders a window in, activates the app or
posts an event."""

import argparse
import json
import os
import select
import shlex
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
for extra in (HERE, ROOT / "scripts/e2e", ROOT / "harness/e2e", ROOT / "harness/lib/python"):
    sys.path.insert(0, str(extra))

import attended  # noqa: E402
import criteria  # noqa: E402
from sessions import end_sessions, run_check  # noqa: E402

MODES = ("lock", "sleep")
RESULTS = ROOT / "harness/results/reliability"
PROBE = ROOT / "build/harness/e2e-probe"


def parse_arguments(argv):
    parser = argparse.ArgumentParser(prog="reliability.zsh", description="Crash, contention, lock and sleep reliability checks.")
    parser.add_argument("--auto", action="store_true", help="the SIGKILL case (3 sessions) and the contention case")
    parser.add_argument("--attended", metavar="lock,sleep", help="the person's lock and sleep checks: lock, sleep or lock,sleep")
    parser.add_argument("--calls", type=int, default=criteria.B_CALLS, help="session B's read-text calls (default 50; the exit needs 50)")
    parser.add_argument("--reconnect-bound", type=float, default=criteria.RECONNECT_BOUND_S, metavar="SECONDS",
                        help="the time from the SIGKILL to each helper's first answered call")
    parser.add_argument("--only", choices=["sigkill", "contention"], help="with --auto, run just this case")
    parser.add_argument("--results-dir", default=str(RESULTS), help="where the results JSON goes")
    parser.add_argument("--recorder", metavar="COMMAND",
                        help="after each attended check, run COMMAND reliability-<mode> --result pass|fail --note <note>")
    parser.add_argument("--json", action="store_true", help="print the results document instead of text")
    arguments = parser.parse_args(argv)
    if not arguments.auto and not arguments.attended:
        parser.error("give --auto, --attended lock,sleep, or both")
    arguments.modes = []
    if arguments.attended:
        arguments.modes = [part.strip() for part in arguments.attended.split(",") if part.strip()]
        unknown = [mode for mode in arguments.modes if mode not in MODES]
        if unknown or not arguments.modes:
            parser.error(f"--attended takes lock, sleep or lock,sleep (got {arguments.attended!r})")
    return arguments


def utc_stamp(now=None):
    return (now or datetime.now(timezone.utc)).strftime("%Y%m%dT%H%M%SZ")


def case_record(name, seconds, facts, checks):
    return {"name": name, "seconds": round(seconds, 1), "facts": facts, "checks": checks}


def error_case(name, seconds, error):
    """A case that raised: one failed check naming the error, so the report still has it."""
    return case_record(name, seconds, {"error": str(error)}, [criteria.check(f"{name} ran to its end", False, str(error))])


def covers_exit(arguments, bundle_behind=""):
    """Which halves of the exit the run's results can stand for: the automatic one needs both cases, 50 calls, a bound no
    looser than 20 s and a bundle no older than the product's sources (`bundle_behind` names a newer file: the result's
    git_sha would claim a change the app lacks); the attended one, judged by age alone, needs both the lock and the sleep."""
    return {"auto": bool(arguments.auto and arguments.only is None and arguments.calls == criteria.B_CALLS
                         and arguments.reconnect_bound <= criteria.RECONNECT_BOUND_S and not bundle_behind),
            "attended": set(arguments.modes) == set(MODES)}


class CaseSessions:
    """Ends each case's sessions when the case ends, as the e2e runner's ledger does (harness/e2e/sessions.py). A helper that
    stops only detaches its session, so a session left would stay in the person's menu. While the app is down nothing is
    sent (asking would start it) and the sessions are deferred: a quit writes their records and the next launch brings them
    back, so they are ended once the app runs again, and after the last case by starting it (`check`). `end(session)`,
    `listed()` and `running()` are the app, as `end_sessions` takes them."""

    def __init__(self, end, listed, running):
        self.end, self.listed, self.running = end, listed, running
        self.deferred = []
        self.finished = set()  # ended, or ended by the app itself: not sent again
        self.outcomes = []

    def mark_ended(self, session):
        self.finished.add(session)

    def end_case(self, sessions):
        """Ends `sessions` (the deferred ones first, if the app runs). Returns `end_sessions`' outcome."""
        self.end_deferred()
        return self._end([session for session in dict.fromkeys(sessions) if session not in self.finished], self.running)

    def end_deferred(self, starting_the_app=False):
        """Ends the deferred sessions while the app runs, or, with `starting_the_app`, whether it runs or not."""
        carried, self.deferred = self.deferred, []
        if carried:
            self._end(carried, (lambda: True) if starting_the_app else self.running)

    def check(self, started):
        """After the last case: the deferred sessions are ended, starting the app if it must, then `run_check` over every
        session the run started. Returns (the check, the problem: '' when it passed)."""
        self.end_deferred(starting_the_app=True)
        return run_check(started, self.listed, self.end, self.running)

    def _end(self, sessions, running):
        outcome = end_sessions(sessions, self.end, self.listed, running)
        if sessions:
            self.outcomes.append(outcome)
        self.deferred.extend(outcome["deferred"])
        if not outcome["deferred"] and not outcome["left"]:
            self.finished.update(sessions)  # each ended, or gone already
        return outcome


def run_one_case(name, function, judge, run, keeper, notifications, watch, cases):
    """Runs one case and appends its record to `cases`: the notification opt-out first, then `function(run)` for the facts
    and `judge(facts)` for the checks. A case that raised is a failed case; a window on a display raises `auto.RunAborted`
    again after its record, so the run stops. The case's sessions are ended when it ends, whatever happened."""
    import auto

    started, first = time.monotonic(), len(run.sessions)
    try:
        bad = notifications.before_case()
        if bad:
            raise RuntimeError(bad)
        facts = function(run)
        checks = judge(facts)
    except auto.RunAborted:
        cases.append(case_record(name, time.monotonic() - started, {"window": watch.seen},
                                 [criteria.check("no Offstage window on a display", False, f"run aborted: {watch.seen}")]))
        raise
    except Exception as error:  # noqa: BLE001 - a case that raised is a failed case in the report
        cases.append(error_case(name, time.monotonic() - started, f"{type(error).__name__}: {error}"))
        return cases[-1]
    finally:
        run.stop_helpers()
        keeper.end_case(run.sessions[first:])
    cases.append(case_record(name, time.monotonic() - started, facts, checks))
    return cases[-1]


def window_seen(samples):
    """The first sample with an Offstage window on a display, or None."""
    return next((sample for sample in samples if sample.get("windows")), None)


class Watch:
    """Aborts the run the moment a window of the app is on a display: a thread reads the sampler twice a second."""

    def __init__(self, sampler, abort):
        self.sampler, self.abort, self.stopped = sampler, abort, threading.Event()
        self.seen = None
        self.thread = threading.Thread(target=self._run, daemon=True)

    def start(self):
        self.thread.start()

    def _run(self):
        checked = 0
        while not self.stopped.wait(0.5):
            # The mark first: every sample before it is in what `since` returns now, and the ones after it are read again
            # on the next turn, so none is skipped.
            upto = self.sampler.mark()
            fresh = self.sampler.since(checked)
            checked = upto
            hit = window_seen(fresh)
            if hit is not None:
                self.seen = hit
                self.abort.set()
                return

    def stop(self):
        self.stopped.set()


def build_probe():
    """Builds the window probe when its source is newer, as harness/e2e.zsh does."""
    source = ROOT / "harness/lib/swift/E2EProbe.swift"
    if not PROBE.exists() or source.stat().st_mtime > PROBE.stat().st_mtime:
        PROBE.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["nice", "-n", "15", "swiftc", "-O", str(source), "-o", str(PROBE)], check=True, timeout=300)


def write_document(directory, name, document):
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / name
    path.write_text(json.dumps(document, indent=2, sort_keys=True) + "\n")
    return path


def print_summary(document, path):
    for case in document["cases"]:
        print(f"{'PASS' if case['pass'] else 'FAIL'}  {case['name']} ({case['seconds']} s)")
        for item in case["checks"]:
            if not item["pass"]:
                print(f"      failed: {item['name']}: {item['detail']}")
    sound = document.get("sound_requests")
    if sound is not None:
        import sound_requests
        print(sound_requests.summary_line(sound))
    covers, asked = document.get("covers_exit") or {}, document.get("asked") or {}
    partial = [half for half in ("auto", "attended") if asked.get(half) and not covers.get(half)]
    if partial:
        print(f"reliability: a partial run ({', '.join(partial)}): its results do not stand for the exit's criteria")
    if document.get("bundle_behind") and asked.get("auto"):
        print(f"reliability: the bundle is older than the product's sources ({document['bundle_behind']}); "
              "run scripts/bundle.zsh dev, then this again")
    print(f"reliability: {'pass' if document['pass'] else 'FAIL'}; results {path}")


def main(argv=None):
    arguments = parse_arguments(argv if argv is not None else sys.argv[1:])
    import auto
    import invariants
    import mcp_relay_scenarios as scenarios
    import sound_requests
    from notifications import NotificationOptOut
    from runner import reset_pause
    from sessions import listed_in

    if not PROBE.exists():
        print("reliability.zsh: build/harness/e2e-probe is missing; run harness/reliability.zsh, not the runner directly", file=sys.stderr)
        return 2
    label = scenarios.LABEL
    run_start, started_at = time.time(), datetime.now(timezone.utc).isoformat()
    abort = threading.Event()
    sampler = invariants.WindowSampler(PROBE)
    sampler.wait_for_first_sample()
    watch = Watch(sampler, abort)
    watch.start()
    keeper = CaseSessions(end=lambda session: scenarios.dev_session_hook(session, "--dev-end-session"),
                          listed=lambda: listed_in(scenarios.status_report(windows=False)),
                          running=lambda: invariants.app_pid(label) is not None)
    notifications = NotificationOptOut(send=lambda state: scenarios.dev_notifications(state), pid=lambda: invariants.app_pid(label))
    run = auto.Run(scenarios, invariants, sampler, label, abort, keeper=keeper, notifications=notifications)
    cases = []
    try:
        _, problem = reset_pause(scenarios)
        problem = problem or notifications.start()
        if problem:
            print(f"reliability.zsh: {problem}", file=sys.stderr)
            return 2
        plan = []
        if arguments.auto:
            # Contention first: the SIGKILL case ends with the app quitting to delete its store.
            if arguments.only in (None, "contention"):
                plan.append(("contention", lambda r: auto.contention_case(r, arguments.calls),
                             lambda facts: criteria.judge_contention(facts, arguments.calls)))
            if arguments.only in (None, "sigkill"):
                plan.append(("sigkill", lambda r: auto.sigkill_case(r, reconnect_bound_s=arguments.reconnect_bound),
                             lambda facts: criteria.judge_sigkill(facts, arguments.reconnect_bound)))
        for mode in arguments.modes:
            plan.append((f"attended-{mode}", lambda r, mode=mode: attended_facts(mode, r, scenarios, invariants, sampler),
                         lambda facts, mode=mode: criteria.judge_attended(mode, facts)))
        try:
            for name, function, judge in plan:
                record = run_one_case(name, function, judge, run, keeper, notifications, watch, cases)
                if name.startswith("attended-"):
                    record_attended(name.removeprefix("attended-"), record, arguments.recorder)
        except auto.RunAborted:
            pass  # the aborted case is in `cases`; nothing more runs
    finally:
        watch.stop()
        run.stop_helpers()
        sessions_check, sessions_problem = keeper.check(run.sessions)
        notification_problem = notifications.finish()
        sampler.stop()
    sound = sound_requests.collect(run_start, pids=run.app_pids)
    bundle_behind = os.environ.get("OFFSTAGE_RELIABILITY_BUNDLE_BEHIND", "")
    extra = {"stamp": utc_stamp(), "git_sha": os.environ.get("OFFSTAGE_RELIABILITY_GIT_SHA", ""), "bundle_behind": bundle_behind,
             "sessions_ended": keeper.outcomes, "sessions_check": sessions_check,
             "sessions_problem": sessions_problem, "notification_opt_out_problem": notification_problem, "sound_requests": sound,
             "covers_exit": covers_exit(arguments, bundle_behind), "asked": {"auto": bool(arguments.auto), "attended": bool(arguments.modes)},
             "thresholds": {"web_content_gone_s": criteria.WEB_CONTENT_GONE_S, "reconnect_bound_s": arguments.reconnect_bound,
                            "p95_ceiling_ms": criteria.P95_CEILING_MS, "p95_solo_ratio": criteria.P95_SOLO_RATIO,
                            "b_calls": arguments.calls}}
    run_level = [criteria.check("no sound-server request from an Offstage process", not sound_requests.failures(sound),
                                "; ".join(sound_requests.failures(sound))),
                 criteria.check("the run left none of its sessions", not sessions_problem, sessions_problem),
                 criteria.check("the app's notifications are back on", not notification_problem, notification_problem)]
    cases.append(case_record("run", 0, {}, run_level))
    document = criteria.build_report(cases, started_at, datetime.now(timezone.utc).isoformat(), extra)
    name = f"{extra['stamp']}{'-attended' if arguments.modes and not arguments.auto else ''}.json"
    path = write_document(arguments.results_dir, name, document)
    if arguments.json:
        print(json.dumps(document, indent=2, sort_keys=True))
    else:
        print_summary(document, path)
    return 0 if document["pass"] else 1


class AttendedError(Exception):
    """The attended flow could not run (no input from the person)."""


def attended_facts(mode, run, scenarios, invariants, sampler):
    """One attended check's facts: two sessions on fixture pages, the person's steps and the readings. Raises AttendedError
    when the flow could not run, and auto.RunAborted when a window of the app appears on a display."""
    import auto

    skeleton = scenarios.fixture_server()
    helpers = {}
    for index in range(2):
        helper = run.helper()
        helper.call("navigate", {"url": f"{skeleton.ORIGIN}/nav-target.html?client={index}"}, timeout=60)
        helpers[helper.session] = helper
    mark = sampler.mark()
    before = invariants.read_counters(scenarios.HELPER)

    def judged():
        after = invariants.read_counters(scenarios.HELPER)
        samples = sampler.since(mark)
        return [f.as_dict() for f in invariants.evaluate(before, after, samples, frozenset(run.app_pids | {invariants.app_pid(run.label)} - {None}))]

    def read(session):
        run.check_abort()
        reply = helpers[session].call("read", {"mode": "text"}, timeout=30)
        return bool(reply) and "result" in reply and not reply["result"].get("isError")

    def create_page():
        """A new session loads a loopback page (a new WebKit page and WebContent process) and is ended at once."""
        run.check_abort()
        try:
            helper = run.helper()
            raw = helper.call("navigate", {"url": f"{skeleton.ORIGIN}/nav-target.html?while-locked=1"}, timeout=60)
            helper.stop()
            ended = run.end_sessions([helper.session]) or {}
            created = auto.is_clean_answer(raw)  # skeleton.Reply reads a timeout as no tool error
            return {"created": created, "url": skeleton.Reply(raw).url, "error": "" if created else str(raw)[:160],
                    "ended": ended.get("ended") == 1}
        except Exception as error:  # noqa: BLE001 - reported as a page not made, which fails its check
            return {"created": False, "error": f"{type(error).__name__}: {error}"}

    def ask(prompt):
        try:
            return input(prompt)
        except EOFError:
            return None

    deps = attended.Deps(
        sessions=list(helpers), read=read,
        invariants=judged,
        ask=ask, line_ready=lambda: bool(select.select([sys.stdin], [], [], 0)[0]), say=print, sleep=time.sleep,
        wall=time.time, uptime=time.monotonic, shield=attended.read_shield, create_page=create_page)
    facts = attended.run_lock(deps) if mode == "lock" else attended.run_sleep(deps)
    if "error" in facts:
        raise AttendedError(facts["error"])
    return facts


def record_attended(mode, record, recorder, run_command=subprocess.run):
    """Hands an attended check's result to the recorder command, when one was given, as
    `<recorder> reliability-<mode> --result pass|fail --note <note>`; a case that raised is recorded as failed. The
    recorder's exit status goes into the case's facts, and a recorder that failed adds a failed check."""
    if not recorder:
        return
    checks = record["checks"]
    passed = criteria.case_passed(checks)
    facts = record["facts"]
    note = attended.note_for(mode, facts, checks) if "error" not in facts else f"{mode}: {facts['error']}"
    command = [*shlex.split(recorder), f"reliability-{mode}", "--result", "pass" if passed else "fail", "--note", note]
    try:
        status = run_command(command, check=False).returncode
    except OSError as error:
        status = f"{type(error).__name__}: {error}"
    facts["recorder"] = {"command": shlex.split(recorder)[0], "status": status}
    if status != 0:
        checks.append(criteria.check("the recorder took the result", False, f"{recorder!r} ended with {status}"))


if __name__ == "__main__":
    sys.exit(main())
