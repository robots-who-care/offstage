"""Runs one dogfood task and appends a measured row to the log (ofs-57v.11). See README.md."""

import argparse
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TASKS_DIR = ROOT / "harness/dogfood/tasks"
DEFAULT_LOG = ROOT / "docs/dogfood.jsonl"
HELPER = Path(os.environ.get("OFFSTAGE_BUNDLE", ROOT / "build/Offstage.app")) / "Contents/MacOS/offstage-mcp"
HANDOFF_TOOL = "request_human"
WAIT_FIXED_KEY = "wait_fixed"
STATUS_TIMEOUT_SECONDS = 60
DEFAULT_TIMEOUT_SECONDS = 300
REQUIRED_TASK_FIELDS = ("id", "description", "run", "success_check")
ROW_FIELDS = ("ts", "task", "success", "tool_calls", "wait_fixed_calls", "handoffs", "wall_s",
              "counter_deltas", "attributed_prompts")


class UsageError(Exception):
    """The invocation or the task file cannot be used; no row is written."""


def load_task(reference: str) -> dict:
    path = Path(reference)
    if not path.suffix:
        path = TASKS_DIR / f"{reference}.json"
    try:
        task = json.loads(path.read_text())
    except (OSError, ValueError) as error:
        raise UsageError(f"cannot read task file {path}: {error}")
    missing = [field for field in REQUIRED_TASK_FIELDS if not isinstance(task.get(field), str) or not task[field]]
    if missing:
        raise UsageError(f"task file {path} lacks string fields {missing}")
    return task


def list_tasks() -> list:
    return sorted(path.stem for path in TASKS_DIR.glob("*.json"))


def read_status() -> dict:
    """`offstage-mcp status --json`, parsed. Raises UsageError when the app cannot answer."""
    try:
        result = subprocess.run([str(HELPER), "status", "--json"], capture_output=True, text=True,
                                timeout=STATUS_TIMEOUT_SECONDS)
        if result.returncode != 0:
            raise UsageError(f"offstage-mcp status --json exited {result.returncode}: {result.stderr.strip()}")
        return json.loads(result.stdout)
    except (subprocess.TimeoutExpired, ValueError) as error:
        raise UsageError(f"offstage-mcp status --json unreadable: {error}")


def force_activation() -> None:
    result = subprocess.run([str(HELPER), "--dev-force-activation"], capture_output=True, text=True, timeout=60)
    if result.returncode != 0 or '"posted":true' not in result.stdout.replace(" ", ""):
        raise UsageError(f"the activation hook refused (exit {result.returncode}): {result.stdout.strip()} {result.stderr.strip()}")


def tool_call_totals(status: dict) -> dict:
    """Calls per session per tool, so a session that appears during the run counts from zero."""
    return {session["claude_session_id"]: dict(session.get("tool_calls", {})) for session in status.get("sessions", [])}


def tool_call_deltas(before: dict, after: dict) -> dict:
    """Calls per tool made during the run, summed over every session present afterwards."""
    deltas = {}
    for session_id, calls in tool_call_totals(after).items():
        earlier = tool_call_totals(before).get(session_id, {})
        for tool, count in calls.items():
            difference = count - earlier.get(tool, 0)
            if difference > 0:
                deltas[tool] = deltas.get(tool, 0) + difference
    return deltas


def counter_deltas(before: dict, after: dict) -> dict:
    earlier, later = before["app"]["counters"], after["app"]["counters"]
    return {key: later.get(key, 0) - earlier.get(key, 0) for key in sorted(set(earlier) | set(later))}


