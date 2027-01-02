"""The idle suite: what a page costs while nobody drives it, and how it gets back to that (M3).

Implemented: idle-hosting-switch (ofs-3jg.3); idle-suspend, idle-paused-by-call and idle-paused-by-handoff (the idle
timer, ofs-3jg.4, and its tier 1, ofs-3jg.5). idle-unload-restore is listed without a function (None) and reports as
unimplemented until its task (tier 2, ofs-3jg.8) adds one.

idle-hosting-switch switches a session between live and hidden hosting with `offstage-mcp --dev-hosting`, which only a
dev-signed app answers. The idle cases shorten the session's tier 1 to a few seconds with `offstage-mcp --dev-idle`
(also dev-signed apps only; the setting is the session's own, so the cases stay session-local) and read the session's
`idle` section of `status --json`: the clock's state, why it is paused, the next tier and when, and the last tier 1 with
each page's switch. Process states and footprints come from `offstage-mcp status --json`, the app's own source (WebKit's
process snapshot); never footprint(1). The runner's invariants (no window on a display, no activation, no frontmost
change) are checked around each case as for every suite.
"""

import json
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from skeleton import ORIGIN, ReadReply, Reply, ensure_fixture_server  # noqa: E402

# loop=0: no frame loop at the load, so the hidden page asks for no animation frame and the app's going live on demand
# (ofs-57v.15) leaves the new session hidden until the case switches it.
PAGE = f"{ORIGIN}/hosting-switch.html?case=idle-hosting-switch&loop=0"
TITLE = "Hosting switch"
SUSPEND_LIMIT = 30  # seconds from the switch back to hidden until the page's process must be suspended
POLL_INTERVAL = 0.5
# A live page renders animation frames and a hidden one none. With the display awake it reads about 60 fps; with the
# display asleep the app's pages read about 30 fps (measured 2027-01-01), so the bar is that frames run, not a rate.
MINIMUM_FPS = 20
SCROLL_Y = 3000  # the fixture is tall enough; the replacement must bring the page back to it


def evaluate(helper, script, **arguments):
    return ReadReply(helper.call("evaluate", {"script": script, **arguments}, timeout=60))


def number(body):
    """An evaluate result read as a number, or None."""
    try:
        value = json.loads(body)
    except ValueError:
        return None
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def switch_hosting(ctx, helper, mode):
    """`--dev-hosting <mode>` for the helper's session; returns the app's per-tab switch reports."""
    answer = ctx.scenarios.dev_hosting(helper.session, mode)
    if "dev hooks are disabled" in answer.get("error", ""):
        ctx.skip("the app is not signed for development, so the hosting hook is off")
    ctx.expect("error" not in answer and answer.get("hosting") == mode, f"--dev-hosting {mode} answered {answer}")
    return answer.get("switches", [])


def browser_status(ctx, session):
    """The session's browser section and the app's footprint section of `status --json`."""
    report = ctx.scenarios.status_report(windows=False)
    ctx.expect(report is not None, "status --json was not answered")
    record = next((s for s in report.get("sessions", []) if s.get("claude_session_id") == session), None)
    ctx.expect(record is not None and record.get("browser"), f"status --json has no browser for the session: {record}")
    return record["browser"], report.get("app", {}).get("footprint", {})


def web_content(ctx, browser):
    processes = [p for p in browser.get("processes", []) if p.get("role") == "web-content"]
    ctx.expect(len(processes) == 1, f"expected one web content process for the session's one tab: {processes}")
    return processes[0]


def snapshot(browser, app_footprint, process):
    return {"hosting": browser.get("hosting"), "pid": process.get("pid"), "state": process.get("state"),
            "process_footprint_mb": process.get("footprint_mb"), "browser_footprint_mb": browser.get("footprint_mb"),
            "app_total_footprint_mb": app_footprint.get("total_footprint_mb")}


def page_rendering(ctx, helper):
    """The page's own measurement over one second: its animation-frame rate and visibility."""
    reply = evaluate(helper, "return await window.__hs.fps(1000)", world="page")
    ctx.expect(not reply.is_error, f"the frame-rate script failed: {reply.text[:300]}")
    return json.loads(reply.body)


