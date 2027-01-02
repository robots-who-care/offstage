"""The automatic half of harness/reliability.zsh: the SIGKILL case and the contention case, against the real app.

`Run` holds what both share: the client code (scripts/e2e/mcp_relay_scenarios), the window sampler, the abort flag and the
sessions started. The cases return facts for harness/reliability/criteria.py to judge; they never judge themselves."""

import json
import os
import signal
import threading
import time
import uuid

import criteria
import stats

NAV_PAGE = "/nav-target.html"
COOKIE_NAME = "ofs_reliability_login"
COOKIE_SETTLE_S = 1.0  # past the change flush (about 60 ms) and short of WebKit's own write delay (2 s): only Offstage's flush counts
APP_RUN_BEFORE_KILL_S = 11  # the app has run past launchd's 10 s throttle, so the relaunch is immediate
CALL_TIMEOUT_S = 15  # a call with no answer in this long is a timeout
WARMUP_CALLS = 3  # reads before the timed ones, not counted


class RunAborted(Exception):
    """A window of Offstage appeared on a display: the run stops, judged failed."""


class Run:
    """What the cases share. `keeper` (the runner's `CaseSessions`) ends sessions as the e2e runner does, and `notifications`
    (the e2e runner's NotificationOptOut) turns posting off in a relaunched app; both may be None in tests."""

    def __init__(self, scenarios, invariants_module, sampler, label, abort, keeper=None, notifications=None):
        self.scenarios = scenarios
        self.invariants = invariants_module
        self.sampler = sampler
        self.label = label
        self.abort = abort
        self.keeper = keeper
        self.notifications = notifications
        self.sessions = []
        self.app_pids = set()
        self.helpers = []
        scenarios.Helper.session_observers.append(self.sessions.append)

    def check_abort(self):
        if self.abort.is_set():
            raise RunAborted("an Offstage window appeared on a display")

    def note_pid(self):
        pid = self.invariants.app_pid(self.label)
        if pid:
            self.app_pids.add(pid)
        return pid

    def helper(self, handshake=True, **options):
        """A new helper, with its handshake done unless `handshake` is False (the caller times it itself)."""
        helper = self.scenarios.Helper(**options)
        self.helpers.append(helper)
        if handshake:
            helper.handshake()
            self.note_pid()
        return helper

    def stop_helpers(self):
        for helper in self.helpers:
            helper.stop()
        self.helpers = []

    def end_sessions(self, sessions):
        """Ends `sessions` now through the keeper (deferred when the app is down); nothing without a keeper."""
        return self.keeper.end_case(sessions) if self.keeper is not None else None

    def mark_ended(self, session):
        """`session` was ended by the app itself (forgetting its profile ends it), so the keeper skips it."""
        if self.keeper is not None:
            self.keeper.mark_ended(session)

    def relaunched(self):
        """After a relaunch: the notification opt-out in the new process. Returns "" or the problem."""
        return self.notifications.before_case() if self.notifications is not None else ""

    def findings(self, delta, problem, mark):
        samples = self.sampler.since(mark)
        return [finding.as_dict() for finding in self.invariants.evaluate_delta(delta, problem, samples, frozenset(self.app_pids))]


def body_text(reply):
    """The first text block of a tools/call reply, or ''."""
    content = ((reply or {}).get("result") or {}).get("content") or [{}]
    return content[0].get("text", "")


def is_answer(reply):
    """A reply that came from the app: a result, whether or not the tool reported an error."""
    return bool(reply) and "result" in reply


def is_clean_answer(reply):
    return is_answer(reply) and not reply["result"].get("isError")


def timed_call(helper, tool, arguments, timeout=CALL_TIMEOUT_S):
    """(milliseconds, reply or None). None is a timeout."""
    started = time.monotonic()
    reply = helper.call(tool, arguments, timeout=timeout)
    return (time.monotonic() - started) * 1000, reply


# MARK: SIGKILL


