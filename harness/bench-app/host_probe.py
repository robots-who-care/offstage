"""Measures the real Offstage host for the app bench: status, per-process CPU and the window watch.

Everything here reads from outside the app (the helper's `status --json`, `ps`, the window
server probe), so the app is never asked to do more than a Claude Code user's own `status` call.
Footprints come from the app's own report, which sums `proc_pid_rusage` phys_footprint over the
host and every process macOS holds responsible to it (fpSource "rusage", never `footprint(1)`).
"""

from __future__ import annotations

import ctypes
import ctypes.util
import json
import os
import re
import subprocess
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUNDLE = Path(os.environ.get("OFFSTAGE_BUNDLE", ROOT / "build/Offstage.app"))
HELPER = BUNDLE / "Contents/MacOS/offstage-mcp"
APP_EXECUTABLE = str(BUNDLE / "Contents/MacOS/Offstage")
WINDOW_PROBE = ROOT / "build/harness/e2e-probe"

_LIBPROC = ctypes.CDLL(ctypes.util.find_library("proc"))

KIND_BY_PROCESS_NAME = {
    "com.apple.WebKit.WebContent": "WebContent",
    "com.apple.WebKit.Networking": "Networking",
    "com.apple.WebKit.GPU": "GPU",
}


def run_text(command: list[str], timeout: float) -> str:
    """Stdout of a command, or an empty string when it fails or runs out of time."""
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return ""
    return result.stdout if result.returncode == 0 else ""


def load_average() -> str:
    return run_text(["/usr/sbin/sysctl", "-n", "vm.loadavg"], 5).strip()


def executable_path(pid: int) -> str:
    """The full path of a process's executable (ps and launchd show a relative name)."""
    buffer = ctypes.create_string_buffer(4096)
    length = _LIBPROC.proc_pidpath(pid, buffer, len(buffer))
    return buffer.value.decode() if length > 0 else ""


def app_pid() -> int | None:
    """The pid of the running app from this bundle, or None. Never starts it."""
    for pid in run_text(["/usr/bin/pgrep", "-x", "Offstage"], 10).split():
        if executable_path(int(pid)) == APP_EXECUTABLE:
            return int(pid)
    return None


def quit_app(timeout: float = 30) -> bool:
    """Quits the app as the menubar does and waits for its process to go. True when it is gone."""
    if app_pid() is None:
        return True
    subprocess.run([str(HELPER), "--dev-quit"], capture_output=True, timeout=30)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if app_pid() is None:
            return True
        time.sleep(0.1)
    return False


def read_status(timeout: float = 45) -> dict | None:
    """`offstage-mcp status --json` as a dict, or None when the app did not answer."""
    text = run_text([str(HELPER), "status", "--json"], timeout)
    return json.loads(text) if text.strip() else None


def parse_cpu_time(text: str) -> float:
    """ps `time` output ([H:]M:SS.hh) in seconds."""
    seconds = 0.0
    for part in text.strip().split(":"):
        seconds = seconds * 60 + float(part)
    return seconds


def cpu_per_pid(pids: list[int]) -> dict[int, float]:
    """User plus system CPU seconds of each pid that still exists, from one ps call."""
    if not pids:
        return {}
    output = run_text(["/bin/ps", "-o", "pid=,time=", "-p", ",".join(map(str, pids))], 10)
    seconds = {}
    for line in output.splitlines():
        fields = line.split()
        if len(fields) == 2:
            seconds[int(fields[0])] = parse_cpu_time(fields[1])
    return seconds


def cpu_seconds(pids: list[int]) -> float:
    """User plus system CPU seconds of the pids that still exist, from one ps call."""
    return sum(cpu_per_pid(pids).values())


def kind_by_pid(status: dict) -> dict[int, str]:
    """Each attributed pid's role, as process_kinds names it."""
    kinds = {status["app"]["pid"]: "host"}
    for process in status["app"]["footprint"]["responsible_processes"]:
        kinds[process["pid"]] = KIND_BY_PROCESS_NAME.get(process["name"], f"other:{process['name']}")
    return kinds