def idle_hosting_switch(ctx):
    """ofs-3jg.3: a page switched live renders (visible, frames running at 20 fps or more); switched back to hidden it reports hidden and
    its web content process is suspended within 30 s, with the footprint recorded before and after."""
    ensure_fixture_server()
    helper = ctx.helper()
    opened = Reply(helper.call("navigate", {"url": PAGE}, timeout=60))
    ctx.expect(not opened.is_error and opened.title == TITLE, f"the fixture did not load: {opened.text[:300]}")
    browser, app = browser_status(ctx, helper.session)
    ctx.expect(browser.get("hosting") == "hidden", f"a new session is not hidden: {browser.get('hosting')}")
    hidden_before = snapshot(browser, app, web_content(ctx, browser))
    ctx.record(hidden_before=hidden_before)

    to_live = switch_hosting(ctx, helper, "live")
    ctx.record(to_live=to_live)
    ctx.expect(len(to_live) == 1 and to_live[0].get("to") == "live", f"--dev-hosting live moved {to_live}")
    rendering = page_rendering(ctx, helper)
    ctx.record(live_page_measure=rendering)
    ctx.expect(rendering.get("visibility") == "visible", f"the live page reports {rendering.get('visibility')}")
    ctx.expect(rendering.get("fps", 0) >= MINIMUM_FPS, f"the live page renders at {rendering.get('fps', 0):.1f} fps")
    browser, app = browser_status(ctx, helper.session)
    ctx.expect(browser.get("hosting") == "live", f"status says {browser.get('hosting')} after --dev-hosting live")
    live = snapshot(browser, app, web_content(ctx, browser))
    ctx.record(live=live)
    ctx.expect(live["state"] != "suspended", f"a live page's process is {live['state']}")
    scrolled = evaluate(helper, "scrollTo(0, y); return scrollY", arguments={"y": SCROLL_Y}, world="page")
    ctx.expect(not scrolled.is_error and number(scrolled.body) == SCROLL_Y, f"the page did not scroll: {scrolled.text[:300]}")

    to_hidden = switch_hosting(ctx, helper, "hidden")
    switched_at = time.monotonic()
    ctx.record(to_hidden=to_hidden)
    ctx.expect(len(to_hidden) == 1 and to_hidden[0].get("method") == "replaced" and to_hidden[0].get("willSuspend"),
               f"--dev-hosting hidden did not replace the view: {to_hidden}")
    ctx.expect(to_hidden[0].get("scrollY") == SCROLL_Y and to_hidden[0].get("scrollRestored") is True,
               f"the replacement did not restore the scroll position: {to_hidden}")
    visibility = evaluate(helper, "return document.visibilityState", world="page")
    ctx.expect(not visibility.is_error and visibility.body == '"hidden"', f"the page reports {visibility.body!r} after going hidden")
    restored = evaluate(helper, "return scrollY", world="page")
    ctx.record(scroll_after=restored.body)
    ctx.expect(not restored.is_error and number(restored.body) == SCROLL_Y, f"the page reads back scrollY {restored.body!r}")
    seen = []
    while True:
        browser, app = browser_status(ctx, helper.session)
        process = web_content(ctx, browser)
        if not seen or seen[-1] != process.get("state"):
            seen.append(process.get("state"))
        if process.get("state") == "suspended":
            break
        if time.monotonic() - switched_at >= SUSPEND_LIMIT:
            ctx.record(states_seen=seen, hidden_after=snapshot(browser, app, process))
            ctx.expect(False, f"the page's process was not suspended within {SUSPEND_LIMIT} s (states seen: {seen})")
        time.sleep(POLL_INTERVAL)
    hidden_after = snapshot(browser, app, process)
    ctx.record(hidden_after=hidden_after, states_seen=seen, seconds_to_suspended=round(time.monotonic() - switched_at, 2))
    ctx.expect(browser.get("hosting") == "hidden", f"status says {browser.get('hosting')} after --dev-hosting hidden")
    ctx.expect(hidden_after["pid"] != live["pid"], "the hidden page still runs in the process that was live")


# The idle timer and tier 1 (ofs-3jg.4, ofs-3jg.5).

TIER_ONE_SECONDS = 3  # the shortened tier 1 the idle cases set for their own session
TIER_ONE_SLACK = 30  # seconds past the due time a tier may take: the app's wake is one timer, which a busy Mac may delay
IDLE_PAGE = f"{ORIGIN}/hosting-switch.html?case=idle-suspend&loop=0"
HELD_SECONDS = 8  # how long a case holds the clock (a call in flight, an open handoff): well past the shortened tier 1


def idle_setting(ctx, helper, spec):
    """`--dev-idle <spec>` for the helper's session; returns its idle state as the app answers it."""
    answer = ctx.scenarios.dev_idle(helper.session, spec)
    if "dev hooks are disabled" in answer.get("error", ""):
        ctx.skip("the app is not signed for development, so the idle hook is off")
    ctx.expect("error" not in answer and isinstance(answer.get("idle"), dict), f"--dev-idle {spec} answered {answer}")
    return answer["idle"]


