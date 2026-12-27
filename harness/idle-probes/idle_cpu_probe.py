"""Attributes the five_idle idle-window CPU to individual processes (ofs-fjm).

    python3 -I idle_cpu_probe.py --target app    --pages-file P --out-dir D --reps 4
    python3 -I idle_cpu_probe.py --target native --pages-file P --out-dir D --reps 3

Both targets run spike 2's five_idle scenario (five corpus pages, then an untouched 120 s window)
and read, per process, `ri_user_time + ri_system_time` and the interrupt and package-idle wakeup
counters from proc_pid_rusage at the start and end of the window, plus a sample every 10 s so the
shape (steady against bursts) is visible. Processes are the target and everything macOS holds
responsible to it, found with the private `responsibility_get_pid_responsible_for_pid` (this
script is test tooling, not product code).

  app     the real Offstage host through the helper, as harness/bench-app/bench_app.py does.
  native  spike 2's native-suspend binary (build/bench-native/memory-bench, started through
          disclaim like harness/bench.zsh). Its own window is not marked from outside, so the idle
          window is taken as the last 120 s before the binary exits, sampled every 2 s, so the window is
          120 s give or take 2 s, reported as `windowSeconds`.

Writes D/idle_cpu.jsonl, one line per rep. Exit 3: a window of the target reached a display.
"""

from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import json
import os
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts/e2e"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench-app"))  # host_probe

import host_probe as probe  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
BENCH_BIN = ROOT / "build/bench-native/memory-bench"
DISCLAIM_BIN = ROOT / "build/bench-native/disclaim"
SAMPLE_SECONDS = 10
NATIVE_SAMPLE_SECONDS = 2  # a finer grid, because the native window is found from the end of the run
IDLE_SECONDS = 120
LAUNCHD_THROTTLE_SECONDS = 11
EXIT_WINDOW_ON_DISPLAY = 3
RUSAGE_INFO_V2 = 2
FIELDS = ("ri_user_time ri_system_time ri_pkg_idle_wkups ri_interrupt_wkups ri_pageins ri_wired_size "
          "ri_resident_size ri_phys_footprint ri_proc_start_abstime ri_proc_exit_abstime "
          "ri_child_user_time ri_child_system_time ri_child_pkg_idle_wkups ri_child_interrupt_wkups "
          "ri_child_pageins ri_child_elapsed_abstime ri_diskio_bytesread ri_diskio_byteswritten").split()


class RusageInfoV2(ctypes.Structure):
    _fields_ = [("ri_uuid", ctypes.c_ubyte * 16)] + [(name, ctypes.c_uint64) for name in FIELDS]