def cpu_by_kind(per_pid: dict[int, float], kinds: dict[int, str]) -> dict[str, float]:
    """CPU seconds summed by role, so an idle delta shows which process spent it."""
    totals: dict[str, float] = {}
    for pid, seconds in per_pid.items():
        kind = kinds.get(pid, "unknown")
        totals[kind] = round(totals.get(kind, 0.0) + seconds, 2)
    return totals


def process_kinds(status: dict) -> dict[str, int]:
    """Process counts by role: host, WebContent, Networking, GPU and other:<name>."""
    kinds = {"host": 1}
    for process in status["app"]["footprint"]["responsible_processes"]:
        kind = KIND_BY_PROCESS_NAME.get(process["name"], f"other:{process['name']}")
        kinds[kind] = kinds.get(kind, 0) + 1
    return kinds


def attributed_pids(status: dict) -> list[int]:
    return [status["app"]["pid"]] + [p["pid"] for p in status["app"]["footprint"]["responsible_processes"]]


def session_hosting(status: dict) -> list[str]:
    return [s["browser"]["hosting"] for s in status["sessions"] if s.get("browser")]


def session_saved_logins(status: dict) -> list:
    """Per session with a browser, whether its store keeps logins (true: persistent), in the order of session_hosting."""
    return [s.get("saved_logins") for s in status["sessions"] if s.get("browser")]


def measurement(label: str, status: dict, cpu: float) -> dict:
    """One step in the shape of the spike's native.jsonl, so check.zsh reads it unchanged."""
    footprint = status["app"]["footprint"]
    kinds = process_kinds(status)
    return {
        "label": label,
        "n": sum(kinds.values()),
        "fpMB": footprint["total_footprint_mb"],
        "fpSource": "rusage",
        "hostMB": footprint["host_mb"],
        "cpuSec": cpu,
        "kinds": kinds,
        "processes": [{"kind": KIND_BY_PROCESS_NAME.get(p["name"], f"other:{p['name']}"), "rusageMB": p["footprint_mb"]}
                      for p in footprint["responsible_processes"]],
        "hosting": session_hosting(status),
        "savedLogins": session_saved_logins(status),
        "sessions": len(status["sessions"]),
    }


def external_connections(pids: list[int]) -> dict:
    """Non-loopback connections held by the app's processes, as the spike's --audit-network does."""
    output = run_text(["/usr/sbin/lsof", "-nP", "-a", "-p", ",".join(map(str, pids)), "-i"], 25)
    lines = [line for line in output.splitlines()[1:] if line.strip()]
    loopback_hosts = ("127.0.0.1", "[::1]", "localhost")
    external = []
    for line in lines:
        if "->" not in line:
            continue
        remote = line.split("->", 1)[1].split()[0]
        if not remote.startswith(loopback_hosts):
            external.append(line)
    return {"external": external, "socketsSeen": len(lines)}


class WindowWatch:
    """Runs the window-server probe and records whether any Offstage window reached a display."""

    def __init__(self, interval: float = 0.25) -> None:
        self.clean_samples = 0
        self.sightings: list[dict] = []
        self._process = subprocess.Popen([str(WINDOW_PROBE), "--owner", "Offstage", "--interval", str(interval)],
                                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self) -> None:
        for line in self._process.stdout:
            sample = json.loads(line)
            if sample["windows"]:
                self.sightings.append(sample)
            else:
                self.clean_samples += 1

    @property
    def saw_window(self) -> bool:
        return bool(self.sightings)

    def stop(self) -> None:
        self._process.kill()
        self._process.wait()


if __name__ == "__main__":
    import sys

    if sys.argv[1:] == ["quit"]:
        sys.exit(0 if quit_app() else 1)
    print("usage: host_probe.py quit", file=sys.stderr)
    sys.exit(64)