def session_status(ctx, session):
    """The session's record in `status --json`."""
    report = ctx.scenarios.status_report(windows=False)
    ctx.expect(report is not None, "status --json was not answered")
    record = next((s for s in report.get("sessions", []) if s.get("claude_session_id") == session), None)
    ctx.expect(record is not None, f"status --json does not list the session {session}")
    return record


def idle_status(ctx, session):
    record = session_status(ctx, session)
    idle = record.get("idle")
    ctx.expect(isinstance(idle, dict), f"status --json shows no idle clock for the session: {sorted(record)}")
    return idle


def wait_for_tier_one(ctx, session, after=None, limit=TIER_ONE_SECONDS + TIER_ONE_SLACK):
    """Polls `status --json` until the session's idle section shows a tier 1 pass (one later than `after`, the `at` of an
    earlier pass); returns the pass and the session's record."""
    deadline = time.monotonic() + limit
    while True:
        record = session_status(ctx, session)
        last = (record.get("idle") or {}).get("last_tier1")
        if last and last.get("at") != after:
            return last, record
        if time.monotonic() >= deadline:
            ctx.record(idle_when_given_up=record.get("idle"))
            ctx.expect(False, f"no idle tier 1 within {limit} s: {record.get('idle')}")
        time.sleep(POLL_INTERVAL)


def reached_at(idle, tier):
    """When the idle section says the current period reached `tier`, or None."""
    return next((row.get("at") for row in (idle or {}).get("reached") or [] if row.get("tier") == tier), None)


def hold_then_shorten(ctx, helper, because):
    """With a call of the session in flight, polls status until the clock shows it paused for `because`, then shortens
    tier 1: the setting keeps a held clock held, so the 3 s period starts only when the hold ends, however long the relay
    took to deliver the call. Returns the setting's answer."""
    deadline = time.monotonic() + 10
    while True:
        idle = idle_status(ctx, helper.session)
        if because in (idle.get("paused_because") or []):
            break
        if time.monotonic() >= deadline:
            ctx.expect(False, f"the clock never showed the hold ({because}): {idle}")
        time.sleep(0.1)
    setting = idle_setting(ctx, helper, str(TIER_ONE_SECONDS))
    ctx.record(idle_setting=setting)
    ctx.expect(setting.get("state") == "paused" and because in (setting.get("paused_because") or []),
               f"the hold ended before tier 1 was shortened (a loaded Mac; run the case alone): {setting}")
    return setting


def open_idle_page(ctx):
    ensure_fixture_server()
    helper = ctx.helper()
    opened = Reply(helper.call("navigate", {"url": IDLE_PAGE}, timeout=60))
    ctx.expect(not opened.is_error and opened.title == TITLE, f"the fixture did not load: {opened.text[:300]}")
    return helper


