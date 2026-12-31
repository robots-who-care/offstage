"""Runs one scenario of the memory bench against the real Offstage host (ofs-faf.20).

    python3 -I harness/bench-app/bench_app.py --scenario five_idle --rep 1 --out native.jsonl \\
        --pages-file corpus-pages.json --blank-url http://blank.localhost:18770/__corpus/blank

Plays Claude Code's side of MCP through the real helper (scripts/e2e/mcp_relay_scenarios.py), so
the pages load in the app's own sessions, with the same dev signing and launch path as a user.
Scenarios copy spike 2's names, pages, pauses and step labels (harness/bench-native/Sources/
Scenarios.swift) and add `five_sessions` (5 sessions, 1 page each). The idle scenarios of ofs-3jg.1
(wake, restore, unload_floor, idle_windowless, idle_offscreen, five_idle_persistent and
three_ctx_persistent) are in idle_scenarios.py. Each scenario starts from a quit app, so the launch
is cold. One JSON line is appended to --out with engine "app", in the layout harness/check.zsh reads
for the native engines; unload_floor appends one per variant.

Exit 0: line written. Exit 3: a window of the app reached a display (the run is aborted, nothing
is written). Exit 2: usage, or the app could not be started or quit.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts/e2e"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import host_probe as probe  # noqa: E402
import latency  # noqa: E402
import mcp_relay_scenarios as relay  # noqa: E402
from idle_scenarios import UNLOAD_VARIANTS, IdleScenarios  # noqa: E402

SCENARIOS = ("cold", "cold_blank", "one", "five_idle", "three_ctx", "five_sessions",
             "wake", "restore", "unload_floor", "idle_windowless", "idle_offscreen", "five_idle_persistent",
             "three_ctx_persistent")
ROUTES = tuple(latency.ROUTE_REPLY_NAMES)
LAUNCHD_THROTTLE_SECONDS = 11  # launchd refuses to restart a job within 10 s of its last start
EXIT_WINDOW_ON_DISPLAY = 3


class WindowOnDisplay(Exception):
    """A window of the app was seen on a display; the run must stop."""


class AppBench(IdleScenarios):
    def __init__(self, pages: list[str], blank_url: str, idle_ms: int, audit_network: bool, trials: int = 20,
                 routes: tuple[str, ...] = latency.HIDDEN_ROUTES, dwell_s: int = latency.MIN_DWELL_SECONDS,
                 variant: str | None = None) -> None:
        self.pages = pages
        self.blank_url = blank_url
        self.idle_ms = idle_ms
        self.audit_network = audit_network
        self.trials = trials
        self.routes = routes
        self.dwell_s = dwell_s
        self.variant = variant
        self.stores: list[str] = []  # dev stores this run made; delete_stores removes them after a quit
        self.persistent_sessions = False  # every new session gets a dev store of its own
        self.helpers: list[relay.Helper] = []
        self.steps: list[dict] = []
        self.errors: list[str] = []
        self.extras: dict = {}
        self.last_status: dict | None = None
        self.last_launch_time = 0.0
        self.windows = probe.WindowWatch()

    # MARK: Waiting and measuring

    def pause(self, milliseconds: float) -> None:
        deadline = time.monotonic() + milliseconds / 1000
        while (remaining := deadline - time.monotonic()) > 0:
            self.check_windows()
            time.sleep(min(0.25, remaining))
        self.check_windows()

    def check_windows(self) -> None:
        if self.windows.saw_window:
            raise WindowOnDisplay(json.dumps(self.windows.sightings[0]))

    def status(self) -> dict:
        status = probe.read_status()
        if status is None:
            raise RuntimeError("the app did not answer status --json")
        self.last_status = status
        return status

    def measure(self, label: str, cpu_before_status: bool = False) -> dict:
        """One step. With `cpu_before_status` the CPU is read before the status request, so the
        request's own cost stays out of an idle CPU delta."""
        known_pids = probe.attributed_pids(self.last_status) if self.last_status else []
        kinds = probe.kind_by_pid(self.last_status) if self.last_status else {}
        early_cpu = probe.cpu_per_pid(known_pids) if cpu_before_status else None
        status = self.status()
        pids = probe.attributed_pids(status)
        per_pid = early_cpu if early_cpu is not None and set(pids) <= set(known_pids) else probe.cpu_per_pid(pids)
        step = probe.measurement(label, status, sum(per_pid.values()))
        step["cpuByKind"] = probe.cpu_by_kind(per_pid, {**kinds, **probe.kind_by_pid(status)})
        self.steps.append(step)
        return step

    def step(self, label: str, **options) -> dict:
        """spike 2's `step`: settle for two seconds, then measure."""
        self.pause(2000)
        return self.measure(label, **options)

    # MARK: The app and its sessions

    def restart_app(self) -> None:
        """Leaves the app quit and waits out launchd's restart throttle."""
        for helper in self.helpers:
            helper.stop()
        self.helpers = []
        if not probe.quit_app():
            raise SystemExit("bench_app: the app did not quit within 30 s")
        wait = self.last_launch_time + LAUNCHD_THROTTLE_SECONDS - time.monotonic()
        if wait > 0:
            time.sleep(wait)

    def start_session(self, store: str | None = None) -> relay.Helper:
        """A new Claude session: its own helper, project folder and store (a store that keeps nothing, unless `store`
        names a dev store or the scenario gives every session a new one)."""
        helper = relay.Helper()
        self.helpers.append(helper)
        if helper.handshake() is None:
            raise SystemExit("bench_app: initialize was not answered")
        if store is None and self.persistent_sessions:
            store = self.new_store()
        if store is not None:
            self.use_store(helper, store)
        return helper

    def start_app(self) -> None:
        started = time.monotonic()
        self.start_session()
        self.extras["coldStartToHandshakeMs"] = int((time.monotonic() - started) * 1000)
        self.last_launch_time = started
        status = self.status()
        self.extras["launchMs"] = status["app"].get("launch_ms")
        # The pause lives in settings.json, so it outlives the app: a paused app refuses every call and the rep measures
        # nothing (a person's pause mid-run on 2026-12-31). Stop at once and say how to resume.
        if (status["app"].get("pause") or {}).get("paused"):
            raise SystemExit("bench_app: every session is paused (Pause All Sessions); resume from the menu, then rerun")

    def call(self, helper: relay.Helper, tool: str, arguments: dict) -> float:
        """Calls a tool, records a failure in `errors`, returns the call's duration in ms."""
        return self.call_with_text(helper, tool, arguments)[0]

    def call_response(self, helper: relay.Helper, tool: str, arguments: dict) -> tuple[float, dict | None]:
        """Calls a tool and returns the call's duration in ms and the response; records nothing."""
        started = time.monotonic()
        response = helper.call(tool, arguments, timeout=60)
        elapsed = (time.monotonic() - started) * 1000
        self.check_windows()
        return elapsed, response

    def call_with_text(self, helper: relay.Helper, tool: str, arguments: dict) -> tuple[float, str]:
        """Like `call`, and also returns the reply's text ("" when there is none)."""
        elapsed, reply = self.call_response(helper, tool, arguments)
        result = (reply or {}).get("result")
        text = "\n".join(part.get("text", "") for part in (result or {}).get("content", []) if isinstance(part, dict))
        if result is None or result.get("isError"):
            self.errors.append(f"{tool} {arguments.get('url', '')}: {text[:200] if result else 'no reply'}")
        return elapsed, text

    @staticmethod
    def settled_ms(text: str) -> float | None:
        """The settle wait's own time from a reply's "settled in 640 ms" / "settled in 8.2 s" line (ofs-vhe.15)."""
        match = re.search(r"\bsettled in ([0-9]+(?:\.[0-9]+)?) (ms|s)\b", text)
        if not match:
            return None
        value = float(match.group(1))
        return value if match.group(2) == "ms" else value * 1000

    def open_page(self, helper: relay.Helper, url: str, first: bool) -> None:
        if first:
            self.call(helper, "navigate", {"url": url})
        else:
            self.call(helper, "tabs", {"action": "new", "url": url})

    # MARK: Scenarios

    def run(self, scenario: str) -> dict:
        self.restart_app()
        self.extras["loadStart"] = probe.load_average()
        self.start_app()
        self.pause(3000)
        getattr(self, f"scenario_{scenario}")()
        self.finish()
        self.delete_stores()
        return {"scenario": scenario, "errors": self.errors, "steps": self.steps, **self.extras}

    def scenario_cold(self) -> None:
        self.step("cold")

    def scenario_cold_blank(self) -> None:
        # The blank page is an empty page on the corpus server: navigate takes only http(s).
        # Since ofs-vhe.15 every navigate settles after its load (at least the 500 ms quiet window). The
        # budget is for the load, so the settle's own time, from the reply's settle line, is taken off and
        # kept beside it. A blank page that does not settle is a failure of the scenario.
        elapsed, text = self.call_with_text(self.helpers[0], "navigate", {"url": self.blank_url})
        settle = self.settled_ms(text)
        if settle is None:
            self.errors.append(f"navigate {self.blank_url}: no 'settled in' line in the reply")
            settle = 0.0
        self.extras["firstBlankPageMs"] = int(elapsed - settle)
        self.extras["firstBlankSettleMs"] = int(settle)
        self.step("cold_blank")

    def scenario_one(self) -> None:
        self.open_page(self.helpers[0], self.pages[0], first=True)
        self.step("1page")

    def scenario_five_idle(self) -> None:
        for index, url in enumerate(self.pages):
            self.open_page(self.helpers[0], url, first=index == 0)
            self.pause(1000)
        five_tabs = self.step("5tabs")
        if self.audit_network:
            audit = probe.external_connections(probe.attributed_pids(self.last_status))
            self.extras["externalConnections"] = audit["external"]
            self.extras["socketsSeen"] = audit["socketsSeen"]
        idle_start = self.measure("idle_start")
        self.pause(self.idle_ms)
        idle_end = self.measure("idle_end", cpu_before_status=True)
        self.extras["idleCpuSec"] = idle_end["cpuSec"] - idle_start["cpuSec"]
        self.extras["idleSecs"] = self.idle_ms // 1000
        self.extras["fiveTabsKinds"] = five_tabs["kinds"]

    def scenario_three_ctx(self) -> None:
        sessions = [self.helpers[0]] + [self.start_session() for _ in range(2)]
        for session_index, helper in enumerate(sessions):
            for page_index in range(2):
                self.open_page(helper, self.pages[(session_index + page_index * 2) % 5], first=page_index == 0)
                self.pause(500)
        self.step("3ctx_x2")
        for helper in sessions:
            helper.stop()
        self.helpers = []
        self.step("after_ctx_close")
        self.pause(8000)
        self.measure("after_ctx_close+8s")

    def scenario_five_sessions(self) -> None:
        sessions = [self.helpers[0]] + [self.start_session() for _ in range(4)]
        for url, helper in zip(self.pages, sessions):
            self.open_page(helper, url, first=True)
            self.pause(1000)
        self.step("5sessions")

    def finish(self) -> None:
        """spike 2's `finish`: measure, let go of everything, count what stays. Ending a helper
        detaches its session but does not close the session's pages (the host keeps them until
        its idle policy unloads them), so `leftover` here counts what the host still holds."""
        pre_close = self.measure("pre_close")
        self.extras["preCloseKinds"] = pre_close["kinds"]
        for helper in self.helpers:
            helper.stop()
        self.helpers = []
        self.pause(2500)
        after = self.measure("after_close_all")
        self.extras["leftover"] = after["n"] - 1
        self.extras["leftoverKinds"] = after["kinds"]
        self.extras["counters"] = self.last_status["app"]["counters"]
        self.extras["suppression"] = self.last_status["app"]["suppression"]
        self.extras["alertBeepsSuppressed"] = self.last_status["app"]["suppression"].get("alert_beeps", 0)
        self.extras["version"] = self.last_status["app"]["version"]
        self.extras["loadEnd"] = probe.load_average()

    def close(self) -> None:
        """Ends the helpers and the window watch, and deletes any dev store a failed run left (after a quit)."""
        for helper in self.helpers:
            helper.stop()
        self.helpers = []
        try:
            self.delete_stores()
        finally:
            self.windows.stop()
            shutil.rmtree(relay.SCRATCH, ignore_errors=True)


