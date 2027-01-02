"""The attended half of harness/reliability.zsh: a 5-minute lock and a sleep and wake, done by the person.

The script never locks, sleeps or logs out the Mac, and posts no events. It starts two sessions, prints the person's steps,
and while the person has the screen locked it reads the shield key every second, reads each session every 15 s (the agent
working on) and, once the key reads locked, starts one new session and loads a loopback page in it: WebKit bug 44801 writes
stale notifyd state back when a page is created while the screen is locked, and leaves the key at 1 after the unlock. After
the unlock or wake it checks that every session answers and reads `notifyutil -g
com.apple.sessionagent.shieldWindowIsShowing`. The runner writes the observations to its results file and, when given a
recorder command, hands it the result and a one-line note.

Everything that touches the app or the terminal is passed in (`Deps`), so harness/reliability/test_attended.py runs the flows
with stand-ins and a fake clock."""

import re
import subprocess
from dataclasses import dataclass
from typing import Callable

SHIELD_KEY = "com.apple.sessionagent.shieldWindowIsShowing"
POLL_SECONDS = 15  # reads while the Mac is locked
TICK_SECONDS = 1  # readings of the shield key while the person has the screen locked
WAKE_GAP_S = 5  # wall-clock time that the uptime clock did not see: the Mac slept
READING = re.compile(r"\s(-?\d+)\s*$")


def parse_notifyutil(text):
    """The integer `notifyutil -g <key>` printed ("<key> 0"), or None when it printed nothing usable."""
    match = READING.search((text or "").strip())
    return int(match.group(1)) if match else None


def read_shield(run=subprocess.run):
    """The shieldWindowIsShowing state as an int, or None. Read only."""
    try:
        result = run(["/usr/bin/notifyutil", "-g", SHIELD_KEY], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    return parse_notifyutil(result.stdout) if result.returncode == 0 else None


def slept_seconds(wall_start, wall_end, uptime_start, uptime_end):
    """How long the Mac slept between two readings: the wall clock counts sleep, the uptime clock (time.monotonic on macOS)
    does not."""
    return max(0.0, (wall_end - wall_start) - (uptime_end - uptime_start))


@dataclass
class Deps:
    """What the flows need from outside. `read(session)` returns True when that session's read answered; `invariants()`
    returns the invisibility findings for the window since the start; `ask(prompt)` reads a line from the person (None at
    end of input); `line_ready()` is True when a line from the person is waiting; `say` prints; `sleep(seconds)` waits;
    `wall()` and `uptime()` are the two clocks; `shield()` reads notifyutil; `create_page()` starts a new session, loads a
    loopback page in it and ends it, returning {"created": bool, ...} with what happened."""
    sessions: list
    read: Callable
    invariants: Callable
    ask: Callable
    line_ready: Callable
    say: Callable
    sleep: Callable
    wall: Callable
    uptime: Callable
    shield: Callable
    create_page: Callable = lambda: {"created": False, "detail": "no page creation given"}


def yes(answer):
    return (answer or "").strip().lower() in ("y", "yes")


def after_checks(deps):
    """Every session answers, and the notifyutil reading, once the Mac is unlocked and awake."""
    results = {session: deps.read(session) for session in deps.sessions}
    return {"sessions_after": results, "sessions_after_ok": bool(results) and all(results.values()),
            "notifyutil": deps.shield()}


def run_lock(deps, poll_seconds=POLL_SECONDS, tick_seconds=TICK_SECONDS):
    """Lock: the person presses Enter, locks the screen, waits 5 minutes, unlocks and presses Enter. Meanwhile the shield key
    is read every `tick_seconds` and each session every `poll_seconds` (a lock is when an agent would keep working). The
    lock's length runs from the first reading of the key as locked to the last, and only the reads made while it read locked
    count as reads during the lock. At the first locked reading a new session loads a page (`create_page`). Returns the
    facts for `judge_attended`."""
    deps.say("Lock test. Press Enter here, then lock the screen (Control-Command-Q). Leave it locked for at least 5 minutes, "
             "unlock, and press Enter in this terminal. The sessions are read every "
             f"{poll_seconds} s meanwhile, and once the screen is locked the script opens one new session on a loopback page "
             "and ends it (a page made while the screen is locked is what WebKit bug 44801 needs to show).")
    if deps.ask("Press Enter when you are about to lock: ") is None:
        return {"error": "no input"}
    wall_start = deps.wall()
    calls = answers = calls_total = answers_total = 0
    first_locked = last_locked = page = None
    next_read = deps.uptime()
    while not deps.line_ready():
        locked = deps.shield() == 1
        if locked:
            now = deps.wall()
            first_locked = now if first_locked is None else first_locked
            last_locked = now
            if page is None:
                page = deps.create_page()
        if deps.uptime() >= next_read:
            for session in deps.sessions:
                answered = bool(deps.read(session))
                calls_total, answers_total = calls_total + 1, answers_total + answered
                if locked:
                    calls, answers = calls + 1, answers + answered
            next_read += poll_seconds
        deps.sleep(tick_seconds)
    deps.ask("")  # the person's unlock Enter
    locked_span = 0 if first_locked is None else last_locked - first_locked
    facts = {"duration_s": round(locked_span), "between_enters_s": round(deps.wall() - wall_start),
             "calls_during": calls, "answers_during": answers, "calls_total": calls_total, "answers_total": answers_total,
             "page_created_while_locked": bool(page and page.get("created")), "page_while_locked": page}
    facts.update(after_checks(deps))
    facts["person_confirmed"] = yes(deps.ask("Did the screen lock, and stay locked until you unlocked it? (y/n): "))
    facts["invariants"] = deps.invariants()
    return facts


def run_sleep(deps):
    """Sleep: the person presses Enter and puts the Mac to sleep (Apple menu, Sleep), wakes it after at least 20 s and presses
    Enter. The sleep's length is the wall clock minus the uptime clock between the two Enters."""
    deps.say("Sleep test. Press Enter here, then choose Apple menu > Sleep. Wake the Mac after at least 20 seconds (press a key "
             "or the trackpad), unlock if it asks, and press Enter in this terminal.")
    if deps.ask("Press Enter when you are about to sleep the Mac: ") is None:
        return {"error": "no input"}
    wall_start, uptime_start = deps.wall(), deps.uptime()
    deps.ask("")  # the person's wake Enter
    slept = slept_seconds(wall_start, deps.wall(), uptime_start, deps.uptime())
    facts = {"duration_s": round(slept), "slept_seen": slept >= WAKE_GAP_S}
    facts.update(after_checks(deps))
    facts["person_confirmed"] = yes(deps.ask("Did the Mac go to sleep and wake? (y/n): ")) and facts["slept_seen"]
    facts["invariants"] = deps.invariants()
    return facts


def note_for(mode, facts, checks):
    """One line for the recorder: what was seen, with the notifyutil reading first."""
    failed = [item["name"] for item in checks if not item["pass"]]
    line = (f"{mode} {facts.get('duration_s')} s, notifyutil {SHIELD_KEY} reads {facts.get('notifyutil')}, "
            f"sessions answered after: {facts.get('sessions_after_ok')}")
    if mode == "lock":
        line += (f", reads while locked {facts.get('answers_during')}/{facts.get('calls_during')}, "
                 f"page made while locked: {facts.get('page_created_while_locked')}")
    return line + (f"; failed: {'; '.join(failed)}" if failed else "")