def idle_suspend(ctx):
    """ofs-3jg.4, ofs-3jg.5: with tier 1 shortened to 3 s, a live page left idle goes back to hidden on its own, in a new
    view whose web content process is suspended within 30 s; status shows when and why, and the next read and click wake
    the page and succeed."""
    helper = open_idle_page(ctx)
    to_live = switch_hosting(ctx, helper, "live")
    ctx.expect(len(to_live) == 1 and to_live[0].get("to") == "live", f"--dev-hosting live moved {to_live}")
    browser, app = browser_status(ctx, helper.session)
    live = snapshot(browser, app, web_content(ctx, browser))
    ctx.record(live=live)
    ctx.expect(browser.get("hosting") == "live", f"status says {browser.get('hosting')} after --dev-hosting live")

    setting = idle_setting(ctx, helper, str(TIER_ONE_SECONDS))
    ctx.record(idle_setting=setting)
    ctx.expect(setting.get("state") == "running" and setting.get("next_tier") == 1
               and (setting.get("timeouts") or {}).get("tier1_s") == TIER_ONE_SECONDS
               and (setting.get("timeouts") or {}).get("source") == "dev", f"the setting did not take: {setting}")
    try:
        last, record = wait_for_tier_one(ctx, helper.session)
        seen_at = time.monotonic()
        ctx.record(last_tier1=last, idle_after=record.get("idle"))
        tabs = last.get("tabs") or []
        ctx.expect(len(tabs) == 1 and tabs[0].get("from") == "live" and tabs[0].get("to") == "hidden",
                   f"tier 1 did not switch the one live page to hidden: {last}")
        ctx.expect(tabs[0].get("method") == "replaced" and tabs[0].get("will_suspend") is True,
                   f"tier 1 did not replace the view so its process can suspend: {tabs[0]}")
        ctx.expect((tabs[0].get("reason") or "").startswith("idle tier 1: "), f"the switch does not say why: {tabs[0]}")
        ctx.expect(last.get("idle_seconds", 0) >= TIER_ONE_SECONDS and not last.get("problem"), f"tier 1's pass: {last}")
        ctx.expect((record.get("idle") or {}).get("next_tier") == 2, f"after tier 1 the next tier is not 2: {record.get('idle')}")
        automatic = (record.get("browser") or {}).get("automatic_switches") or []
        ctx.expect(any((row.get("reason") or "").startswith("idle tier 1: ") for row in automatic),
                   f"the switch is not among the session's automatic switches: {automatic}")

        seen = []
        while True:
            browser, app = browser_status(ctx, helper.session)
            process = web_content(ctx, browser)
            if not seen or seen[-1] != process.get("state"):
                seen.append(process.get("state"))
            if process.get("state") == "suspended":
                break
            if time.monotonic() - seen_at >= SUSPEND_LIMIT:
                ctx.record(states_seen=seen, hidden_after=snapshot(browser, app, process))
                ctx.expect(False, f"the page's process was not suspended within {SUSPEND_LIMIT} s of tier 1 (states seen: {seen})")
            time.sleep(POLL_INTERVAL)
        hidden_after = snapshot(browser, app, process)
        ctx.record(hidden_after=hidden_after, states_seen=seen, seconds_to_suspended=round(time.monotonic() - seen_at, 2))
        ctx.expect(browser.get("hosting") == "hidden", f"status says {browser.get('hosting')} after tier 1")
        ctx.expect(hidden_after["pid"] != live["pid"], "the hidden page still runs in the process that was live")

        # The next action wakes the page and succeeds.
        read = ReadReply(helper.call("read", {"mode": "text"}, timeout=60))
        ctx.expect(not read.is_error and "Press" in read.text, f"the read after tier 1 failed: {read.text[:300]}")
        if ctx.route == "nsevent":
            # NSEvents reach only a live page's own window, and tier 1 leaves the page hidden: the read stands for the action.
            ctx.record(click_after="not tried on the nsevent route")
        else:
            clicked = Reply(helper.call("click", {"role": "button", "name": "Press"}, timeout=60))
            ctx.expect(not clicked.is_error, f"the click after tier 1 failed: {clicked.text[:300]}")
            log = evaluate(helper, "return window.__hs.log.filter(e => e.type === 'click').map(e => [e.id, e.trusted])",
                           world="page")
            ctx.record(clicks_after=log.body)
            trusted = ctx.route != "js"
            ctx.expect(not log.is_error and json.loads(log.body or "[]") == [["button", trusted]],
                       f"the page did not see one click on its button (trusted {trusted}): {log.text[:300]}")
        after_calls = idle_status(ctx, helper.session)
        ctx.record(idle_after_calls=after_calls)
        # The calls started a new idle period: tier 1 is next, or (a status read that took longer than the shortened tier 1,
        # on a loaded Mac) the new period has reached it already. Each tier comes once per period, so a tier 1 reached at
        # another time than the first means a new period began.
        first_reached = reached_at(record.get("idle"), 1)
        again = reached_at(after_calls, 1)
        ctx.expect((after_calls.get("state") == "running" and after_calls.get("next_tier") == 1)
                   or (again is not None and again != first_reached),
                   f"the calls did not start a new idle period: {after_calls}")
    finally:
        ctx.scenarios.dev_idle(helper.session, "default")