def parse_arguments(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--scenario", required=True, choices=SCENARIOS)
    parser.add_argument("--rep", type=int, required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--pages-file", required=True, help="JSON array of the five page URLs (the local corpus)")
    parser.add_argument("--blank-url", required=True)
    parser.add_argument("--idle-ms", type=int, default=120_000)
    parser.add_argument("--audit-network", action="store_true")
    parser.add_argument("--trials", type=int, default=20, help="wake: valid trials per route and page; restore: rounds")
    parser.add_argument("--routes", default=",".join(latency.HIDDEN_ROUTES),
                        help="wake: input routes, of " + ", ".join(ROUTES) + " (nsevent hosts its pages live)")
    parser.add_argument("--dwell-s", type=int, default=latency.MIN_DWELL_SECONDS,
                        help="wake: seconds a page must stay suspended (a live page: untouched) before a trial")
    arguments = parser.parse_args(argv)
    arguments.routes = tuple(route for route in arguments.routes.split(",") if route)
    if not arguments.routes or any(route not in ROUTES for route in arguments.routes):
        parser.error(f"--routes takes a list of {', '.join(ROUTES)}")
    if arguments.trials < 1 or arguments.dwell_s < 1:
        parser.error("--trials and --dwell-s must be positive")
    return arguments


def main(argv: list[str]) -> int:
    arguments = parse_arguments(argv)
    pages = json.loads(Path(arguments.pages_file).read_text())
    if len(pages) != 5:
        print("bench_app: --pages-file must hold 5 URLs", file=sys.stderr)
        return 2
    # unload_floor runs once per variant, each from its own cold start; every other scenario once.
    variants = UNLOAD_VARIANTS if arguments.scenario == "unload_floor" else (None,)
    for variant in variants:
        bench = AppBench(pages, arguments.blank_url, arguments.idle_ms, arguments.audit_network, trials=arguments.trials,
                         routes=arguments.routes, dwell_s=arguments.dwell_s, variant=variant)
        try:
            line = bench.run(arguments.scenario)
        except WindowOnDisplay as seen:
            print(f"bench_app: ABORT, an Offstage window is on a display: {seen}", file=sys.stderr)
            return EXIT_WINDOW_ON_DISPLAY
        finally:
            bench.close()
        line.update(engine="app", rep=arguments.rep, windowGuardCleanPolls=bench.windows.clean_samples,
                    pages=pages, load=line.get("loadEnd"))
        with open(arguments.out, "a") as output:
            output.write(json.dumps(line, sort_keys=True) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