def sigkill_case(run, tag=None, reconnect_bound_s=criteria.RECONNECT_BOUND_S):
    """Three helpers, each with a session on a fixture page (one on a named profile with a saved login); SIGKILL of the app's own
    pid, read from this run's launchd job; then the profile's helper is replaced by a new offstage-mcp on the same session
    with a fresh initialize, as Claude Code's /mcp does, while the other two keep their helpers, whose relays reconnect on
    their own; each session's next call; the old WebContent pids 5 s after the kill. The counters are read at the start and
    just before the kill in the first process, and at the end in the relaunched one (`CounterSegments`)."""
    scenarios, invariants = run.scenarios, run.invariants
    skeleton = scenarios.fixture_server()
    tag = tag or f"{int(time.time() * 1000) % 10**9}"
    profile = f"e2e-reliability-{tag}"
    on_profile = {"persistent": True, "arguments": ("--profile", profile)}
    value = uuid.uuid4().hex[:16]
    page = f"{skeleton.ORIGIN}{NAV_PAGE}"
    facts = {"helpers": [], "login": {}, "profile": profile}
    helpers, session = [], None
    mark = run.sampler.mark()
    try:
        helpers.append(run.helper(**on_profile))  # starts the app when it is not running
        session = helpers[0].session
        pid = run.note_pid()
        segments = invariants.CounterSegments(invariants.read_counters(scenarios.HELPER), pid)
        helpers += [run.helper(), run.helper()]
        for index, helper in enumerate(helpers):
            opened = helper.call("navigate", {"url": f"{page}?client={index}"}, timeout=60)
            if not is_clean_answer(opened):
                facts.setdefault("setup_errors", []).append((body_text(opened) or str(opened))[:200])
        cookie_url = f"{skeleton.ORIGIN}/api/set-cookie?name={COOKIE_NAME}&value={value}&max_age=86400"
        helpers[0].call("navigate", {"url": cookie_url}, timeout=60)
        seen = helpers[0].call("navigate", {"url": f"{skeleton.ORIGIN}/api/cookies"}, timeout=60)
        read = skeleton.ReadReply(helpers[0].call("read", {"mode": "text"}, timeout=60))
        facts["login"]["cookie_seen_before"] = is_clean_answer(seen) and value in read.body
        helpers[0].call("navigate", {"url": f"{page}?client=0"}, timeout=60)
        time.sleep(COOKIE_SETTLE_S)
        run.check_abort()

        launchd_pid = scenarios.app_pid_from_launchd()
        status_pid = (scenarios.app_status() or {}).get("appPID")
        if launchd_pid is None or launchd_pid != status_pid:
            facts["problem"] = f"the launchd job's pid {launchd_pid} is not the app's own pid {status_pid}; nothing was killed"
            return facts
        run.app_pids.add(launchd_pid)
        time.sleep(max(0, APP_RUN_BEFORE_KILL_S - scenarios.elapsed_seconds(launchd_pid)))
        listed = {s["claudeSessionID"] for s in (scenarios.app_status() or {}).get("sessions", [])}
        facts["sessions_before"] = sum(1 for helper in helpers if helper.session in listed)
        before_pids = scenarios.app_web_content_pids()
        facts["web_content_before"] = before_pids
        facts["pid_before"] = launchd_pid
        reading = invariants.read_counters(scenarios.HELPER)
        # The pid was matched before a wait of up to 11 s and three calls of the helper binary: match it again at the last
        # moment, so a process that ended meanwhile (or a reused pid) is never signaled.
        again = scenarios.app_pid_from_launchd()
        if again != launchd_pid or not scenarios.process_exists(launchd_pid):
            facts["problem"] = (f"the app's pid {launchd_pid} was not the launchd job's running pid just before the kill "
                                f"(now {again}); nothing was killed")
            return facts
        segments.announce_quit(reading, launchd_pid)  # the kill ends this process's counters

        os.kill(launchd_pid, signal.SIGKILL)  # only the app's own pid, from its launchd job, matched just now
        killed_at = time.monotonic()
        facts["app_killed"] = scenarios.wait_until(lambda: not scenarios.process_exists(launchd_pid), timeout=3, interval=0.001)
        # Claude Code's /mcp: the old offstage-mcp goes and a new one starts on the same session, with its own initialize.
        helpers[0].stop()
        reconnected = [run.helper(handshake=False, session=session, **on_profile), helpers[1], helpers[2]]
        results = [None] * len(reconnected)
        deadline = killed_at + reconnect_bound_s + 15

        def reconnect(index, helper, fresh):
            errors, reply, answered, initialized = 0, None, None, None
            if fresh:
                initialized = helper.handshake()  # the new relay holds it until the relaunched app answers
            handshake_after = time.monotonic() - killed_at
            while time.monotonic() < deadline and not run.abort.is_set():
                reply = helper.call("read", {"mode": "text"}, timeout=45)
                if is_answer(reply):
                    answered = time.monotonic() - killed_at
                    break
                if reply and "error" in reply:
                    errors += 1
                time.sleep(0.25)
            read = skeleton.ReadReply(reply) if answered is not None else None
            results[index] = {"session": helper.session, "reconnect": "mcp" if fresh else "relay",
                              "answered_after_s": None if answered is None else round(answered, 2),
                              "retryable_errors": errors, "timed_out": answered is None,
                              "reply_is_error": bool(read and read.is_error),
                              "restoration": criteria.classify_restoration(read and read.url, read and read.text,
                                                                           f"{page}?client={index}", read is None or read.is_error),
                              "reply_head": read.text[:160] if read else ""}
            if fresh:
                results[index]["handshake_ok"] = is_clean_answer(initialized)
                results[index]["handshake_answered_after_s"] = round(handshake_after, 2)

        threads = [threading.Thread(target=reconnect, args=(i, h, i == 0)) for i, h in enumerate(reconnected)]
        [t.start() for t in threads]
        time.sleep(max(0, killed_at + criteria.WEB_CONTENT_GONE_S - time.monotonic()))
        facts["web_content_alive"] = [p for p in before_pids if scenarios.is_web_content(p)]
        [t.join() for t in threads]
        run.check_abort()
        facts["helpers"] = results
        facts["pid_after"] = run.note_pid()
        if not facts["pid_after"]:
            # A call now would start the app without the notification opt-out in it.
            facts["problem"] = "the app was not running after the helpers' reconnects"
            return facts
        facts["relaunch_notifications_problem"] = run.relaunched()
        if facts["relaunch_notifications_problem"]:
            facts["problem"] = f"the relaunched app: {facts['relaunch_notifications_problem']}"
            return facts

        for index, (helper, result) in enumerate(zip(reconnected, results)):
            # skeleton.Reply reads a timeout or a JSON-RPC error as no tool error, so the raw reply is judged here.
            result["usable_after"] = is_clean_answer(helper.call("navigate", {"url": f"{page}?after={index}"}, timeout=60))
        # The login through the new offstage-mcp, as the person's next call after /mcp would see it.
        reconnected[0].call("navigate", {"url": f"{skeleton.ORIGIN}/api/cookies"}, timeout=60)
        read = skeleton.ReadReply(reconnected[0].call("read", {"mode": "text"}, timeout=60))
        facts["login"]["persistent_cookie_kept"] = COOKIE_NAME in read.body and value in read.body
        facts["login"]["server_saw"] = read.body.strip()[:120].replace(value, "<value>")

        pid_end = run.note_pid()  # None when the app is down: no reading then, since one would start it
        segments.finish(invariants.read_counters(scenarios.HELPER) if pid_end else None, pid_end)
        delta, problem = segments.result()
        if pid_end and facts["pid_after"] and pid_end != facts["pid_after"]:
            # The open segment began with the relaunch, a process CounterSegments has no pid for: a second restart here
            # would put two processes' counters in one segment.
            delta, problem = None, (f"the app restarted again after the relaunch (pid {facts['pid_after']} -> {pid_end}), "
                                    "so its counters cannot be compared")
        facts["invariants"] = run.findings(delta, problem, mark)
        return facts
    finally:
        run.stop_helpers()
        # The sessions of helpers 2 and 3 end before the quit below, which would write their records (and the next launch
        # would bring them back into the person's menu); the profile's session ends as its profile is forgotten.
        run.end_sessions([helper.session for helper in helpers[1:]])
        facts["cleanup"] = forget_profile(run, session, profile)


