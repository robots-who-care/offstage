"""End-to-end check for the SessionStart hook (ofs-faf.25), against the real app.

This process plays Claude Code: it starts the real, signed offstage-mcp as its child (so the
helper's parent pid is this process's pid), and later runs `offstage-mcp session-event` under
`sh -c`, as Claude runs hooks, with a SessionStart payload on stdin. The hook's parent is then the
shell and Claude is two levels up, which exercises the ancestor walk.

Scenarios, in this order (the second moves the helpers, so the first must be finished and stopped):
  no-hook  a helper with no hook keeps one session and the app logs a warning after its grace period
  clear    source=clear moves the helper to a new session, detaching the old one; a repeat changes nothing

Run through scripts/test-session-event.zsh. One JSON line per check; exit 1 when any failed.
"""

import json
import os
import shutil
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import mcp_relay_scenarios as relay  # noqa: E402  (its scenarios run only under its own __main__)

HOOK_BUDGET_SECONDS = 1.2
# The app warns about a missing hook after 10 s; the check waits a little longer.
WARNING_WAIT_SECONDS = 13


def run_hook(payload):
    """Runs the hook the way Claude does (through a shell). Returns (exit code, stdout, seconds)."""
    command = f"'{relay.HELPER}' session-event; exit $?"
    started = time.monotonic()
    result = subprocess.run(["/bin/sh", "-c", command], input=json.dumps(payload), capture_output=True,
                            text=True, timeout=30, env={**os.environ, "OFFSTAGE_MCP_HELPER_LOG": str(relay.SCRATCH / "hook.jsonl")})
    return result.returncode, result.stdout, time.monotonic() - started


def start_helper(session):
    helper = relay.Helper(session=session)
    reply = helper.handshake()
    relay.check("setup", f"helper for {session} completed the handshake", reply is not None and "result" in reply)
    attached = relay.wait_until(lambda: (relay.session_record(relay.app_status(), session) or {}).get("state") == "attached", timeout=15, interval=0.25)
    relay.check("setup", f"the app shows {session} attached", attached)
    return helper


def scenario_no_hook():
    name = "no-hook"
    session = f"nohook-{uuid.uuid4().hex[:8]}"
    helper = start_helper(session)
    known_before = {x["claudeSessionID"] for x in relay.app_status()["sessions"]}
    time.sleep(WARNING_WAIT_SECONDS)
    status = relay.app_status()
    record = relay.session_record(status, session)
    created = {x["claudeSessionID"] for x in status["sessions"]} - known_before
    relay.check(name, "the helper still has its one session, attached", record is not None and record["state"] == "attached")
    relay.check(name, "no other session was created while it ran", not created, str(sorted(created)))
    log = relay.app_log(minutes=3)
    expected = f"no SessionStart hook seen for Claude process {os.getpid()}"
    relay.check(name, "the app logged the missing-hook warning for this Claude pid", expected in log, expected)
    helper.stop()
    relay.wait_until(lambda: (relay.session_record(relay.app_status(), session) or {}).get("state") == "detached", timeout=10, interval=0.25)


def scenario_clear():
    name = "clear"
    old = f"before-{uuid.uuid4().hex[:8]}"
    new = f"after-{uuid.uuid4().hex[:8]}"
    helper = start_helper(old)
    payload = {"session_id": new, "transcript_path": f"/tmp/{new}.jsonl", "cwd": str(helper.project),
               "hook_event_name": "SessionStart", "source": "clear"}
    code, stdout, seconds = run_hook(payload)
    relay.check(name, "the hook exits 0 and prints nothing", code == 0 and stdout == "", f"exit {code}, stdout {stdout!r}")
    relay.check(name, "the hook returns within its budget", seconds < HOOK_BUDGET_SECONDS, f"{seconds:.2f} s")
    status = relay.app_status()
    before, after = relay.session_record(status, old), relay.session_record(status, new)
    relay.check(name, "two different session ids exist", before is not None and after is not None and old != new)
    relay.check(name, "the old session is detached", before is not None and before["state"] == "detached",
                str(before and before["state"]))
    relay.check(name, "the new session is attached with no tabs", after is not None and after["state"] == "attached" and after["tabs"] == [],
                str(after and after["state"]))
    relay.check(name, "the helper process was not restarted", helper.process.poll() is None)
    code, stdout, _ = run_hook({**payload, "source": "startup"})
    again = relay.session_record(relay.app_status(), new)
    relay.check(name, "a repeated event for the same session changes nothing",
                code == 0 and again is not None and again["attachCount"] == 1 and again["detachCount"] == 0, str(again and again["attachCount"]))
    log = relay.app_log(minutes=3)
    relay.check(name, "the app logged the move", f"helper moved from session {old} (detached) to {new}" in log)
    helper.stop()


SCENARIOS = {"no-hook": scenario_no_hook, "clear": scenario_clear}

if __name__ == "__main__":
    for scenario in sys.argv[1:] or list(SCENARIOS):
        SCENARIOS[scenario]()
    shutil.rmtree(relay.SCRATCH, ignore_errors=True)
    sys.exit(1 if relay.failures else 0)
