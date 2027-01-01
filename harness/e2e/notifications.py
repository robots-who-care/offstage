"""The test runs' notification opt-out (ofs-ml8.5): a run never posts a real notification and never asks the person for
the notification permission.

Every state in which a session waits on the person (a login's first fill, a passkey's question, a handoff) makes the app
post a system notification, and the first one asks the person for the permission. The credentials suite reaches such
waits on purpose, so at the start of every run the runner sends the dev hook `offstage-mcp --dev-notifications off`, and
the app answers with its notification state. The opt-out fails safe:

- The run goes on only when the answer says `"posting": "off_for_tests"`. An error (a build whose signature refuses dev
  hooks, an app that predates the hook) or any other answer stops the run before its first case (exit 2).
- The opt-out lives in the app's memory, so a new app process (a case quit the app and launchd started it again) posts
  again. Before each case the runner reads the app's pid and sends `off` again when it changed, or when it cannot be read;
  a case whose check fails does not run and fails with the reason.
- At the end the runner sends `on` when the app's process is one that any `off` of the run may have reached, confirmed or
  not (a later check that failed, or a restart during a send, does not make the runner forget it), so the person's app
  posts again. An app that quit, or a process no `off` reached, posts already and is left alone (asking it would start
  it). When `on` fails, or a send raises, the run fails: the app would otherwise stay silent until it quits.

Each waiting case can read `status --json`'s `app.notifications.waits`: a wait withheld by the opt-out is listed with the
text it would have posted and the state `withheld_for_tests`, and `offstage-mcp --dev-notification-click <id>` rehearses a
click on it without opening anything.

Every send, with the app's answer, goes into the report (`notification_opt_out`).
"""

OFF_FOR_TESTS = "off_for_tests"


def may_have_turned_off(answer):
    """Whether an `off` with this answer may have turned the app's posting off: it says so, or no answer came back (the
    helper failed or timed out after the app may have applied it; `no_answer`, or nothing readable). The app's own refusal
    (`{"error": ...}` from the app: a build that refuses dev hooks, an unknown command) and a state other than
    `off_for_tests` changed nothing."""
    if not isinstance(answer, dict):
        return True
    return answer.get("posting") == OFF_FOR_TESTS or bool(answer.get("no_answer"))


class NotificationOptOut:
    """`send(state)` sends `--dev-notifications <state>` and returns the app's JSON answer (a dict: `{"error": ...}` when
    the app refused, with `"no_answer": true` when no answer came back); `pid()` returns the app's launchd pid without
    starting it, or None when it is not running or cannot be read."""

    # A restart between the send and the pid read leaves the new process unconfirmed: the send is tried once more.
    ATTEMPTS = 2

    def __init__(self, send, pid):
        self._send_hook = send
        self._pid = pid
        # The app process the run turned off, so a restarted one is noticed. None with `confirmed` set means the pid could
        # not be read, and every case sends `off` again.
        self.confirmed_pid = None
        self.confirmed = False
        # Every app process an `off` of the run may have reached, whatever the answer said (it may have been applied before a
        # failure or a restart), and whether one went out while no pid could be read: `finish` turns those back on.
        self.reached_pids = set()
        self.reached_unknown = False
        self.events = []

    def start(self):
        """At the start of the run. Returns "" or the problem; a problem means the run must not start."""
        return self._turn_off("start of the run")

    def before_case(self):
        """Before each case: sends `off` again when the app's process is not the one confirmed. Reads only the pid
        otherwise. Returns "" or the problem; a problem means the case must not run."""
        if self.confirmed and self.confirmed_pid is not None and self._pid() == self.confirmed_pid:
            return ""
        if self.confirmed_pid is not None:
            why = "the app restarted"
        else:
            why = "the app's pid cannot be read" if self.confirmed else "no confirmation yet"
        return self._turn_off(why)

    def finish(self):
        """At the end of the run: turns posting back on in any process an `off` of the run may have reached. Returns "" or
        the problem."""
        if not self.reached_pids and not self.reached_unknown:
            return ""
        pid = self._pid()
        if not self.reached_unknown and (pid is None or pid not in self.reached_pids):
            # The app quit, or launchd started a process no `off` reached: it posts already.
            self._forget()
            return ""
        answer = self._send("on")
        self.events.append({"to": "on", "why": "end of the run", "answer": answer})
        self._forget()
        if not isinstance(answer, dict) or "error" in answer or answer.get("posting") == OFF_FOR_TESTS:
            reason = answer.get("error", answer) if isinstance(answer, dict) else answer
            return f"the app did not turn its notifications back on at the end of the run: {reason}"
        return ""

    def _forget(self):
        self.confirmed, self.confirmed_pid = False, None
        self.reached_pids, self.reached_unknown = set(), False

    def _send(self, state):
        """The hook's answer; a send that raises (a helper that hung past its time limit) is an error answer."""
        try:
            return self._send_hook(state)
        except Exception as error:  # noqa: BLE001 - any failure of the send is the app not confirming
            return {"error": f"{type(error).__name__}: {error}", "no_answer": True}

    def _turn_off(self, why):
        problem = ""
        for attempt in range(self.ATTEMPTS):
            before = self._pid()
            answer = self._send("off")
            after = self._pid()
            if may_have_turned_off(answer):
                # The send starts the app when it is not running, so `after` names the process it reached unless no pid
                # can be read; `before` may be the one it reached when the app restarted meanwhile.
                self.reached_pids.update(pid for pid in (before, after) if pid is not None)
                if after is None:
                    self.reached_unknown = True
            self.events.append({"to": "off", "why": why if attempt == 0 else f"{why}, again", "answer": answer})
            if not isinstance(answer, dict) or "error" in answer or answer.get("posting") != OFF_FOR_TESTS:
                reason = answer.get("error", answer) if isinstance(answer, dict) else answer
                self.confirmed, self.confirmed_pid = False, None
                return (f"the app did not confirm that its notifications are off for the run ({why}): {reason}; no case that "
                        "can make a session wait on the person runs without it")
            if before == after:
                self.confirmed, self.confirmed_pid = True, after
                return ""
            problem = f"the app restarted while its notifications were turned off ({why}): pid {before} then {after}"
        self.confirmed, self.confirmed_pid = False, None
        return problem

    def summary(self):
        """One line for the text report, or "" when nothing was sent."""
        if not self.events:
            return ""
        sends = ", ".join(f"{event['to']} ({event['why']})" for event in self.events)
        return f"notifications: turned off for the run through the app's dev-notifications hook: {sends}"
