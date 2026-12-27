"""Invisibility invariants for the e2e runner (ofs-faf.15).

Every case runs between two readings of the same three facts:

* the app's own counters (`offstage-mcp --counters`: HostCounters, snake_case keys),
* the window server and NSWorkspace, sampled every 50 ms by build/harness/e2e-probe,
* the frontmost app before and after.

A violated invariant fails the case. A frontmost change fails it only when Offstage took the front, or the
app counted a change to itself (ofs-jx1): a 1Password or system permission prompt is logged as attributed, and
any other app is logged (the user switching apps while the case ran; Offstage opens no other app: no page can
hand a URL to Launch Services and the app calls NSWorkspace open nowhere). docs/architecture.md, "Host shell".
"""

import json
import os
import subprocess
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path

# Bundle ids whose prompts may legitimately take the front while a tool call runs. The
# TCC and keychain prompts are shown by system agents, 1Password by its own app.
ATTRIBUTABLE_BUNDLES = frozenset({
    "com.1password.1password",
    "com.1password.1password-launcher",
    "com.agilebits.onepassword7",
    "com.apple.UserNotificationCenter",
    "com.apple.SecurityAgent",
    "com.apple.accessibility.universalAccessAuthWarn",
    "com.apple.tccd",
})

COUNTER_KEYS = ("activations", "frontmost_changes", "own_windows_on_display", "active_outside_injection")
SETTLE_SECONDS = 0.25  # lets the app's main queue deliver a posted notification before the second reading


@dataclass
class Finding:
    """One invariant's outcome for one case."""
    name: str
    status: str  # "ok", "attributed", "logged" or "violated"
    detail: str = ""

    def as_dict(self):
        return {"name": self.name, "status": self.status, "detail": self.detail}


@dataclass
class Reading:
    """The app's counters at one moment, or why they could not be read."""
    counters: dict = field(default_factory=dict)
    error: str = ""