def forget_profile(run, session, profile):
    """Removes the run's profile entry and store folder: a fresh session on the profile asks the app to forget it, the app quits
    (it holds the store until then) and the folder goes. Returns what happened."""
    scenarios = run.scenarios
    if session is None:
        return {}
    try:
        cleaner = run.helper(session=session, persistent=True, arguments=("--profile", profile))
        store = scenarios.dev_forget_profile_store(cleaner.session)
        cleaner.stop()
        if not (isinstance(store, dict) and "error" in store):
            run.mark_ended(session)  # the app ends the session as it forgets the profile
        _, exited = scenarios.dev_quit_and_wait()
        if exited and isinstance(store, str):
            scenarios.delete_store(store)
        return {"store_deleted": exited and not (isinstance(store, str) and scenarios.store_folders(store))}
    except Exception as error:  # noqa: BLE001 - cleanup must not hide the case's own facts
        return {"store_deleted": False, "error": f"{type(error).__name__}: {error}"}


# MARK: Contention


def contention_case(run, calls=criteria.B_CALLS):
    """B reads text on a fixture `calls` times alone, then again while A loops read snapshot on the corpus Wikipedia page.
    Every timed call is recorded; a reply that is missing (a timeout) or a tool error counts as unanswered."""
    scenarios, invariants = run.scenarios, run.invariants
    skeleton = scenarios.fixture_server()
    wikipedia = next((url for page_id, url in skeleton.ensure_corpus_server() if page_id == "wikipedia"), None)
    facts = {"solo_ms": [], "loaded_ms": [], "b_calls_made": 0, "b_unanswered": 0, "a_calls": 0, "a_unanswered": 0,
             "a_snapshot_ms": []}
    if wikipedia is None:
        facts["problem"] = "the corpus has no wikipedia page, so session A has nothing to read"
        return facts
    mark = run.sampler.mark()
    pid = run.note_pid()
    reading = invariants.read_counters(scenarios.HELPER)
    a, b = run.helper(), run.helper()
    try:
        facts["a_page_ok"] = is_clean_answer(a.call("navigate", {"url": wikipedia}, timeout=90))
        facts["b_page_ok"] = is_clean_answer(b.call("navigate", {"url": f"{skeleton.ORIGIN}{NAV_PAGE}?client=b"}, timeout=60))
        for _ in range(WARMUP_CALLS):
            timed_call(b, "read", {"mode": "text"})
            timed_call(a, "read", {"mode": "snapshot"}, timeout=60)

        def b_calls(into):
            for _ in range(calls):
                run.check_abort()
                elapsed, reply = timed_call(b, "read", {"mode": "text"})
                facts["b_calls_made"] += 1 if into is facts["loaded_ms"] else 0
                if is_clean_answer(reply):
                    into.append(elapsed)
                elif into is facts["loaded_ms"]:
                    facts["b_unanswered"] += 1

        b_calls(facts["solo_ms"])
        stop, started = threading.Event(), threading.Event()

        def a_loop():
            while not stop.is_set() and not run.abort.is_set():
                elapsed, reply = timed_call(a, "read", {"mode": "snapshot"}, timeout=60)
                if is_clean_answer(reply):
                    facts["a_calls"] += 1
                    facts["a_snapshot_ms"].append(round(elapsed))
                else:
                    facts["a_unanswered"] += 1
                started.set()

        loop = threading.Thread(target=a_loop)
        loop.start()
        try:
            started.wait(60)  # B is timed only while A's snapshots are running
            b_calls(facts["loaded_ms"])
        finally:
            stop.set()
            loop.join(120)
        run.check_abort()
        after = invariants.read_counters(scenarios.HELPER)
        facts["invariants"] = [finding.as_dict() for finding in invariants.evaluate(
            reading, after, run.sampler.since(mark), frozenset(run.app_pids | ({pid} if pid else set())))]
        facts["solo"] = stats.summarize(facts["solo_ms"])
        facts["loaded"] = stats.summarize(facts["loaded_ms"])
        return facts
    finally:
        run.stop_helpers()