class TimebaseInfo(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


_LIBPROC = ctypes.CDLL(ctypes.util.find_library("proc"))
_LIBSYSTEM = ctypes.CDLL(ctypes.util.find_library("System"))
_LIBSYSTEM.responsibility_get_pid_responsible_for_pid.argtypes = [ctypes.c_int]
_LIBSYSTEM.responsibility_get_pid_responsible_for_pid.restype = ctypes.c_int
_TIMEBASE = TimebaseInfo()
_LIBSYSTEM.mach_timebase_info(ctypes.byref(_TIMEBASE))


def abstime_to_seconds(ticks: int) -> float:
    return ticks * _TIMEBASE.numer / _TIMEBASE.denom / 1e9


def read_usage(pid: int) -> dict | None:
    """CPU seconds and wakeups of a pid, or None when it is gone."""
    info = RusageInfoV2()
    if _LIBPROC.proc_pid_rusage(pid, RUSAGE_INFO_V2, ctypes.byref(info)) != 0:
        return None
    return {"cpu": abstime_to_seconds(info.ri_user_time + info.ri_system_time),
            "user": abstime_to_seconds(info.ri_user_time), "system": abstime_to_seconds(info.ri_system_time),
            "wakeups_idle": info.ri_pkg_idle_wkups, "wakeups_interrupt": info.ri_interrupt_wkups,
            "footprintMB": info.ri_phys_footprint / 1048576}


def process_name(pid: int) -> str:
    buffer = ctypes.create_string_buffer(256)
    return buffer.value.decode() if _LIBPROC.proc_name(pid, buffer, 256) > 0 else "?"


def kind_of(name: str) -> str:
    return probe.KIND_BY_PROCESS_NAME.get(name, name)


def processes_of(host_pid: int) -> list[int]:
    """The host and every process macOS holds responsible to it."""
    pids = [int(p) for p in probe.run_text(["/bin/ps", "-axo", "pid="], 10).split()]
    return [host_pid] + [p for p in pids if p != host_pid
                         and _LIBSYSTEM.responsibility_get_pid_responsible_for_pid(p) == host_pid]


WEBKIT_NAME_FRAGMENTS = ("com.apple.WebKit.", "SandboxHelper")


def named_webkit_pids() -> list[int]:
    """Every WebKit helper on the Mac by name. The native bench's WebContent and Networking
    processes are not responsible to it (WebKit attributes them through its own SPI), so they are
    found by name and cut down afterwards to the pids the bench itself reports (`preClosePids`)."""
    pids = [int(p) for p in probe.run_text(["/bin/ps", "-axo", "pid="], 10).split()]
    return [p for p in pids if any(fragment in process_name(p) for fragment in WEBKIT_NAME_FRAGMENTS)]


def snapshot(pids: list[int]) -> dict:
    """pid -> {name, usage} for the pids that can be read now."""
    result = {}
    for pid in pids:
        usage = read_usage(pid)
        if usage is not None:
            result[pid] = {"name": process_name(pid), **usage}
    return result


def window_delta(start: dict, end: dict) -> list[dict]:
    """Per-process change over the window. A pid in only one snapshot is reported with
    `inBoth: false` and counted as its whole value (end only) or nothing (start only)."""
    rows = []
    for pid in sorted(set(start) | set(end)):
        before, after = start.get(pid), end.get(pid)
        name = (after or before)["name"]
        row = {"pid": pid, "kind": kind_of(name), "inBoth": before is not None and after is not None}
        if before and after:
            row.update(cpuSec=round(after["cpu"] - before["cpu"], 4), userSec=round(after["user"] - before["user"], 4),
                       systemSec=round(after["system"] - before["system"], 4),
                       wakeupsInterrupt=after["wakeups_interrupt"] - before["wakeups_interrupt"],
                       wakeupsIdle=after["wakeups_idle"] - before["wakeups_idle"])
        rows.append(row)
    return rows


class Series:
    """Samples the target's processes every SAMPLE_SECONDS and keeps the timeline."""

    def __init__(self, host_pid_source, extra_pids_source=None) -> None:
        self.host_pid_source = host_pid_source
        self.extra_pids_source = extra_pids_source
        self.timeline: list[tuple[float, dict]] = []

    def take(self, now: float) -> dict:
        host_pid = self.host_pid_source()
        pids = processes_of(host_pid) if host_pid else []
        if self.extra_pids_source and host_pid:
            pids = sorted(set(pids) | set(self.extra_pids_source()))
        taken = snapshot(pids)
        self.timeline.append((now, taken))
        return taken


def app_rep(rep: int, pages: list[str], blank_url: str) -> dict:
    import bench_app  # noqa: PLC0415

    bench = bench_app.AppBench(pages, blank_url, IDLE_SECONDS * 1000, audit_network=False)
    try:
        bench.restart_app()
        bench.start_app()
        bench.pause(3000)
        for index, url in enumerate(pages):
            bench.open_page(bench.helpers[0], url, first=index == 0)
            bench.pause(1000)
        bench.step("5tabs")
        bench.measure("idle_start")
        series = Series(probe.app_pid)
        started = time.monotonic()
        series.take(0.0)
        while (remaining := started + IDLE_SECONDS - time.monotonic()) > 0:
            bench.pause(min(SAMPLE_SECONDS, remaining) * 1000)
            series.take(round(time.monotonic() - started, 1))
        bench.measure("idle_end", cpu_before_status=True)
        counted = bench.extras.get("idleCpuSec")
        return finish_row("app", rep, series, bench.steps, bench.errors, counted)
    finally:
        bench.close()


def bench_pid(launcher_pid: int) -> int | None:
    """The memory-bench process: disclaim starts it as its own responsible process, so the launcher's
    pid is not the host."""
    for pid in probe.run_text(["/usr/bin/pgrep", "-x", "memory-bench"], 10).split():
        return int(pid)
    return None


def native_rep(rep: int, pages_file: str) -> dict:
    out_file = Path(os.environ.get("TMPDIR", "/tmp")) / f"offstage-idle-native-{os.getpid()}-{rep}.jsonl"
    command = [str(DISCLAIM_BIN), str(BENCH_BIN), "--engine", "native-suspend", "--scenario", "five_idle",
               "--rep", str(rep), "--idle-ms", str(IDLE_SECONDS * 1000), "--out", str(out_file),
               "--policy", "suspend", "--pages-file", pages_file, "--launch-epoch", str(time.time())]
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    series = Series(lambda: bench_pid(process.pid), named_webkit_pids)
    watch = probe.WindowWatch()
    try:
        while process.poll() is None:
            series.take(round(time.monotonic(), 1))
            if watch.saw_window:
                process.kill()
                raise RuntimeError("window on a display")
            time.sleep(NATIVE_SAMPLE_SECONDS)
    finally:
        watch.stop()
    native_line = json.loads(out_file.read_text().splitlines()[-1]) if out_file.exists() else {}
    out_file.unlink(missing_ok=True)
    reported = set(native_line.get("preClosePids", []))
    if reported:
        series.timeline = [(t, {pid: p for pid, p in snap.items() if pid in reported or p["name"] == "memory-bench"})
                           for t, snap in series.timeline]
    return finish_row("native-suspend", rep, series, native_line.get("steps", []), native_line.get("errors", []),
                      native_line.get("idleCpuSec"), tail_window=True)


def pick_window(timeline: list, tail_window: bool) -> tuple[dict, dict, float]:
    """The first and last snapshots of the idle window. The app's timeline is the window itself.
    The native binary closes every page right after its idle_end measurement and then exits, so its
    window ends at the last snapshot that still holds every process, and starts at the snapshot
    closest to IDLE_SECONDS earlier (the end is known to within the 2 s grid plus the binary's
    pre_close step, about 3 s)."""
    if not tail_window:
        return timeline[0][1], timeline[-1][1], timeline[-1][0] - timeline[0][0]
    full = max(len(snapshot_) for _, snapshot_ in timeline)
    end = [entry for entry in timeline if len(entry[1]) == full][-1]
    start = min((entry for entry in timeline if entry[0] < end[0]), key=lambda entry: abs((end[0] - entry[0]) - IDLE_SECONDS))
    return start[1], end[1], end[0] - start[0]


def finish_row(target: str, rep: int, series: Series, steps: list, errors: list, benchmark_idle_cpu, tail_window=False) -> dict:
    start, end, seconds = pick_window(series.timeline, tail_window)
    rows = window_delta(start, end)
    both = [row for row in rows if row["inBoth"]]
    by_kind: dict[str, float] = {}
    for row in both:
        by_kind[row["kind"]] = round(by_kind.get(row["kind"], 0) + row["cpuSec"], 4)
    return {"target": target, "rep": rep, "windowSeconds": round(seconds, 1), "processes": rows,
            "cpuByKind": by_kind, "totalCpuSec": round(sum(by_kind.values()), 4),
            "benchmarkIdleCpuSec": benchmark_idle_cpu, "steps": steps, "errors": errors,
            "timeline": [{"t": t, "cpu": {str(pid): round(p["cpu"], 3) for pid, p in snap.items()}} for t, snap in series.timeline]}


def parse_arguments(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--target", choices=("app", "native"), required=True)
    parser.add_argument("--pages-file", required=True)
    parser.add_argument("--blank-url", default="http://blank.localhost:18770/__corpus/blank")
    parser.add_argument("--out-dir", required=True)
    parser.add_argument("--reps", type=int, default=3)
    parser.add_argument("--first-rep", type=int, default=1, help="number of the first rep, so runs can alternate targets")
    return parser.parse_args(argv)


def main(argv: list[str]) -> int:
    arguments = parse_arguments(argv)
    pages = json.loads(Path(arguments.pages_file).read_text())
    out_dir = Path(arguments.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    for rep in range(arguments.first_rep, arguments.first_rep + arguments.reps):
        try:
            if arguments.target == "app":
                row = app_rep(rep, pages, arguments.blank_url)
            else:
                row = native_rep(rep, arguments.pages_file)
        except Exception as problem:  # noqa: BLE001  (a window on a display aborts; anything else is recorded)
            if type(problem).__name__ == "WindowOnDisplay" or "window on a display" in str(problem):
                print(f"idle_cpu_probe: ABORT, {problem}", file=sys.stderr)
                return EXIT_WINDOW_ON_DISPLAY
            raise
        row["loadAverage"] = probe.load_average()
        with open(out_dir / "idle_cpu.jsonl", "a") as output:
            output.write(json.dumps(row, sort_keys=True) + "\n")
        print(f"{arguments.target} rep {rep}: window {row['windowSeconds']} s, total {row['totalCpuSec']}, "
              f"bench {row['benchmarkIdleCpuSec']}, by kind {row['cpuByKind']}", flush=True)
    if arguments.target == "app":
        probe.quit_app()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
