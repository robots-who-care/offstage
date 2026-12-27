"""Sound-server requests from Offstage processes over a run (ofs-285.15).

The app is started by launchd, so no sound interposer can be loaded into it (scripts/swiftpm.zsh test guards only the
test processes). The system sound server logs every request it gets, with the client's pid and name, and anyone may
read that log:

    /usr/bin/log show --start <time> --predicate 'process == "systemsoundserverd" AND eventMessage CONTAINS "Incoming Request"'

    ... -> Incoming Request : actionID 4096, inClientPID 1234(Offstage), inBehavior 1, ...

actionID 4096 is the user's alert sound (kSystemSoundID_UserPreferredAlert); a sound made with
AudioServicesCreateSystemSoundID gets an id of its own (4097 and up). The name is the process's short name, at most
16 characters, and may be empty when the process is gone by the time the server looks.

harness/gate.zsh and harness/e2e.zsh (harness/e2e/runner.py) record when their run starts and, after it, fail it on
any request from an Offstage process in that window: a process whose name starts with "offstage" in any case (the app,
offstage-mcp, offstage-gate, every offstage-* tool), or one of the pids the harness knows (the app's launchd pid, the
gate's own processes), so a request from a process that has already exited still counts. Other processes' requests
are only counted.

    python3 -B -I harness/lib/python/sound_requests.py --since <epoch seconds> [--until <epoch>] [--pid N]... [--json]

prints "sound-server requests from Offstage processes over the run: 0" (and how many from other processes) and exits
0; any request from an Offstage process is printed with its time, pid, name and actionID, and the exit is 1. Exit 2 when
the log cannot be read: the run cannot be judged. In zsh, `log` is a shell builtin, so the full path is always used.
"""

import argparse
import json
import re
import subprocess
import sys
import time
from dataclasses import asdict, dataclass
from datetime import datetime

LOG = "/usr/bin/log"
PREDICATE = 'process == "systemsoundserverd" AND eventMessage CONTAINS "Incoming Request"'
# The name runs to the ")" before ", inBehavior": it may itself hold spaces and parentheses.
REQUEST = re.compile(r"Incoming Request : actionID (?P<action>-?\d+), inClientPID (?P<pid>-?\d+)\((?P<name>.*)\), inBehavior ")
# Without the field after it, a name with no ")" of its own.
REQUEST_SHORT = re.compile(r"Incoming Request : actionID (?P<action>-?\d+), inClientPID (?P<pid>-?\d+)\((?P<name>[^)]*)\)")
TIMESTAMP_FORMAT = "%Y-%m-%d %H:%M:%S.%f%z"
# How long after a run the sound server's last lines take to be readable (measured: under a second).
SETTLE_SECONDS = 1.5


@dataclass(frozen=True)
class Request:
    """One request the sound server logged."""
    epoch: float
    time: str
    action_id: int
    pid: int
    name: str

    def describe(self) -> str:
        who = self.name if self.name else "no name"
        return f"{self.time} pid {self.pid} ({who}) actionID {self.action_id}"


def parse_message(message: str):
    """(actionID, pid, name) from the event message, or None when it is not an incoming request."""
    match = REQUEST.search(message) or REQUEST_SHORT.search(message)
    if not match:
        return None
    return int(match["action"]), int(match["pid"]), match["name"]


def parse_timestamp(text: str) -> datetime:
    """`log show`'s timestamp, "2026-12-26 15:41:52.518996-0800", as an aware datetime."""
    return datetime.strptime(text, TIMESTAMP_FORMAT)


def parse_records(lines) -> list:
    """The requests in `log show --style ndjson` output. Lines that are not request records (the closing
    {"count": ..., "finished": 1}, anything that is not JSON) are skipped."""
    requests = []
    for line in lines:
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue
        message, stamp = record.get("eventMessage"), record.get("timestamp")
        if not isinstance(message, str) or not isinstance(stamp, str):
            continue
        parsed = parse_message(message)
        if parsed is None:
            continue
        try:
            moment = parse_timestamp(stamp)
        except ValueError:
            continue
        action, pid, name = parsed
        requests.append(Request(epoch=moment.timestamp(), time=stamp, action_id=action, pid=pid, name=name))
    return requests


def is_offstage_name(name: str) -> bool:
    """The app (Offstage), offstage-mcp and every offstage-* tool, as the sound server shortens them."""
    return name.lower().startswith("offstage")


def judge(requests, since: float, until: float, pids=()) -> dict:
    """Splits the requests inside [since, until] into those from Offstage processes (by name or by a known pid), those
    with no name and an unknown pid (shown, not counted: the process is gone and could be anyone's) and the rest."""
    known = {int(pid) for pid in pids}
    inside = [r for r in requests if since <= r.epoch <= until]
    offstage = [r for r in inside if is_offstage_name(r.name) or r.pid in known]
    unnamed = [r for r in inside if r not in offstage and not r.name]
    return {
        "since": since,
        "until": until,
        "pids": sorted(known),
        "offstage": [asdict(r) for r in offstage],
        "unnamed": [asdict(r) for r in unnamed],
        "other_count": len(inside) - len(offstage) - len(unnamed),
        "error": None,
    }


