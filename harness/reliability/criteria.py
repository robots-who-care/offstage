"""The criteria harness/reliability.zsh judges, as pure functions over the facts a run collected:

- sigkill: a SIGKILL of the app with 3 sessions leaves 0 Offstage WebContent processes after 5 s, and after a reconnect
  (Claude Code's /mcp starts a new offstage-mcp on the same session) the next call relaunches the app, within 20 s of the
  kill, with logins intact (a persistent cookie set before the kill is sent after it).
- contention: session B's p95 over 50 read-text calls stays at most 250 ms and at most 2x its solo p95 while session A loops
  read snapshot on the corpus Wikipedia page.
- attended: a 5-minute screen lock and a sleep and wake, after which every session answers and
  `notifyutil -g com.apple.sessionagent.shieldWindowIsShowing` reads 0; a result counts for 7 days.

Each judge returns a list of checks, {"name", "pass", "detail"}; a case passes when all its checks do. Nothing here touches
the app, so harness/reliability/test_criteria.py runs it with stand-in facts."""

from stats import summarize

WEB_CONTENT_GONE_S = 5  # SIGKILL of the app leaves 0 Offstage WebContent processes after this many seconds
RECONNECT_BOUND_S = 20  # the first successful call after the kill, from the kill: launchd's relaunch, with no throttle
P95_CEILING_MS = 250  # session B's p95 over its read-text calls while A reads snapshots
P95_SOLO_RATIO = 2.0  # and at most this multiple of B's solo p95
B_CALLS = 50
ATTENDED_LOCK_MIN_S = 300  # a 5-minute lock
ATTENDED_SLEEP_MIN_S = 20  # a sleep the script can tell from a pause: wall clock minus uptime clock
RESULT_MAX_AGE_DAYS = 7  # harness/check.zsh accepts an attended result at most this old
INVARIANTS = ("never-active", "no-window-on-display", "frontmost-unchanged")


def check(name, passed, detail=""):
    return {"name": name, "pass": bool(passed), "detail": detail}


def case_passed(checks):
    return bool(checks) and all(item["pass"] for item in checks)


def classify_restoration(url, text, expected_url, is_error):
    """How a session looked on its first answered call after the app's relaunch, from the read reply's url (its untrusted
    block) and whole text: "restored" when it names the page the session had; "empty" when it is a clean answer on no page
    (about:blank, or no url): the session came back as a new one, since the app writes its sessions' records only when it
    quits and a SIGKILL gives it no chance; "error" for a tool error or no reply; "other" for a clean answer on some other
    page, which no session of this run should show."""
    if is_error or text is None:
        return "error"
    if expected_url and (url == expected_url or expected_url in text):
        return "restored"
    if url in (None, "", "about:blank"):
        return "empty"
    return "other"


def problem_checks(facts):
    """A failed check naming `facts["problem"]` (a kill refused, a corpus without its page, a setup step that failed), so the
    report says why before the checks that could not pass without it; none when there is no problem."""
    problem = facts.get("problem")
    return [check("the case ran its steps", False, problem)] if problem else []


def judge_invariants(findings):
    """The invisibility invariants (harness/e2e/invariants.py Finding dicts): none violated. An attributed or logged
    frontmost change (1Password, a permission prompt, the person switching apps) does not fail, as in e2e.zsh."""
    by_name = {finding["name"]: finding for finding in findings}
    checks = []
    for name in INVARIANTS:
        finding = by_name.get(name)
        if finding is None:
            checks.append(check(f"invariant {name}", False, "not judged"))
        else:
            checks.append(check(f"invariant {name}", finding["status"] != "violated",
                                f"{finding['status']}: {finding['detail']}" if finding["detail"] else finding["status"]))
    return checks


