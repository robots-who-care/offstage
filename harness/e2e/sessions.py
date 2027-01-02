"""The sessions an e2e run starts, and ending them (ofs-8d4).

A relay helper that stops only detaches its session: the app keeps the session, listed in its menu as detached and kept
until its keep time runs out, among the person's own. So the runner ends every session a case started once the case is
over (passed, failed, skipped or crashed), through `offstage-mcp --dev-end-session`, as `/clear` ends one; a case that
tests detaching or reconnecting keeps its behavior, since its sessions end only after its checks. After the last case,
`status --json` must list no session the run started, else the run fails, naming how many (never an id of the person's).

`SessionLedger` learns each helper's session id as the helper starts (scripts/e2e/mcp_relay_scenarios.py,
`Helper.session_observers`) and gives it to the case that started it, by the thread the case runs on: a case alone, or
each case of a parallel group on its own thread. A helper started on a thread no case owns (a thread a case made) goes
to the only case open, or, while a group runs, to the group: ended when the group's cases are done.

`end_sessions` ends a list of sessions and says what became of each; `run_check` is the check after the last case.
Both take the app as functions, so harness/e2e/test_sessions.py runs them without it.
"""

import threading


class SessionLedger:
    """Every session the run's helpers started, in order, and the case each belongs to."""

    def __init__(self):
        self._lock = threading.Lock()
        self._local = threading.local()
        self._open = []  # the contexts of the cases running now
        self._started = []
        self._strays = []  # started on a thread no case owns while several cases ran

    @property
    def started(self):
        """Every session id the run's helpers started, in order, each once."""
        with self._lock:
            return list(self._started)

    def observe(self, session):
        """A helper started with `session` (Helper.session_observers calls this on the thread that started it)."""
        with self._lock:
            if session not in self._started:
                self._started.append(session)
            owner = getattr(self._local, "context", None)
            if owner is None and len(self._open) == 1:
                owner = self._open[0]
            if owner is None:
                if session not in self._strays:
                    self._strays.append(session)
                return
        owner.note_session(session)

    def bind(self, context):
        """The case whose context this is runs on the calling thread from now on."""
        with self._lock:
            self._local.context = context
            self._open.append(context)

    def unbind(self, context):
        with self._lock:
            if getattr(self._local, "context", None) is context:
                self._local.context = None
            if context in self._open:
                self._open.remove(context)

    def take_strays(self):
        """The sessions started on a thread no case owned while several cases ran, once each; the caller ends them."""
        with self._lock:
            strays, self._strays = self._strays, []
            return strays


def end_sessions(sessions, end, listed, app_running):
    """Ends each of `sessions` (ids, in order) with `end` (a session id to the app's answer: {"ended": true} or {"error":
    ...}). When the app is not running nothing is sent, since asking would start it, and the sessions are returned as
    deferred: a quit writes each session's record and the next launch brings it back as a detached session (idle tier 3's
    relaunch restore, ofs-3jg.19), so the runner ends them once the app runs again (`Session.end_deferred`, ofs-p26). A
    session the app would not end is looked up once in `listed()` (the ids `status --json` lists, or None when it did not
    answer): not listed, it is gone (the case ended it, or the app restarted without it); listed, it is left. Never raises.

    Returns {"started", "ended", "gone", "left", "errors", "deferred"}: the counts, the app's answers for the sessions
    left, which name only the run's own sessions, and the ids deferred."""
    sessions = list(dict.fromkeys(sessions))
    outcome = {"started": len(sessions), "ended": 0, "gone": 0, "left": 0, "errors": [], "deferred": []}
    if not sessions:
        return outcome
    if not _quietly(app_running, False):
        outcome["deferred"] = sessions
        return outcome
    refused = {}
    for session in sessions:
        try:
            answer = end(session)
        except Exception as error:  # noqa: BLE001 - a hook that cannot run leaves the session, reported below
            answer = {"error": f"{type(error).__name__}: {error}"}
        if isinstance(answer, dict) and answer.get("ended") is True:
            outcome["ended"] += 1
        else:
            refused[session] = answer.get("error", answer) if isinstance(answer, dict) else answer
    if not refused:
        return outcome
    ids = _listed_ids(listed)
    for session, answer in refused.items():
        if ids is not None and session not in ids:
            outcome["gone"] += 1
            continue
        outcome["left"] += 1
        why = "status --json did not answer, so whether it ended is unknown" if ids is None else "still listed"
        outcome["errors"].append(f"{session}: {str(answer)[:200]} ({why})")
    return outcome


def run_check(started, listed, end, app_running):
    """The check after the last case: `status --json` lists no session of `started` (the ids the run's helpers started).
    Each one still listed fails the run, by count alone; the runner then ends them, so the person's menu is left as the
    run found it, and counts the ones still listed after that. Nothing is read when the run started no session or the app
    is not running (it keeps sessions in memory only, and reading would start it). Never raises.

    Returns (the check, for the report, and the problem: '' when it passed)."""
    started = list(dict.fromkeys(started))
    check = {"started": len(started), "listed_after_cases": 0, "ended_after_run": 0, "still_listed": 0, "app_running": None}
    if not started:
        return check, ""
    check["app_running"] = bool(_quietly(app_running, False))
    if not check["app_running"]:
        return check, ""
    ids = _listed_ids(listed)
    if ids is None:
        return check, (f"status --json did not answer after the last case, so whether any of the run's {len(started)} "
                       "session(s) is still listed is unknown")
    left = [session for session in started if session in ids]
    check["listed_after_cases"] = len(left)
    if not left:
        return check, ""
    ended = end_sessions(left, end, listed, app_running)
    check["ended_after_run"] = ended["ended"]
    check["still_listed"] = ended["left"]
    problem = (f"{len(left)} of the run's {len(started)} session(s) were still listed in status --json after the last case "
               f"(each case's sessions end when it ends); the runner ended {ended['ended']} of them now")
    if ended["left"]:
        problem += f", and {ended['left']} would not end"
    return check, problem


def listed_in(report):
    """The Claude session ids a `status --json` report lists, or None when there is no report."""
    if not isinstance(report, dict):
        return None
    return {entry.get("claude_session_id") for entry in report.get("sessions") or [] if isinstance(entry, dict)}


def _listed_ids(listed):
    ids = _quietly(listed, None)
    return set(ids) if ids is not None else None


def _quietly(function, fallback):
    """`function()`, or `fallback` when it raises: a cleanup must not fail a case or the run by crashing."""
    try:
        return function()
    except Exception:  # noqa: BLE001 - a helper that cannot run, a status that is not JSON: reported by the caller's counts
        return fallback
