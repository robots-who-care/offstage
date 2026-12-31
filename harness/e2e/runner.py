"""harness/e2e.zsh's runner: runs suite cases through the real offstage-mcp helper and checks the
invisibility invariants around each one (ofs-faf.15). See harness/e2e.zsh for usage and exit codes."""

import argparse
import importlib.util
import json
import os
import shutil
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "scripts/e2e"))
sys.path.insert(0, str(ROOT / "harness/lib/python"))

import invariants  # noqa: E402
import sound_requests  # noqa: E402
from context import CaseFailure, CaseSkipped, Context  # noqa: E402
from provider import ProviderSwitch  # noqa: E402
from record import RunRecorder, folder_problem  # noqa: E402

PASSING = "pass"
STATUSES_NOT_RUN = ("unimplemented", "missing")


def parse_arguments(argv):
    parser = argparse.ArgumentParser(prog="e2e.zsh", description="Run e2e suites through the real offstage-mcp helper.")
    parser.add_argument("--suite", required=True, help="a suite name, or 'all'")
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
    available = sorted(path.stem for path in suites_dir.glob("*.required"))
    if requested == "all":
        return available
    if requested not in available:
        print(f"e2e.zsh: no suite '{requested}' (have: {', '.join(available)})", file=sys.stderr)
        raise SystemExit(2)
    return [requested]


def required_ids(suites_dir: Path, name: str):
    lines = (suites_dir / f"{name}.required").read_text().splitlines()
    return [line.strip() for line in lines if line.strip() and not line.lstrip().startswith("#")]