def idle_paused_by_call(ctx):
    """ofs-3jg.4: a call in flight (a fixed 8 s wait) holds the clock, so a live page is not switched however long the
    call runs past the shortened tier 1; the call's end starts a new idle period, and tier 1 comes after it."""
    helper = open_idle_page(ctx)
    switch_hosting(ctx, helper, "live")
    try:
        # The call first, then the shortened tier 1, so a slow delivery of the call cannot let tier 1 come before it.
        request_id = helper.start_request("tools/call", {"name": "wait", "arguments": {"timeMs": HELD_SECONDS * 1000}})
        started = time.monotonic()
        paused = hold_then_shorten(ctx, helper, "call")
        while time.monotonic() - started < HELD_SECONDS - 1:
            idle = idle_status(ctx, helper.session)
            if idle.get("state") == "paused":
                paused = paused or idle
            ctx.expect(not idle.get("last_tier1"), f"tier 1 came while a call was in flight: {idle}")
            time.sleep(POLL_INTERVAL)
        ctx.record(paused=paused)
        ctx.expect(paused is not None and "call" in (paused.get("paused_because") or []),
                   f"status never showed the clock paused by the call: {paused}")
        ctx.expect(paused.get("next_tier") is None and paused.get("due_at") is None, f"a paused clock shows a due tier: {paused}")
        browser, _ = browser_status(ctx, helper.session)
        ctx.expect(browser.get("hosting") == "live", f"the page left live hosting during the call: {browser.get('hosting')}")
        reply = Reply(helper.wait_for_response(request_id, timeout=60))
        ctx.expect(not reply.is_error, f"the wait failed: {reply.text[:300]}")

        resumed = idle_status(ctx, helper.session)
        ctx.record(resumed=resumed)
        ctx.expect(resumed.get("state") in ("running", "done") or resumed.get("last_tier1"), f"the clock did not run again: {resumed}")
        last, record = wait_for_tier_one(ctx, helper.session)
        ctx.record(last_tier1=last)
        ctx.expect((last.get("tabs") or [{}])[0].get("to") == "hidden", f"tier 1 after the call did not switch the page: {last}")
        ctx.expect(last.get("at", "") >= (resumed.get("idle_since") or ""), f"tier 1 came before the call ended: {last}, {resumed}")
    finally:
        ctx.scenarios.dev_idle(helper.session, "default")


def idle_paused_by_handoff(ctx):
    """ofs-3jg.4: an open request_human handoff holds the clock past the shortened tier 1 (status names the handoff and
    its call); the hand-back starts a new idle period, and tier 1 comes after it."""
    helper = open_idle_page(ctx)
    try:
        # The handoff first, then the shortened tier 1, so a slow delivery of the call cannot let tier 1 come before it.
        params = {"name": "request_human", "arguments": {"reason": "Check the page", "timeoutMs": 60000}}
        request_id = helper.start_request("tools/call", params)
        deadline = time.monotonic() + 10
        while True:
            pending = ctx.scenarios.dev_handback(helper.session, "status")
            if "dev hooks are disabled" in pending.get("error", ""):
                ctx.skip("the app is not signed for development, so the hand-back hook is off")
            if pending.get("pending") or time.monotonic() >= deadline:
                break
            time.sleep(0.1)
        ctx.expect(pending.get("pending"), f"no handoff began for the call: {pending}")
        paused = hold_then_shorten(ctx, helper, "handoff")
        started = time.monotonic()
        while time.monotonic() - started < HELD_SECONDS:
            idle = idle_status(ctx, helper.session)
            paused = idle if idle.get("state") == "paused" else paused
            ctx.expect(not idle.get("reached") and not idle.get("last_tier1"), f"a tier came while the handoff was open: {idle}")
            time.sleep(POLL_INTERVAL)
        ctx.record(paused=paused)
        because = (paused or {}).get("paused_because") or []
        ctx.expect("handoff" in because and "call" in because, f"status does not show the clock paused by the handoff: {paused}")

        ended = ctx.scenarios.dev_handback(helper.session, "handed-back")
        ctx.expect("error" not in ended, f"--dev-handback handed-back answered {ended}")
        reply = Reply(helper.wait_for_response(request_id, timeout=30))
        ctx.expect(not reply.is_error, f"request_human did not end as handed back: {reply.text[:300]}")
        resumed = idle_status(ctx, helper.session)
        ctx.record(resumed=resumed)
        ctx.expect(resumed.get("state") in ("running", "done") or resumed.get("last_tier1"), f"the clock did not run again: {resumed}")
        last, _ = wait_for_tier_one(ctx, helper.session)
        ctx.record(last_tier1=last)
        ctx.expect(not last.get("problem") and last.get("idle_seconds", 0) >= TIER_ONE_SECONDS, f"tier 1 after the hand-back: {last}")
    finally:
        ctx.scenarios.dev_idle(helper.session, "default")


# None: listed, not written yet (the runner reports it as unimplemented).
CASES = {"idle-suspend": idle_suspend, "idle-unload-restore": None, "idle-hosting-switch": idle_hosting_switch,
         "idle-paused-by-call": idle_paused_by_call, "idle-paused-by-handoff": idle_paused_by_handoff}

# How each case may run under harness/e2e.zsh --parallel (harness/e2e/scopes.py): "session-local" when it touches only
# the pages of the sessions it starts, "app-global: <why>" when it must run alone.
SCOPES = {
    "idle-hosting-switch": ("app-global: holds a live page to 55 frames a second and records the app's process footprints, "
                            "which other sessions' load would change"),
    # The idle setting and the idle clock are the session's own, and the cases read only their session's record.
    "idle-suspend": "session-local",
    "idle-paused-by-call": "session-local",
    "idle-paused-by-handoff": "session-local",
}