def run_helper_command(helper: Path, flag: str, timeout: float = 60):
    """Runs `offstage-mcp <flag>` and returns the JSON it printed, or an {"error": ...} dict."""
    try:
        result = subprocess.run([str(helper), flag], capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return {"error": f"{flag} timed out after {timeout:.0f} s"}
    if result.returncode != 0 or not result.stdout.strip():
        return {"error": f"{flag} exited {result.returncode}: {result.stderr.strip()}"}
    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError:
        return {"error": f"{flag} printed something that is not JSON: {result.stdout[:200]!r}"}


def read_counters(helper: Path) -> Reading:
    answer = run_helper_command(helper, "--counters")
    if "error" in answer or not all(key in answer for key in COUNTER_KEYS):
        return Reading(error=answer.get("error", f"counters reply lacks keys: {answer}"))
    return Reading(counters=answer)


def force_activation(helper: Path) -> str:
    """The OFFSTAGE_TEST_ACTIVATE=1 hook. Returns "" on success, otherwise the reason it failed."""
    answer = run_helper_command(helper, "--dev-force-activation")
    return "" if answer.get("posted") is True else str(answer.get("error", answer))


def play_silent_sound(helper: Path) -> str:
    """The OFFSTAGE_TEST_SILENT_SOUND=1 hook (ofs-285.15): the app asks the sound server for a sound of all-zero
    samples, one request nobody hears. Returns "" on success, otherwise the reason it failed."""
    answer = run_helper_command(helper, "--dev-silent-sound")
    return "" if answer.get("played") is True else str(answer.get("error", answer))


def app_pid(label: str):
    """The pid of the app's launchd job, or None when it is not running. Read-only: never starts the app."""
    if not label:
        return None
    try:
        result = subprocess.run(["launchctl", "print", f"gui/{os.getuid()}/{label}"], capture_output=True, text=True,
                                timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    for line in result.stdout.splitlines():
        fields = line.split()
        if len(fields) == 3 and fields[0] == "pid" and fields[1] == "=" and fields[2].isdigit():
            return int(fields[2])
    return None


class WindowSampler:
    """Runs build/harness/e2e-probe and keeps every sample it prints."""

    def __init__(self, probe: Path, owner: str = "Offstage"):
        self._samples = []
        self._lock = threading.Lock()
        self._process = subprocess.Popen([str(probe), "--owner", owner, "--interval", "0.05"],
                                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self._process.stdout:
            try:
                sample = json.loads(line)
            except json.JSONDecodeError:
                continue
            with self._lock:
                self._samples.append(sample)

    def mark(self) -> int:
        with self._lock:
            return len(self._samples)

    def since(self, mark: int):
        """The samples after `mark`, preceded by the last sample before it as the baseline."""
        with self._lock:
            return list(self._samples[max(mark - 1, 0):])

    def wait_for_first_sample(self, timeout: float = 5) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.mark() > 0:
                return True
            time.sleep(0.02)
        return False

    def stop(self):
        if self._process.poll() is None:
            self._process.kill()
        self._process.wait()


def evaluate(before: Reading, after: Reading, samples: list, own_pids=frozenset()) -> list:
    """The three invariants for one case, from two counter readings and the probe's samples. `own_pids`: the app's
    pids seen around the case (launchd's), so a frontmost sample of Offstage itself is told from another app.
    For a case that may quit the app, use `CounterSegments` and `evaluate_delta`."""
    if before.error or after.error:
        return evaluate_delta(None, f"counters unavailable: {before.error or after.error}", samples, own_pids)
    return evaluate_delta({key: after.counters[key] - before.counters[key] for key in COUNTER_KEYS}, "", samples, own_pids)


def evaluate_delta(delta, problem: str, samples: list, own_pids=frozenset()) -> list:
    """The three invariants from the counter delta over the case, or, when there is none, from `problem`: why the
    counters cannot be compared, which violates all three."""
    if problem or delta is None:
        return [Finding(name, "violated", problem or "counters unavailable")
                for name in ("never-active", "no-window-on-display", "frontmost-unchanged")]
    fronts = frontmost_bundles(samples)
    return [
        activation_finding(delta),
        window_finding(delta, samples),
        frontmost_finding(delta, samples, fronts, own_pids),
    ]


class CounterSegments:
    """The counters of one case over the app processes it ran against (ofs-5mq.15). HostCounters live in the app
    process and start at 0 in each new one, so a case that quits the app (and lets launchd start it on the next helper
    call) cannot be judged by one before and one after reading. The case announces each quit (`announce_quit`, with
    a reading taken just before it); the case's delta is the sum over its processes of
    `(reading at its end - reading at its start)`, where a process started during the case starts at zero:

        (reading at first quit - before) + (reading at second quit - 0) + ... + (after - 0)

    Two cases are errors, not arithmetic. The app restarted while the case announced no quit (the pid at the end is not
    the pid at the start): the counters of two processes cannot be compared. The app was not running at the end of a case
    that announced no quit: its counters were lost. A case that
    announced a quit and then finds the same pid running (the quit did not happen) continues that process: its segment
    is `after - the reading at the announcement`, never `after - 0`. A case that ends with the app stopped after an
    announced quit has an empty final segment; no reading is taken (a `--counters` call would start the app)."""

    def __init__(self, before: Reading, pid):
        self.pids = set()
        self.problem = ""
        self.total = {key: 0 for key in COUNTER_KEYS}
        # The open segment: the process it runs in (None: not known yet) and the counters at its start.
        self._pid = pid
        self._start = None if before.error else {key: before.counters[key] for key in COUNTER_KEYS}
        self._error = before.error
        self._last_closed = None  # (pid, counters at the process's start, counters at its end) of the last announced quit
        if pid:
            self.pids.add(pid)

    def announce_quit(self, reading: Reading, pid):
        """Closes the open segment with `reading`, taken just before the case quits the app, from process `pid`."""
        if pid:
            self.pids.add(pid)
        self._resume_if_unchanged(pid)
        if self._pid and pid and pid != self._pid:
            self._fail(f"the app restarted without the case announcing a quit (pid {self._pid} -> {pid}), so its counters cannot be compared")
        start, error = self._start, self._error or reading.error
        if error or start is None:
            self._fail(f"counters unavailable: {error or 'no starting reading'}")
        else:
            for key in COUNTER_KEYS:
                self.total[key] += reading.counters[key] - start[key]
        self._last_closed = (pid or self._pid, start, None if reading.error else dict(reading.counters), self._error)
        self._pid, self._start, self._error = None, {key: 0 for key in COUNTER_KEYS}, ""

    def finish(self, after, pid):
        """Closes the case. `after` is the reading at the end, or None when the app was not running (`pid` None)."""
        if pid:
            self.pids.add(pid)
        if after is None:
            if self._pid is not None:
                self._fail(f"the app (pid {self._pid}) was not running at the end of the case, which announced no quit, so its counters could not be read")
            return
        self._resume_if_unchanged(pid)
        if self._pid and pid and pid != self._pid:
            self._fail(f"the app restarted without the case announcing a quit (pid {self._pid} -> {pid}), so its counters cannot be compared")
            return
        error = self._error or after.error
        if error or self._start is None:
            self._fail(f"counters unavailable: {error or 'no starting reading'}")
            return
        for key in COUNTER_KEYS:
            self.total[key] += after.counters[key] - self._start[key]

    def _resume_if_unchanged(self, pid):
        """When the process seen now is the one the last announced quit was meant to end, the quit did not happen: the
        process goes on from its reading at the announcement."""
        if self._pid is not None or not self._last_closed or not pid or pid != self._last_closed[0]:
            return
        # What the announced segment added to the total stays: it is the process's counters up to the announcement.
        last_pid, _, ended, error = self._last_closed
        self._pid, self._last_closed = last_pid, None
        self._start, self._error = ended, error or ("" if ended is not None else "no reading at the announcement")

    def _fail(self, reason):
        self.problem = self.problem or reason

    def result(self):
        """(delta, problem): the case's counter delta, or None and why it cannot be had."""
        if self.problem:
            return None, self.problem
        return dict(self.total), ""


def frontmost_bundles(samples: list) -> list:
    """The distinct frontmost apps in order of appearance, as (pid, bundle)."""
    seen = []
    for sample in samples:
        front = (sample["frontmost"]["pid"], sample["frontmost"]["bundle"])
        if front not in seen:
            seen.append(front)
    return seen


def activation_finding(delta: dict) -> Finding:
    bad = {key: delta[key] for key in ("activations", "active_outside_injection") if delta[key] != 0}
    if not bad:
        return Finding("never-active", "ok")
    return Finding("never-active", "violated", f"counter deltas {bad}: Offstage became (or looked) active")


def window_finding(delta: dict, samples: list) -> Finding:
    seen = [window for sample in samples for window in sample["windows"]]
    if delta["own_windows_on_display"] > 0 or seen:
        return Finding("no-window-on-display", "violated",
                       f"own_windows_on_display delta {delta['own_windows_on_display']}, window server saw {seen[:3]}")
    return Finding("no-window-on-display", "ok")


def frontmost_finding(delta: dict, samples: list, fronts: list, own_pids=frozenset()) -> Finding:
    changed = len(fronts) > 1 or delta["frontmost_changes"] > 0
    if not changed:
        return Finding("frontmost-unchanged", "ok")
    detail = f"frontmost went through {[bundle or pid for pid, bundle in fronts]}, counter delta {delta['frontmost_changes']}"
    # Only the apps that took the front are judged: the one we started from is not a culprit.
    newcomers = fronts[1:]
    if any(pid in own_pids for pid, _ in newcomers):
        return Finding("frontmost-unchanged", "violated", detail + " (Offstage took the front)")
    if delta["frontmost_changes"] > 0:
        # The app counts a change to itself or to a process it is responsible for (FocusWatcher, ofs-jx1), including one
        # shorter than the sampler's 50 ms.
        return Finding("frontmost-unchanged", "violated", detail + " (the app counted a change to Offstage)")
    if all(bundle in ATTRIBUTABLE_BUNDLES for _, bundle in newcomers):
        return Finding("frontmost-unchanged", "attributed", detail + " (1Password or permission prompt)")
    return Finding("frontmost-unchanged", "logged", detail + " (another app, not Offstage: the user switching apps)")