def load_cases(suites_dir: Path, name: str):
    """The suite's case functions by id, or None when the suite has no scenario file yet."""
    path = suites_dir / f"{name}.py"
    if not path.exists():
        return None
    spec = importlib.util.spec_from_file_location(f"offstage_suite_{name}", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return dict(module.CASES)


# MARK: Running one case


class Session:
    """What every case in a run shares: the helper binary, the window sampler and the options."""

    def __init__(self, scenarios, arguments, activates_for_test, plays_silent_sound=False, recorder=None):
        self.scenarios = scenarios
        self.arguments = arguments
        self.recorder = recorder  # --record (record.py): told when each case ends, before its helpers stop
        self.helper_binary = scenarios.HELPER
        self.activates_for_test = activates_for_test
        self.plays_silent_sound = plays_silent_sound
        self.silent_sound_played = False  # set by execute() for the case running
        self.sampler = invariants.WindowSampler(find_probe())
        # For the sound invariant: the app's launchd pids seen around each case (it also matches by name).
        self.agent_label = invariants.run_helper_command(self.helper_binary, "--identifiers").get("launchAgentLabel", "")
        self.app_pids = set()
        # The run's credential provider (ofs-57v.3): switched at the start, again after the app restarts, back at the end.
        self.provider = ProviderSwitch(arguments.provider, select=lambda name: scenarios.dev_credential_provider(name),
                                       status=lambda: scenarios.status_report(windows=False),
                                       pid=lambda: invariants.app_pid(self.agent_label))

    def note_app_pid(self):
        pid = invariants.app_pid(self.agent_label)
        if pid:
            self.app_pids.add(pid)

    def run_case(self, suite, case_id, function):
        window_start = time.time()
        before = invariants.read_counters(self.helper_binary)
        self.note_app_pid()
        segments = invariants.CounterSegments(before, invariants.app_pid(self.agent_label))
        context = Context(self.scenarios, route=self.arguments.route, provider=self.arguments.provider,
                          on_app_will_quit=lambda: self.announce_quit(segments), ensure_provider=self.provider.before_case)
        self.sampler.wait_for_first_sample()
        mark = self.sampler.mark()
        started = time.monotonic()
        self.silent_sound_played = False
        status, detail = self.execute(context, function)
        if self.recorder:
            self.recorder.case_ending([helper.session for helper in context.helpers])
        context.close()
        time.sleep(invariants.SETTLE_SECONDS)
        # The app may be down (a case that quit it): reading the counters would start it, so only a running app is read.
        pid_after = invariants.app_pid(self.agent_label)
        segments.finish(invariants.read_counters(self.helper_binary) if pid_after else None, pid_after)
        self.note_app_pid()
        self.app_pids |= segments.pids
        delta, problem = segments.result()
        findings = invariants.evaluate_delta(delta, problem, self.sampler.since(mark), own_pids=frozenset(self.app_pids))
        if any(finding.status == "violated" for finding in findings) and status == PASSING:
            status, detail = "fail", "; ".join(f.detail for f in findings if f.status == "violated")
        result = {"suite": suite, "id": case_id, "status": status, "detail": detail,
                  "seconds": round(time.monotonic() - started, 2), "invariants": [f.as_dict() for f in findings],
                  "window": [round(window_start, 3), round(time.time(), 3)]}
        if self.plays_silent_sound:
            result["silent_sound_played"] = self.silent_sound_played
        if self.arguments.route:
            result["route_pins"] = context.route_pins
        if context.measurements:
            result["measurements"] = context.measurements
        if self.recorder:
            self.recorder.case_done(result)
        return result

    def announce_quit(self, segments):
        """The case is about to quit the app: read its counters now, from the process about to end. Reads nothing when
        the app is not running (a `--counters` call would start it)."""
        pid = invariants.app_pid(self.agent_label)
        if pid is None:
            return
        segments.announce_quit(invariants.read_counters(self.helper_binary), pid)
        self.app_pids.add(pid)

    def execute(self, context, function):
        problem = self.provider.before_case()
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
            self.silent_sound_played = True  # apply_sound_requests then requires its request in this case's window
        try:
            function(context)
            return PASSING, ""
        except CaseSkipped as skipped:
            return "skipped", str(skipped)
        except CaseFailure as failure:
            return "fail", str(failure)
        except Exception as error:  # a crashing case is a failed case, not a crashed run
            return "fail", f"{type(error).__name__}: {error}"

    def close(self):
        self.sampler.stop()


def find_probe() -> Path:
    probe = ROOT / "build/harness/e2e-probe"
    if not probe.exists():
        raise SystemExit("e2e.zsh: build/harness/e2e-probe is missing; run harness/e2e.zsh, not the runner directly")
    return probe


# MARK: Suites to results


def run_suite(session, suites_dir: Path, name: str, only=None):
    required = required_ids(suites_dir, name)
    cases = load_cases(suites_dir, name)
    results = []
    for case_id in required:
        if only is not None and case_id not in only:
            continue
        if cases is None:
            results.append(not_run(name, case_id, "unimplemented", "the suite has no scenario file yet"))
        elif case_id not in cases:
            results.append(not_run(name, case_id, "missing", "listed in the .required file, but the scenario file has no such case"))
        elif cases[case_id] is None:
            results.append(not_run(name, case_id, "unimplemented", "the scenario file lists the case without a function yet"))
        else:
            results.append(session.run_case(name, case_id, cases[case_id]))
    for case_id, function in (cases or {}).items():
        if case_id not in required and only is None and function is not None:
            results.append(session.run_case(name, case_id, function))
    return results


def not_run(suite, case_id, status, detail):
    return {"suite": suite, "id": case_id, "status": status, "detail": detail, "seconds": 0, "invariants": []}


# MARK: The sound invariant (ofs-285.15)


def apply_sound_requests(results, reading):
    """Fails each case in whose window an Offstage process asked the sound server for a sound, with a violated
    `no-sound-request` finding naming the request; returns the run-level failures (requests outside every case's
    window, or an unreadable log). A case in which the app played its silent sound (OFFSTAGE_TEST_SILENT_SOUND=1) and
    whose window holds no such request fails too, with a violated `silent-sound-logged` finding: the demonstration
    showed nothing there."""
    if not isinstance(reading, dict) or reading.get("error"):
        return sound_requests.failures(reading)
    outside = []
    for request in reading.get("offstage", []):
        line = sound_requests.Request(**request).describe()
        owner = next((r for r in results if r.get("window") and r["window"][0] <= request["epoch"] <= r["window"][1]), None)
        if owner is None:
            outside.append(f"sound-server request from an Offstage process between cases: {line}")
            continue
        fail_case(owner, "no-sound-request", f"sound-server request from an Offstage process: {line}")
    for result in results:
        if result.get("silent_sound_played") and not any(f["name"] == "no-sound-request" for f in result["invariants"]):
            fail_case(result, "silent-sound-logged", sound_requests.silent_sound_unseen("in this case's window"))
    return outside


def fail_case(result, name, detail):
    """Adds a violated finding to a case's result and fails the case if it had passed."""
    result["invariants"].append({"name": name, "status": "violated", "detail": detail})
    if result["status"] == PASSING:
        result["status"], result["detail"] = "fail", detail


# MARK: Report


def reset_pause(scenarios):
    """Turns off the pause of every session (ofs-ml8.13) at the start of a run: the app stores it in settings.json, so a
    pause left by an earlier, killed run, or set from the status menu, would refuse every action. Returns the app's answer
    to `--dev-pause off` and a problem, empty unless the app stays paused (a build without dev hooks cannot be resumed by
    the runner: the person chooses Resume All Sessions)."""
    answer = scenarios.dev_pause("off")
    if "error" not in answer:
        return answer, "" if answer.get("paused") is False else f"--dev-pause off left the app paused: {answer}"
    report = scenarios.status_report(windows=False) or {}
    pause = (report.get("app") or {}).get("pause") or {}
    if pause.get("paused") is True:
        return answer, ("every session is paused in the app (Pause All Sessions) and the runner cannot resume it "
                        f"({answer['error']}); choose Resume All Sessions in Offstage's menu, then run again")
    return answer, ""


def summarize(results, requested_suite, arguments, sound_reading=None, sound_failures=(), provider_switches=(),
              provider_problem="", pause_reset=None):
    ran = [r for r in results if r["status"] not in STATUSES_NOT_RUN]
    findings = [f for r in results for f in r["invariants"]]
    required_total = sum(1 for r in results if r["required"])
    counts = {status: sum(1 for r in results if r["status"] == status)
              for status in (PASSING, "fail", "skipped", "unimplemented", "missing")}
    unattributed = sum(1 for f in findings if f["status"] == "violated")
    attributed = sum(1 for f in findings if f["status"] == "attributed")
    logged = sum(1 for f in findings if f["status"] == "logged")
    ok = all(r["status"] == PASSING for r in results) and unattributed == 0 and not sound_failures and not provider_problem
    line = (f"cases={len(ran)} required={required_total} skipped={counts['skipped']} passed={counts[PASSING]} "
            f"failed={counts['fail']} unimplemented={counts['unimplemented']} missing={counts['missing']} "
            f"invariants_unattributed={unattributed} invariants_attributed={attributed} invariants_logged={logged}")
    return {"suite": requested_suite, "route": arguments.route, "provider": arguments.provider, "ok": ok,
            # Every switch of the app's credential provider and the app's answer (ofs-57v.3), and a failure to put 1password
            # back at the end, which fails the run: the app would otherwise stay on fixture data.
            "provider_switches": list(provider_switches), "provider_problem": provider_problem,
            # The app's answer to the pause reset at the start of the run (ofs-ml8.13; `reset_pause`).
            "pause_reset": pause_reset,
            # Read by the persistence suite's cookie-quit alone, which stubs those symbols in the app that writes the
            # cookie (harness/suites/persistence.py); named here so a red demonstration run is labeled.
            "spi_disable": os.environ.get("OFFSTAGE_SPI_DISABLE", ""),
            "cookie_quit_variants": os.environ.get("OFFSTAGE_COOKIE_QUIT_VARIANTS", ""),
            "summary": line, "cases": len(ran), "required": required_total, "skipped": counts["skipped"],
            "counts": counts, "invariants": {"unattributed": unattributed, "attributed": attributed, "logged": logged}, "results": results,
            "sound_requests": sound_reading, "sound_request_failures": list(sound_failures)}


def print_text(report, provider_line=""):
    if report["route"]:
        print(f"route: {report['route']} (each case's sessions pinned through the app's dev-input-route hook)")
    if provider_line:
        print(provider_line)
    for result in report["results"]:
        mark = {PASSING: "PASS"}.get(result["status"], result["status"].upper())
        pins = result.get("route_pins")
        pinned = f"  [{len(pins)} session(s) pinned to {pins[0]['route']}]" if pins else ""
        print(f"{mark:<12} {result['suite']}/{result['id']}" + (f"  {result['detail']}" if result["detail"] else "") + pinned)
        if result.get("measurements"):
            print(f"             measurements: {json.dumps(result['measurements'], sort_keys=True)}")
        for finding in result["invariants"]:
            if finding["status"] != "ok":
                print(f"             invariant {finding['name']}: {finding['status']}: {finding['detail']}")
    if report.get("spi_disable"):
        print(f"spi_disable={report['spi_disable']} (sent to the app by the cookie-quit case only, through --dev-spi-disable)")
    if report.get("cookie_quit_variants"):
        print(f"cookie_quit_variants={report['cookie_quit_variants']}")
    if report.get("provider_problem"):
        print(f"provider: {report['provider_problem']}")
    if (report.get("pause_reset") or {}).get("changed"):
        print("pause: every session was paused at the start of the run; the runner resumed them (--dev-pause off)")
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
    pause_reset = None
    try:
        problem = session.provider.start()
        if problem:
            print(f"e2e.zsh: --provider {arguments.provider}: {problem}", file=sys.stderr)
            if arguments.provider == "fixture":
                print("e2e.zsh: the fixture provider needs a dev-signed build of scripts/swiftpm.zsh build and scripts/bundle.zsh dev; "
                      "run a build without it with --provider 1password", file=sys.stderr)
            return 2
        pause_reset, problem = reset_pause(scenarios)
        if problem:
            print(f"e2e.zsh: {problem}", file=sys.stderr)
            return 2
        for name in names:
            required = set(required_ids(suites_dir, name))
            for result in run_suite(session, suites_dir, name, only):
                result["required"] = result["id"] in required
                results.append(result)
    finally:
        provider_problem = session.provider.finish()
        if provider_problem:
            print(f"e2e.zsh: could not put 1password back: {provider_problem}", file=sys.stderr)
        session.close()
        if recorder:
            # The helpers' folders are copied before the scratch folder goes; run.json and report.json follow below.
            recorder.copy_helpers()
        shutil.rmtree(scenarios.SCRATCH, ignore_errors=True)
    sound_reading = sound_requests.collect(run_start, pids=session.app_pids)
    sound_failures = apply_sound_requests(results, sound_reading)
    report = summarize(results, arguments.suite, arguments, sound_reading, sound_failures, session.provider.events, provider_problem,
                       pause_reset)
    if recorder:
        recorder.finish(report, session.app_pids)
    if arguments.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print_text(report, session.provider.summary())
    if recorder:
        print(f"recorded the run in {arguments.record}; check it with harness/leaks.zsh {arguments.record}",
              file=sys.stderr if arguments.json else sys.stdout)
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
