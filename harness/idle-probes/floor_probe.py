"""Measures what the real Offstage host still holds after every session is closed (ofs-3jg.9).

    python3 -I harness/idle-probes/floor_probe.py --pages-file corpus-pages.json --out-dir DIR --reps 3

Per rep: quit the app, start two Claude sessions (their own helpers) with five corpus pages between
them, close every tab through the `tabs` tool, end every helper, then read the app's status
footprint ledger (per process: host, WebContent, GPU, Networking, the audio helper, anything else)
at close, +30 s, +2 min and +5 min after the helpers ended. Between samples every pid the ledger
has named is polled every 2 s, so a row says when each process exited. The app's own liveness is
checked through launchd before each status call: a `status` call would start an app that had exited
and hide the exit.

Writes DIR/floor.jsonl (one line per rep) and prints a summary. Needs the corpus server running
(harness/corpus/serve.zsh --start). Exit 3: a window of the app reached a display (run aborted).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts/e2e"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench-app"))  # host_probe

import host_probe as probe  # noqa: E402
import mcp_relay_scenarios as relay  # noqa: E402

SAMPLE_OFFSETS_SECONDS = (2, 30, 120, 300)
LAUNCHD_THROTTLE_SECONDS = 11
POLL_SECONDS = 2.0
EXIT_WINDOW_ON_DISPLAY = 3
TAB_LINE = re.compile(r"^([0-9a-f]{8}-[0-9a-f-]{27})", re.M)
WEBKIT_NAMES = ("com.apple.WebKit.", "SandboxHelper", "SetStoreUpdateService")


class WindowOnDisplay(Exception):
    """A window of the app was seen on a display; the run must stop."""


def agent_pid() -> int | None:
    """The pid launchd reports for the agent job, or None when the job has no process."""
    output = probe.run_text(["/bin/launchctl", "print", f"gui/{os.getuid()}/{relay.LABEL}"], 15)
    match = re.search(r"^\s*pid = (\d+)", output, re.M)
    return int(match.group(1)) if match else None


def is_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def system_webkit_processes() -> list[dict]:
    """Every process on the Mac whose name is a WebKit helper: shows a Networking process that stays
    alive for another app, which the app's ledger never counts. Only counts are stored."""
    rows = []
    for line in probe.run_text(["/bin/ps", "-axo", "pid=,ppid=,comm="], 10).splitlines():
        pid, parent, command = line.split(None, 2)
        if any(name in command for name in WEBKIT_NAMES):
            rows.append({"pid": int(pid), "ppid": int(parent), "name": Path(command).name})
    return rows