def judge_sigkill(facts, reconnect_bound_s=RECONNECT_BOUND_S, gone_after_s=WEB_CONTENT_GONE_S):
    """`facts`: problem (why the case stopped early, if it did), app_killed (the app's pid ended), pid_before, pid_after (the
    relaunched app's pid or None), web_content_before (the pids the app had), web_content_alive (the pids of those still
    WebContent `gone_after_s` seconds after the kill), helpers (per helper: session, reconnect ("mcp": a new offstage-mcp on
    the session, as /mcp starts one, with its own initialize; "relay": the old helper, whose relay reconnects on its own),
    handshake_ok (mcp only), answered_after_s or None, retryable_errors, timed_out, reply_is_error, restoration
    ("restored", "empty", "error" or "other"), usable_after (a navigate worked afterward)), relaunch_notifications_problem
    (the relaunched app would not turn its notifications off for the run), login (persistent_cookie_kept True or False, or
    None when the case could not test it), invariants (Finding dicts)."""
    helpers = facts.get("helpers") or []
    checks = problem_checks(facts) + [
        check("the app's own pid was SIGKILLed and ended", facts.get("app_killed") is True, f"pid {facts.get('pid_before')}"),
        check("the run had 3 sessions, each on a page, before the kill", len(helpers) == 3 and facts.get("sessions_before") == 3,
              f"{len(helpers)} helpers, {facts.get('sessions_before')} sessions listed"),
        check("at least one WebContent process existed before the kill, so the check below means something",
              bool(facts.get("web_content_before")), f"{len(facts.get('web_content_before') or [])} processes"),
        check(f"0 Offstage WebContent processes {gone_after_s} s after the kill", not facts.get("web_content_alive"),
              f"still WebContent: {facts.get('web_content_alive')}"),
        check("launchd relaunched the app under a new pid on the helpers' calls",
              facts.get("pid_after") is not None and facts.get("pid_after") != facts.get("pid_before"),
              f"{facts.get('pid_before')} -> {facts.get('pid_after')}"),
        check("the /mcp reconnect was played: a new offstage-mcp on a session of the run",
              any(helper.get("reconnect") == "mcp" for helper in helpers),
              f"{[helper.get('reconnect') for helper in helpers]}"),
        check("the relaunched app turned its notifications off for the run", not facts.get("relaunch_notifications_problem"),
              facts.get("relaunch_notifications_problem") or ""),
    ]
    for index, helper in enumerate(helpers, 1):
        after = helper.get("answered_after_s")
        how = "after /mcp started a new offstage-mcp" if helper.get("reconnect") == "mcp" else "after its relay reconnected"
        label = f"helper {index}"
        if helper.get("reconnect") == "mcp":
            checks.append(check(f"{label}: the new offstage-mcp's initialize was answered", helper.get("handshake_ok") is True,
                                f"after {helper.get('handshake_answered_after_s')} s"))
        checks.append(check(f"{label}: its next call succeeded {how}, within {reconnect_bound_s} s of the kill, with no tool error",
                            after is not None and after <= reconnect_bound_s and not helper.get("timed_out")
                            and not helper.get("reply_is_error"),
                            f"{after} s, {helper.get('retryable_errors')} retryable errors, timed out: {helper.get('timed_out')}, "
                            f"tool error: {helper.get('reply_is_error')}"))
        checks.append(check(f"{label}: the session came back on its own page or empty, never on another page",
                            helper.get("restoration") in ("restored", "empty"), f"{helper.get('restoration')}"))
        checks.append(check(f"{label}: the session works afterward (a navigate answered)", helper.get("usable_after") is True,
                            f"{helper.get('usable_after')}"))
    login = facts.get("login") or {}
    checks.append(check("logins intact: the persistent cookie set before the kill is sent after the relaunch",
                        login.get("persistent_cookie_kept") is True, f"{login}"))
    return checks + judge_invariants(facts.get("invariants") or [])


def p95_bound_ms(solo_p95_ms, ceiling_ms=P95_CEILING_MS, ratio=P95_SOLO_RATIO):
    """B's p95 must be at most both the ceiling and the ratio times its solo p95; the tighter of the two."""
    return ceiling_ms if solo_p95_ms is None else min(ceiling_ms, ratio * solo_p95_ms)