def local_time(epoch: float) -> str:
    """`log show --start` takes local time, to the second."""
    return datetime.fromtimestamp(epoch).strftime("%Y-%m-%d %H:%M:%S")


def read_log(since: float, until: float, runner=subprocess.run):
    """The sound server's request lines between `since` and `until` (a second wider on each side; `judge` trims it),
    or raises RuntimeError when the log cannot be read."""
    command = [LOG, "show", "--start", local_time(since - 1), "--end", local_time(until + 1), "--style", "ndjson",
               "--predicate", PREDICATE]
    try:
        result = runner(command, capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError) as error:
        raise RuntimeError(f"{LOG} show failed: {error}") from error
    if result.returncode != 0:
        raise RuntimeError(f"{LOG} show exited {result.returncode}: {result.stderr.strip()[:300]}")
    return result.stdout.splitlines()


def collect(since: float, until=None, pids=(), settle: float = SETTLE_SECONDS, runner=subprocess.run) -> dict:
    """Waits `settle` seconds for the server's last lines, reads the log and judges it. Never raises: a log that
    cannot be read comes back as {"error": ...}, which fails the run."""
    if settle > 0:
        time.sleep(settle)
    end = time.time() if until is None else until
    try:
        lines = read_log(since, end, runner)
    except RuntimeError as error:
        return {"since": since, "until": end, "pids": sorted({int(p) for p in pids}), "offstage": [], "unnamed": [],
                "other_count": 0, "error": str(error)}
    return judge(parse_records(lines), since, end, pids)


def failures(report: dict) -> list:
    """One line per reason to fail the run: each request from an Offstage process, or an unreadable log."""
    if not isinstance(report, dict):
        return ["sound-server requests not judged: no reading"]
    if report.get("error"):
        return [f"sound-server log unreadable, so the run's sound requests are unknown: {report['error']}"]
    return [f"sound-server request from an Offstage process: {Request(**r).describe()}" for r in report.get("offstage", [])]


def silent_sound_unseen(where: str, sound_id=None) -> str:
    """The failure line of an OFFSTAGE_TEST_SILENT_SOUND=1 run whose silent sound the server did not log from an
    Offstage process `where` ("over the run", "in this case's window")."""
    sound = f" (sound id {sound_id})" if sound_id is not None else ""
    return (f"OFFSTAGE_TEST_SILENT_SOUND=1: the app played its silent sound{sound}, but the sound server logged no "
            f"request from an Offstage process {where}, so this run does not show the sound invariant failing")


def silent_sound_failures(report: dict, sound_id=None) -> list:
    """For a run in which the app's dev hook played its silent sound (OFFSTAGE_TEST_SILENT_SOUND=1): that request must
    be in the reading, or the run says so and fails, so a demonstration that showed nothing (the server logged nothing,
    or under another pid and name) is never read as one that worked. Nothing when the reading holds a request from an
    Offstage process, and nothing when the log was unreadable, which `failures` already reports."""
    if not isinstance(report, dict) or report.get("error") or report.get("offstage"):
        return []
    return [silent_sound_unseen("over the run", sound_id)]


def summary_line(report: dict) -> str:
    """The pass line, as the app-counter line prints: the count, then what was seen but not counted."""
    if not isinstance(report, dict) or report.get("error"):
        return "sound-server requests from Offstage processes over the run: unknown (log unreadable)"
    line = f"sound-server requests from Offstage processes over the run: {len(report.get('offstage', []))}"
    extra = [f"{report.get('other_count', 0)} from other processes"]
    if report.get("unnamed"):
        extra.append(f"{len(report['unnamed'])} with no name and an unknown pid: "
                     + "; ".join(Request(**r).describe() for r in report["unnamed"]))
    return f"{line} ({', '.join(extra)}, not counted)"


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Fail on sound-server requests from Offstage processes over a run.")
    parser.add_argument("--since", type=float, required=True, help="the run's start, epoch seconds")
    parser.add_argument("--until", type=float, help="the run's end, epoch seconds (default: now)")
    parser.add_argument("--pid", type=int, action="append", default=[], help="a pid of the run's Offstage processes")
    parser.add_argument("--settle", type=float, default=SETTLE_SECONDS, help="seconds to wait before reading the log")
    parser.add_argument("--json", action="store_true", help="print the judgement as JSON instead of text")
    arguments = parser.parse_args(argv)
    report = collect(arguments.since, arguments.until, arguments.pid, arguments.settle)
    if arguments.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        print(summary_line(report))
        for line in failures(report):
            print(f"  - {line}")
    if report.get("error"):
        return 2
    return 1 if report["offstage"] else 0


if __name__ == "__main__":
    sys.exit(main())