class FloorProbe:
    def __init__(self, pages: list[str]) -> None:
        self.pages = pages
        self.helpers: list[relay.Helper] = []
        self.windows = probe.WindowWatch()
        self.known: dict[int, dict] = {}  # pid -> {"name", "first_seen_s", "exited_s"}
        self.clock_zero = time.monotonic()
        self.errors: list[str] = []

    def elapsed(self) -> float:
        return round(time.monotonic() - self.clock_zero, 1)

    def check_windows(self) -> None:
        if self.windows.saw_window:
            raise WindowOnDisplay(json.dumps(self.windows.sightings[0]))

    # MARK: Polling

    def poll_exits(self) -> None:
        for pid, record in self.known.items():
            if record["exited_s"] is None and not is_alive(pid):
                record["exited_s"] = self.elapsed()

    def wait_until(self, deadline: float) -> None:
        while (remaining := deadline - time.monotonic()) > 0:
            self.check_windows()
            self.poll_exits()
            time.sleep(min(POLL_SECONDS, remaining))
        self.check_windows()
        self.poll_exits()

    # MARK: Sampling

    def sample(self, label: str) -> dict:
        """The app's footprint ledger, or a row saying the app is gone (never starts the app)."""
        pid = agent_pid()
        row = {"label": label, "t_s": self.elapsed(), "appPid": pid}
        status = probe.read_status() if pid else None
        if status is None:
            row["appAlive"] = False
            return row
        everyone = system_webkit_processes()
        ledger = status["app"]["footprint"]
        row.update(appAlive=True, hostMB=ledger["host_mb"], totalMB=ledger["total_footprint_mb"],
                   sessions=len(status["sessions"]), counters=status["app"]["counters"],
                   processes=[{"pid": p["pid"], "name": p["name"], "mb": p["footprint_mb"]}
                              for p in ledger["responsible_processes"]])
        owned = {process["pid"] for process in row["processes"]}
        row["systemWebkit"] = {"total": len(everyone), "networking": sum("Networking" in p["name"] for p in everyone),
                               "ownedByOffstageLedger": len(owned & {p["pid"] for p in everyone})}
        for process in row["processes"]:
            self.known.setdefault(process["pid"], {"name": process["name"], "first_seen_s": self.elapsed(), "exited_s": None})
        return row

    # MARK: The scenario

    def call(self, helper: relay.Helper, tool: str, arguments: dict) -> str:
        reply = helper.call(tool, arguments, timeout=60)
        result = (reply or {}).get("result")
        text = result["content"][0]["text"] if result and result.get("content") else ""
        if result is None or result.get("isError"):
            self.errors.append(f"{tool} {arguments}: {text[:200] or 'no reply'}")
        self.check_windows()
        return text

    def open_pages(self) -> None:
        for page_slice in (self.pages[:3], self.pages[3:]):
            helper = relay.Helper()
            self.helpers.append(helper)
            if helper.handshake() is None:
                raise SystemExit("floor_probe: initialize was not answered")
            for page_index, url in enumerate(page_slice):
                if page_index == 0:
                    self.call(helper, "navigate", {"url": url})
                else:
                    self.call(helper, "tabs", {"action": "new", "url": url})
                self.wait_until(time.monotonic() + 1)

    def close_every_tab(self) -> int:
        closed = 0
        for helper in self.helpers:
            for tab in TAB_LINE.findall(self.call(helper, "tabs", {"action": "list"})):
                self.call(helper, "tabs", {"action": "close", "tab": tab})
                closed += 1
        return closed

    def run_rep(self, rep: int) -> dict:
        if not probe.quit_app():
            raise SystemExit("floor_probe: the app did not quit within 30 s")
        time.sleep(LAUNCHD_THROTTLE_SECONDS)
        self.clock_zero = time.monotonic()
        self.known = {}
        self.open_pages()
        self.wait_until(time.monotonic() + 4)
        samples = [self.sample("open")]
        closed = self.close_every_tab()
        self.wait_until(time.monotonic() + 2)
        samples.append(self.sample("tabs_closed"))
        for helper in self.helpers:
            helper.stop()
        self.helpers = []
        ended = time.monotonic()
        for offset in SAMPLE_OFFSETS_SECONDS:
            self.wait_until(ended + offset)
            samples.append(self.sample(f"helpers_ended+{offset}s"))
        return {"rep": rep, "tabsClosed": closed, "samples": samples, "processes": self.known,
                "helpersEndedAt_s": round(ended - self.clock_zero, 1), "errors": self.errors}

    def close(self) -> None:
        for helper in self.helpers:
            helper.stop()
        self.windows.stop()


def parse_arguments(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--pages-file", required=True)
    parser.add_argument("--out-dir", required=True)
    parser.add_argument("--reps", type=int, default=3)
    parser.add_argument("--first-rep", type=int, default=1, help="number of the first rep, to append to an earlier run")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    arguments = parse_arguments(argv)
    pages = json.loads(Path(arguments.pages_file).read_text())
    if len(pages) != 5:
        print("floor_probe: --pages-file must hold 5 URLs", file=sys.stderr)
        return 2
    out_dir = Path(arguments.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    floor = FloorProbe(pages)
    try:
        for rep in range(arguments.first_rep, arguments.first_rep + arguments.reps):
            row = floor.run_rep(rep)
            row.update(engine="app", loadAverage=probe.load_average(), pages=pages)
            with open(out_dir / "floor.jsonl", "a") as output:
                output.write(json.dumps(row, sort_keys=True) + "\n")
            print(f"rep {rep}: " + " | ".join(f"{s['label']} {s.get('totalMB', 'app gone')}" for s in row["samples"]), flush=True)
    except WindowOnDisplay as seen:
        print(f"floor_probe: ABORT, an Offstage window is on a display: {seen}", file=sys.stderr)
        return EXIT_WINDOW_ON_DISPLAY
    finally:
        floor.close()
        probe.quit_app()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