def run_shell(command: str, environment: dict, timeout: float):
    """Runs `command` under zsh in the repo root. Returns (exit code or None on timeout, output tail)."""
    process = subprocess.Popen(["/bin/zsh", "-c", command], cwd=ROOT, env=environment, text=True,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    try:
        output, _ = process.communicate(timeout=timeout)
        return process.returncode, output[-2000:]
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        output, _ = process.communicate()
        return None, (output or "")[-2000:]


def read_events(path: Path) -> list:
    """The events a task wrote, one JSON object per line; unreadable lines are kept as errors."""
    if not path.exists():
        return []
    events = []
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        try:
            events.append(json.loads(line))
        except ValueError:
            events.append({"event": "unparsed", "line": line[:200]})
    return events


def build_row(task, success, calls, deltas, wall_seconds, events, details) -> dict:
    prompts = [event for event in events if event.get("event") == "prompt"]
    fixed_waits = calls.get(WAIT_FIXED_KEY, 0) + sum(1 for event in events if event.get("event") == "wait_fixed")
    # The app counts only a frontmost change to Offstage itself (ofs-jx1); a 1Password or permission prompt is not
    # counted, so every counted change is unattributed.
    unattributed = deltas.get("frontmost_changes", 0)
    row = {
        "ts": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "task": task["id"],
        "success": success,
        "tool_calls": sum(calls.values()),
        "wait_fixed_calls": fixed_waits,
        "handoffs": calls.get(HANDOFF_TOOL, 0),
        "wall_s": round(wall_seconds, 2),
        "counter_deltas": deltas,
        "attributed_prompts": prompts,
        "unattributed_frontmost_changes": unattributed,
        "tool_calls_by_tool": calls,
    }
    row.update(details)
    if "baseline_tool_calls" in task:
        row["baseline_tool_calls"] = task["baseline_tool_calls"]
    return row


def run_task(task: dict, forced_activation: bool) -> dict:
    timeout = float(task.get("timeout_s", DEFAULT_TIMEOUT_SECONDS))
    with tempfile.TemporaryDirectory(prefix="offstage-dogfood-") as scratch:
        events_path = Path(scratch) / "events.jsonl"
        environment = dict(os.environ, OFFSTAGE_DOGFOOD_WORKDIR=scratch, OFFSTAGE_DOGFOOD_EVENTS=str(events_path),
                           OFFSTAGE_DOGFOOD_TASK=task["id"])
        before = read_status()
        if forced_activation:
            force_activation()
        started = time.monotonic()
        run_exit, run_output = run_shell(task["run"], environment, timeout)
        wall_seconds = time.monotonic() - started
        time.sleep(0.25)  # lets the app's main queue deliver a posted notification before the second reading
        after = read_status()
        check_exit, check_output = run_shell(task["success_check"], environment, 60)
        events = read_events(events_path)
    success = run_exit == 0 and check_exit == 0
    details = {"run_exit": run_exit, "check_exit": check_exit, "forced_activation": forced_activation}
    if not success:
        details["failure_output"] = (check_output if run_exit == 0 else run_output)[-500:]
    return build_row(task, success, tool_call_deltas(before, after), counter_deltas(before, after),
                     wall_seconds, events, details)


def append_row(log: Path, row: dict) -> None:
    missing = [field for field in ROW_FIELDS if field not in row]
    if missing:
        raise UsageError(f"internal error: row lacks {missing}")
    log.parent.mkdir(parents=True, exist_ok=True)
    with log.open("a") as handle:
        handle.write(json.dumps(row, sort_keys=True) + "\n")


def main() -> int:
    parser = argparse.ArgumentParser(prog="dogfood.zsh")
    parser.add_argument("task", nargs="?")
    parser.add_argument("--log", type=Path, default=DEFAULT_LOG)
    parser.add_argument("--force-activation", action="store_true")
    parser.add_argument("--list", action="store_true")
    arguments = parser.parse_args()
    try:
        if arguments.list:
            print("\n".join(list_tasks()))
            return 0
        if not arguments.task:
            raise UsageError("a task id or path is required (see --list)")
        row = run_task(load_task(arguments.task), arguments.force_activation)
        append_row(arguments.log, row)
    except UsageError as error:
        print(f"dogfood.zsh: {error}", file=sys.stderr)
        return 2
    print(json.dumps(row, sort_keys=True))
    return 0 if row["success"] else 1


if __name__ == "__main__":
    sys.exit(main())