def judge_contention(facts, calls=B_CALLS):
    """`facts`: problem (why the case stopped early, if it did), solo_ms and loaded_ms (B's latencies in ms, answered calls
    only), b_calls_made, b_unanswered (calls with no reply or a tool error), a_calls, a_unanswered, invariants. Reports both
    bounds separately so a failure says which."""
    solo, loaded = summarize(facts.get("solo_ms") or []), summarize(facts.get("loaded_ms") or [])
    unanswered = (facts.get("b_unanswered") or 0) + (facts.get("a_unanswered") or 0)
    checks = problem_checks(facts) + [
        check(f"session B made {calls} read-text calls while A looped, and {calls} alone", facts.get("b_calls_made") == calls
              and loaded["n"] + (facts.get("b_unanswered") or 0) == calls and solo["n"] == calls,
              f"loaded {loaded['n']} answered + {facts.get('b_unanswered')} unanswered, solo {solo['n']}"),
        check("session A was reading snapshots the whole time (at least one answered call)", (facts.get("a_calls") or 0) >= 1,
              f"{facts.get('a_calls')} calls"),
        check("every call answered, none timed out, none an error", unanswered == 0,
              f"B unanswered {facts.get('b_unanswered')}, A unanswered {facts.get('a_unanswered')}"),
    ]
    loaded_p95, solo_p95 = loaded["p95_ms"], solo["p95_ms"]
    checks.append(check(f"B's p95 under load is at most {P95_CEILING_MS} ms",
                        loaded_p95 is not None and loaded_p95 <= P95_CEILING_MS, f"{loaded_p95} ms"))
    checks.append(check(f"B's p95 under load is at most {P95_SOLO_RATIO:g}x its solo p95",
                        loaded_p95 is not None and solo_p95 is not None and loaded_p95 <= P95_SOLO_RATIO * solo_p95,
                        f"{loaded_p95} ms against {solo_p95} ms solo (bound {p95_bound_ms(solo_p95):.1f} ms)"))
    return checks + judge_invariants(facts.get("invariants") or [])


def judge_attended(mode, facts):
    """`facts`: duration_s (lock: from the first reading of the shield key as locked to the last; sleep: the wall clock
    minus the uptime clock between the person's two Enters), answers_during and calls_during (lock only: reads made while
    the shield key read locked), page_created_while_locked (lock only: a new session loaded a page while locked, the
    precondition of WebKit bug 44801, with page_while_locked its details), sessions_after_ok (each session answered after
    the unlock or wake), notifyutil (the reading as an int or None), person_confirmed (the person said it really locked or
    slept), invariants."""
    minimum = ATTENDED_LOCK_MIN_S if mode == "lock" else ATTENDED_SLEEP_MIN_S
    clocks = "the shield key's readings" if mode == "lock" else "the script's clocks"
    checks = [
        check(f"the person confirmed the Mac really {'locked' if mode == 'lock' else 'slept'}", facts.get("person_confirmed") is True),
        check(f"it stayed {'locked' if mode == 'lock' else 'asleep'} at least {minimum} s by {clocks}",
              (facts.get("duration_s") or 0) >= minimum, f"{facts.get('duration_s')} s"),
        check("every session answered after the unlock or wake", facts.get("sessions_after_ok") is True,
              f"{facts.get('sessions_after')}"),
        check("notifyutil reads 0 for com.apple.sessionagent.shieldWindowIsShowing after the unlock", facts.get("notifyutil") == 0,
              f"{facts.get('notifyutil')}"),
    ]
    if mode == "lock":
        checks.append(check("reads made while the screen was locked all answered", (facts.get("calls_during") or 0) > 0
                            and facts.get("answers_during") == facts.get("calls_during"),
                            f"{facts.get('answers_during')} of {facts.get('calls_during')}"))
        checks.append(check("a new session loaded a page while the screen was locked (the precondition of WebKit bug 44801)",
                            facts.get("page_created_while_locked") is True, f"{facts.get('page_while_locked')}"))
    return checks + judge_invariants(facts.get("invariants") or [])


def build_report(cases, started_at, finished_at, extra=None):
    """The results JSON: each case's checks and timings, and the run's pass (every case passed)."""
    document = {
        "version": 1,
        "started_at": started_at,
        "finished_at": finished_at,
        "cases": [{**case, "pass": case_passed(case["checks"])} for case in cases],
    }
    document["pass"] = bool(document["cases"]) and all(case["pass"] for case in document["cases"])
    document.update(extra or {})
    return document
