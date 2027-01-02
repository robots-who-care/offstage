"""The idle suite: what a page costs while nobody drives it, and how it gets back to that (M3).

Implemented: idle-hosting-switch (ofs-3jg.3); idle-suspend, idle-paused-by-call and idle-paused-by-handoff (the idle
timer, ofs-3jg.4, and its tier 1, ofs-3jg.5); idle-unload-restore and idle-loaded-cap (tier 2 and its restore, ofs-3jg.8
and ofs-3jg.11: the views released with their web content process gone, the next call reopening the same tabs at the same
addresses with their history, on the same store, its reply starting with Offstage's note of what was lost);
idle-tier3-restore, idle-unload-now and idle-unload-floor (tier 3 and the menu's Unload Now, ofs-3jg.10: the store released
too, the next call opening a new browser, and the M8 floor 8 s after the last session unloads); idle-relaunch-restore (the
session records bringing a session back after a relaunch, ofs-3jg.19); idle-crash-recovery (kill -9 of one session's
WebContent process, ofs-3jg.13: the next call reloading it with a note, another session untouched).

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
from skeleton import ORIGIN, STATES_TITLE, TARGET_TITLE, ReadReply, Reply, ensure_fixture_server  # noqa: E402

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


# Idle tier 2 and its restore (ofs-3jg.8, ofs-3jg.11).

TIER_TWO_SETTING = "1,3"  # tier 1 at 1 s and tier 2 at 3 s, for the case's own session
TIER_TWO_SECONDS = 3
RESTORE_NOTE = "Offstage had unloaded this session's pages"
COOKIE_NAME = "idle_tier_two"


def wait_for_tier_two(ctx, session, limit=TIER_TWO_SECONDS + TIER_ONE_SLACK):
    """Polls `status --json` until the session's idle section shows it unloaded by a tier 2; returns its record."""
    deadline = time.monotonic() + limit
    while True:
        record = session_status(ctx, session)
        idle = record.get("idle") or {}
        if idle.get("unloaded") is True and idle.get("last_tier2"):
            return record
        if time.monotonic() >= deadline:
            ctx.record(idle_when_given_up=idle)
            ctx.expect(False, f"no idle tier 2 released the session's views within {limit} s: {idle}")
        time.sleep(POLL_INTERVAL)


def page_cookies(ctx, helper):
    """The cookies the page's own request sent, as the fixture server saw them (`/api/cookies`)."""
    reply = evaluate(helper, "return await (await fetch('/api/cookies', {cache: 'no-store'})).json()", world="page")
    ctx.expect(not reply.is_error, f"the cookie echo failed: {reply.text[:300]}")
    return (json.loads(reply.body or "{}") or {}).get("cookies") or {}


def web_content_pids(record):
    return [p.get("pid") for p in ((record.get("browser") or {}).get("processes") or []) if p.get("role") == "web-content"]


def idle_unload_restore(ctx):
    """ofs-3jg.8, ofs-3jg.11: with tier 2 shortened to 3 s, the session's views are released (its web content process gone)
    and status shows it unloaded, with when and the tab recorded; the next read restores the same tab at the same address,
    its reply starting with Offstage's note of what was lost, once; back still works, and the session-only cookie set
    before the release is still sent."""
    ensure_fixture_server()
    helper = ctx.helper()
    first, second = f"{ORIGIN}/nav-target.html", f"{ORIGIN}/states.html"
    opened = Reply(helper.call("navigate", {"url": first}, timeout=60))
    ctx.expect(not opened.is_error and opened.title == TARGET_TITLE, f"the fixture did not load: {opened.text[:300]}")
    token = f"t{int(time.time() * 1000) % 10**9}"
    set_cookie = evaluate(helper, "return await (await fetch(path, {cache: 'no-store'})).json()", world="page",
                          arguments={"path": f"/api/set-cookie?name={COOKIE_NAME}&value={token}"})
    ctx.expect(not set_cookie.is_error, f"the session-only cookie was not set: {set_cookie.text[:300]}")
    moved = Reply(helper.call("navigate", {"url": second}, timeout=60))
    ctx.expect(not moved.is_error and moved.title == STATES_TITLE, f"the second page did not load: {moved.text[:300]}")
    ctx.expect(page_cookies(ctx, helper).get(COOKIE_NAME) == token, "the cookie was not sent before the release")
    before = session_status(ctx, helper.session)
    tabs_before = [tab.get("id") for tab in before.get("tabs") or []]
    pids_before = web_content_pids(before)
    ctx.record(tabs_before=tabs_before, web_content_before=pids_before)
    ctx.expect(len(tabs_before) == 1 and len(pids_before) == 1, f"expected one tab and one web content process: {before}")

    setting = idle_setting(ctx, helper, TIER_TWO_SETTING)
    ctx.record(idle_setting=setting)
    ctx.expect((setting.get("timeouts") or {}).get("tier2_s") == TIER_TWO_SECONDS, f"the setting did not take: {setting}")
    try:
        record = wait_for_tier_two(ctx, helper.session)
        idle = record.get("idle") or {}
        last = idle.get("last_tier2") or {}
        ctx.record(last_tier2=last, tabs_unloaded=record.get("tabs"), web_content_unloaded=web_content_pids(record))
        ctx.expect(last.get("cause") == "idle" and last.get("released") == tabs_before and not last.get("kept"),
                   f"tier 2 did not record and release the session's one tab: {last}")
        ctx.expect(last.get("idle_seconds", 0) >= TIER_TWO_SECONDS and not last.get("problem"), f"tier 2's pass: {last}")
        ctx.expect(reached_at(idle, 2) is not None, f"status does not show tier 2 reached: {idle}")
        ctx.expect([tab.get("id") for tab in record.get("tabs") or []] == tabs_before,
                   f"the unloaded session does not still list its tab: {record.get('tabs')}")
        ctx.expect(not web_content_pids(record), f"a web content process still serves the unloaded session: {record.get('browser')}")

        read = ReadReply(helper.call("read", {"mode": "text"}, timeout=60))
        # The outcome stays the first line; the note is the first of Offstage's lines after it (the reply's own facts, such
        # as pageChanged or input, come before any detail line).
        head = read.text.partition("<untrusted-page-content>")[0].splitlines()
        details = [line for line in head[1:] if not line.startswith(("pageChanged:", "input:"))]
        ctx.record(read_head=head[:4])
        ctx.expect(not read.is_error and read.url == second, f"the read after tier 2 failed or moved: {read.text[:400]}")
        ctx.expect(bool(details) and details[0].startswith(RESTORE_NOTE), f"the reply does not start with the restore's note: {head[:4]}")
        note = details[0]
        for lost in ("script state", "in-memory route", "form fields"):
            ctx.expect(lost in note, f"the note does not list {lost!r} as lost: {note}")
        again = ReadReply(helper.call("read", {"mode": "text"}, timeout=60))
        ctx.expect(not again.is_error and RESTORE_NOTE not in again.text, f"the note was said twice: {again.text[:300]}")

        after = session_status(ctx, helper.session)
        restore = (after.get("idle") or {}).get("last_restore") or {}
        ctx.record(last_restore=restore, web_content_after=web_content_pids(after),
                   restore_times=(ctx.scenarios.status_report(windows=False) or {}).get("idle_unload"))
        ctx.expect([tab.get("id") for tab in after.get("tabs") or []] == tabs_before, f"the tab id changed: {after.get('tabs')}")
        ctx.expect(not (after.get("idle") or {}).get("unloaded"), f"status still shows the session unloaded: {after.get('idle')}")
        ctx.expect([tab.get("outcome") for tab in restore.get("tabs") or []] == ["history"],
                   f"the tab did not come back from its history: {restore}")
        pids_after = web_content_pids(after)
        ctx.expect(len(pids_after) == 1 and pids_after != pids_before, f"the restored page is not in a new process: {pids_after}")

        ctx.expect(page_cookies(ctx, helper).get(COOKIE_NAME) == token, "the session-only cookie did not survive tier 2")
        back = Reply(helper.call("navigate", {"action": "back"}, timeout=60))
        ctx.expect(not back.is_error and back.url == first and back.title == TARGET_TITLE,
                   f"back after the restore did not reach the first page: {back.text[:300]}")
    finally:
        ctx.scenarios.dev_idle(helper.session, "default")


def idle_loaded_cap(ctx):
    """ofs-3jg.8: with the app's loaded-session cap set to 1, a second session loading takes the first, idle one to tier
    2 first, and status says why; the first session's next call restores it. Skipped when sessions other than the case's
    own have pages loaded, since the cap would unload them."""
    ensure_fixture_server()
    first = ctx.helper()
    opened = Reply(first.call("navigate", {"url": f"{ORIGIN}/nav-target.html"}, timeout=60))
    ctx.expect(not opened.is_error and opened.title == TARGET_TITLE, f"the fixture did not load: {opened.text[:300]}")
    report = ctx.scenarios.status_report(windows=False) or {}
    unload = report.get("idle_unload")
    ctx.expect(isinstance(unload, dict), f"status --json has no idle_unload section: {sorted(report)}")
    if unload.get("loaded_sessions", 0) > 1:
        ctx.skip(f"{unload.get('loaded_sessions')} sessions have pages loaded; a cap of 1 would unload others' pages")
    answer = ctx.scenarios.dev_idle(first.session, "cap=1")
    if "dev hooks are disabled" in answer.get("error", ""):
        ctx.skip("the app is not signed for development, so the idle hook is off")
    ctx.expect("error" not in answer, f"--dev-idle cap=1 answered {answer}")
    try:
        second = ctx.helper()
        loaded = Reply(second.call("navigate", {"url": f"{ORIGIN}/states.html"}, timeout=60))
        ctx.expect(not loaded.is_error and loaded.title == STATES_TITLE, f"the second session did not load: {loaded.text[:300]}")
        report = ctx.scenarios.status_report(windows=False) or {}
        unload = report.get("idle_unload") or {}
        ctx.record(idle_unload=unload)
        ctx.expect(unload.get("loaded_session_cap") == 1 and unload.get("cap_source") == "dev", f"the cap did not take: {unload}")
        choice = unload.get("last_cap_release") or {}
        ctx.expect(choice.get("released") == first.session and choice.get("loading") == second.session,
                   f"the cap did not release the first, idle session for the second: {choice}")
        record = next((s for s in report.get("sessions", []) if s.get("claude_session_id") == first.session), {})
        idle = record.get("idle") or {}
        ctx.expect(idle.get("unloaded") is True and (idle.get("last_tier2") or {}).get("cause") == "loaded_session_cap",
                   f"status does not show the first session unloaded for the cap: {idle}")
        read = ReadReply(first.call("read", {"mode": "text"}, timeout=60))
        ctx.expect(not read.is_error and RESTORE_NOTE in read.text, f"the first session's read did not restore it: {read.text[:400]}")
        ctx.expect("make room for another session" in read.text, f"the note does not say why: {read.text[:400]}")
    finally:
        ctx.scenarios.dev_idle(first.session, "cap=default")


# Idle tier 3, Unload Now and the relaunch restore (ofs-3jg.10, ofs-3jg.11, ofs-3jg.19).

TIER_THREE_SETTING = "1,2,4"  # tier 1 at 1 s, tier 2 at 2 s and tier 3 at 4 s, for the case's own session
TIER_THREE_SECONDS = 4
NO_LOGINS_NOTE = "keeps no saved logins, so its cookies and site storage are gone"
SESSION_ONLY_NOTE = "session-only cookies did not"
FLOOR_SECONDS = 8  # the floor is judged 8 s after the last session unloads; its ceiling is in harness/thresholds.json
THRESHOLDS = Path(__file__).resolve().parents[1] / "thresholds.json"


def wait_for_store_release(ctx, session, limit=TIER_THREE_SECONDS + TIER_ONE_SLACK):
    """Polls `status --json` until the session's idle section shows its store released; returns its record."""
    deadline = time.monotonic() + limit
    while True:
        record = session_status(ctx, session)
        idle = record.get("idle") or {}
        if idle.get("store_released") is True and idle.get("last_tier3"):
            return record
        if time.monotonic() >= deadline:
            ctx.record(idle_when_given_up=idle)
            ctx.expect(False, f"no idle tier 3 released the session's store within {limit} s: {idle}")
        time.sleep(POLL_INTERVAL)


def restore_note(ctx, read):
    """The first of Offstage's lines after the outcome line of a read's reply: where the restore's note goes."""
    head = read.text.partition("<untrusted-page-content>")[0].splitlines()
    details = [line for line in head[1:] if not line.startswith(("pageChanged:", "input:"))]
    ctx.record(read_head=head[:4])
    ctx.expect(bool(details) and details[0].startswith(RESTORE_NOTE), f"the reply does not start with the restore's note: {head[:4]}")
    return details[0]


def set_cookie(ctx, helper, name, value, persistent=False):
    """A cookie from the fixture server (`/api/set-cookie`): session-only, or kept a day when `persistent`."""
    path = f"/api/set-cookie?name={name}&value={value}" + ("&max_age=86400" if persistent else "")
    reply = evaluate(helper, "return await (await fetch(path, {cache: 'no-store'})).json()", world="page", arguments={"path": path})
    ctx.expect(not reply.is_error, f"the cookie {name} was not set: {reply.text[:300]}")


def idle_tier_three_restore(ctx):
    """ofs-3jg.10, ofs-3jg.11: with tier 3 shortened to 4 s, the session's pages and then its store are released: status
    shows tier 3 reached and the store released, the session has no browser and no web content process and still lists its
    tab; the next read opens a new browser and reopens the same tab at the same address with its history, its reply starting
    with Offstage's note once. A test session keeps no logins, so the note says its cookies are gone, and the session-only
    cookie set before is not sent."""
    ensure_fixture_server()
    helper = ctx.helper()
    first, second = f"{ORIGIN}/nav-target.html", f"{ORIGIN}/states.html"
    opened = Reply(helper.call("navigate", {"url": first}, timeout=60))
    ctx.expect(not opened.is_error and opened.title == TARGET_TITLE, f"the fixture did not load: {opened.text[:300]}")
    token = f"t{int(time.time() * 1000) % 10**9}"
    set_cookie(ctx, helper, COOKIE_NAME, token)
    moved = Reply(helper.call("navigate", {"url": second}, timeout=60))
    ctx.expect(not moved.is_error and moved.title == STATES_TITLE, f"the second page did not load: {moved.text[:300]}")
    ctx.expect(page_cookies(ctx, helper).get(COOKIE_NAME) == token, "the cookie was not sent before the release")
    before = session_status(ctx, helper.session)
    tabs_before = [tab.get("id") for tab in before.get("tabs") or []]
    pids_before = web_content_pids(before)
    ctx.expect(len(tabs_before) == 1 and len(pids_before) == 1, f"expected one tab and one web content process: {before}")

    setting = idle_setting(ctx, helper, TIER_THREE_SETTING)
    ctx.record(idle_setting=setting)
    ctx.expect((setting.get("timeouts") or {}).get("tier3_s") == TIER_THREE_SECONDS, f"the setting did not take: {setting}")
    try:
        record = wait_for_store_release(ctx, helper.session)
        idle = record.get("idle") or {}
        last = idle.get("last_tier3") or {}
        ctx.record(last_tier3=last, last_tier2=idle.get("last_tier2"), browser_unloaded=record.get("browser"))
        ctx.expect(last.get("cause") == "idle" and last.get("store_released") is True and not last.get("problem"),
                   f"tier 3 did not release the store: {last}")
        ctx.expect(last.get("network_process") in ("ended", "left_to_webkit", "kept_for_other_sessions"), f"tier 3's pass: {last}")
        ctx.expect(reached_at(idle, 3) is not None, f"status does not show tier 3 reached: {idle}")
        ctx.expect([tab.get("id") for tab in record.get("tabs") or []] == tabs_before,
                   f"the unloaded session does not still list its tab: {record.get('tabs')}")
        ctx.expect(not web_content_pids(record), f"a web content process still serves the session: {record.get('browser')}")

        read = ReadReply(helper.call("read", {"mode": "text"}, timeout=60))
        ctx.expect(not read.is_error and read.url == second, f"the read after tier 3 failed or moved: {read.text[:400]}")
        note = restore_note(ctx, read)
        ctx.expect(NO_LOGINS_NOTE in note and "script state" in note, f"the note does not say what was lost: {note}")
        again = ReadReply(helper.call("read", {"mode": "text"}, timeout=60))
        ctx.expect(not again.is_error and RESTORE_NOTE not in again.text, f"the note was said twice: {again.text[:300]}")

        after = session_status(ctx, helper.session)
        ctx.record(last_restore=(after.get("idle") or {}).get("last_restore"), web_content_after=web_content_pids(after))
        ctx.expect([tab.get("id") for tab in after.get("tabs") or []] == tabs_before, f"the tab id changed: {after.get('tabs')}")
        ctx.expect(not (after.get("idle") or {}).get("store_released"), f"status still shows the store released: {after.get('idle')}")
        ctx.expect(len(web_content_pids(after)) == 1, f"the restored page has no web content process: {after.get('browser')}")
        ctx.expect(page_cookies(ctx, helper).get(COOKIE_NAME) is None, "a test session's cookie came back after tier 3")
        back = Reply(helper.call("navigate", {"action": "back"}, timeout=60))
        ctx.expect(not back.is_error and back.url == first, f"back after the restore did not reach the first page: {back.text[:300]}")
    finally:
        ctx.scenarios.dev_idle(helper.session, "default")


def idle_unload_now(ctx):
    """ofs-3jg.10: `--dev-idle unload` (the menu's Unload Now) takes an idle session to tier 3 at once and answers its state;
    it is refused while a call runs; the next read restores the tab, its note saying the person chose Unload Now."""
    ensure_fixture_server()
    helper = ctx.helper()
    page = f"{ORIGIN}/nav-target.html"
    opened = Reply(helper.call("navigate", {"url": page}, timeout=60))
    ctx.expect(not opened.is_error and opened.title == TARGET_TITLE, f"the fixture did not load: {opened.text[:300]}")
    tabs_before = [tab.get("id") for tab in session_status(ctx, helper.session).get("tabs") or []]

    # Refused while a call runs: a fixed wait holds the session busy.
    request_id = helper.start_request("tools/call", {"name": "wait", "arguments": {"timeMs": HELD_SECONDS * 1000}})
    deadline = time.monotonic() + 10
    while "call" not in (idle_status(ctx, helper.session).get("paused_because") or []):
        ctx.expect(time.monotonic() < deadline, "the clock never showed the call")
        time.sleep(0.1)
    refused = ctx.scenarios.dev_idle(helper.session, "unload")
    if "dev hooks are disabled" in refused.get("error", ""):
        ctx.skip("the app is not signed for development, so the idle hook is off")
    ctx.record(refused_during_call=refused)
    ctx.expect("refused" in refused.get("error", ""), f"Unload Now ran while a call was running: {refused}")
    ctx.expect(session_status(ctx, helper.session).get("browser"), "the session lost its browser during the call")
    reply = Reply(helper.wait_for_response(request_id, timeout=60))
    ctx.expect(not reply.is_error, f"the wait failed: {reply.text[:300]}")

    answer = ctx.scenarios.dev_idle(helper.session, "unload")
    ctx.record(unload_answer=answer)
    idle = answer.get("idle") or {}
    last = idle.get("last_tier3") or {}
    ctx.expect("error" not in answer and idle.get("store_released") is True, f"--dev-idle unload answered {answer}")
    ctx.expect(last.get("cause") == "unload_now" and last.get("released_now") == tabs_before, f"Unload Now's pass: {last}")
    record = session_status(ctx, helper.session)
    ctx.expect(not web_content_pids(record), f"a web content process still serves the session: {record.get('browser')}")
    again = ctx.scenarios.dev_idle(helper.session, "unload")
    ctx.expect("refused" in again.get("error", ""), f"a second Unload Now with nothing loaded was not refused: {again}")

    read = ReadReply(helper.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(not read.is_error and read.url == page, f"the read after Unload Now failed or moved: {read.text[:400]}")
    note = restore_note(ctx, read)
    ctx.expect("because the person chose Unload Now" in note, f"the note does not say why: {note}")
    ctx.expect([tab.get("id") for tab in session_status(ctx, helper.session).get("tabs") or []] == tabs_before, "the tab id changed")


def floor_ceiling():
    """The floor's ceiling in MB (`floor_total_footprint_mb` in harness/thresholds.json: the M1 host cold footprint + 100 MB)."""
    metrics = json.loads(THRESHOLDS.read_text()).get("metrics") or []
    return next((m.get("ceiling") for m in metrics if m.get("id") == "floor_total_footprint_mb"), None)


def idle_unload_floor(ctx):
    """ofs-3jg.10, the M8 floor: with the case's session the only one with a browser, Unload Now takes it to tier 3; 8 s later
    no web content process runs, no network process (at most one when the app cannot end it: tier 3's pass says
    `left_to_webkit`), the app's total footprint is at most the floor's ceiling, and the app-wide `idle_unload` counts a
    session with its store released. Skipped when another session has a browser, whose processes the floor would count."""
    ensure_fixture_server()
    helper = ctx.helper()
    opened = Reply(helper.call("navigate", {"url": f"{ORIGIN}/nav-target.html"}, timeout=60))
    ctx.expect(not opened.is_error and opened.title == TARGET_TITLE, f"the fixture did not load: {opened.text[:300]}")
    report = ctx.scenarios.status_report(windows=False) or {}
    others = [s.get("claude_session_id") for s in report.get("sessions", [])
              if s.get("claude_session_id") != helper.session and s.get("browser")]
    if others:
        ctx.skip(f"{len(others)} other session(s) have a browser, so the app cannot reach its floor")
    answer = ctx.scenarios.dev_idle(helper.session, "unload")
    if "dev hooks are disabled" in answer.get("error", ""):
        ctx.skip("the app is not signed for development, so the idle hook is off")
    last = (answer.get("idle") or {}).get("last_tier3") or {}
    ctx.expect(last.get("store_released") is True, f"--dev-idle unload answered {answer}")
    time.sleep(FLOOR_SECONDS)  # from the hook's answer, which comes once the store is released
    report = ctx.scenarios.status_report(windows=False) or {}
    app = report.get("app") or {}
    shared = app.get("shared_processes") or []
    networking = [p.get("pid") for p in shared if p.get("role") == "networking"]
    web_content = [p.get("pid") for s in report.get("sessions", []) for p in ((s.get("browser") or {}).get("processes") or [])
                   if p.get("role") == "web-content"]
    total = (app.get("footprint") or {}).get("total_footprint_mb")
    ceiling = floor_ceiling()
    unload = report.get("idle_unload") or {}
    ctx.record(network_process_at_release=last.get("network_process"), networking_at_8s=len(networking),
               web_content_at_8s=len(web_content), total_footprint_mb_at_8s=total, ceiling_mb=ceiling, idle_unload=unload)
    ctx.expect((unload.get("store_released_sessions") or 0) >= 1, f"idle_unload does not count the unloaded session: {unload}")
    ctx.expect(not web_content, f"web content processes 8 s after the unload: {web_content}")
    allowed = 1 if last.get("network_process") == "left_to_webkit" else 0
    ctx.expect(len(networking) <= allowed, f"{len(networking)} network process(es) 8 s after the unload (at most {allowed})")
    ctx.expect(isinstance(total, (int, float)) and ceiling is not None and total <= ceiling,
               f"the app's footprint 8 s after the unload is {total} MB, over the floor's {ceiling} MB")


def idle_relaunch_restore(ctx):
    """ofs-3jg.19: a named session on a run-made profile with saved logins, detached when the app quits, comes back at the
    next launch from its record: listed in status with its name and its tab, its store released, nothing loaded. When the
    same Claude session calls again it restores in a new browser, same tab at the same address, the note saying the app quit;
    the persistent cookie set before the quit is sent and the session-only one is not. Leaves no store and no entry in
    profile-stores.json behind (login-survives-relaunch's cleanup)."""
    scenarios = ctx.scenarios
    ensure_fixture_server()
    tag = f"{int(time.time() * 1000) % 10**9}"
    profile, name = f"e2e-relaunch-{tag}", f"E2E relaunch {tag}"
    kept, lost = f"idle_kept_{tag}", f"idle_lost_{tag}"
    page = f"{ORIGIN}/states.html"

    probe = ctx.helper(persistent=True, arguments=("--profile", profile))
    first = scenarios.dev_forget_profile_store(probe.session)
    probe.stop()
    if isinstance(first, dict) and "dev hooks are disabled" in first.get("error", ""):
        ctx.skip("the app is not signed for development, so the store and quit hooks are off")
    ctx.expect(first is None, "the run's new profile already had saved logins" if isinstance(first, str)
               else f"--dev-forget-profile-store failed: {first}")

    session = None
    try:
        writer = ctx.helper(persistent=True, arguments=("--profile", profile))
        session = writer.session
        opened = Reply(writer.call("navigate", {"url": page, "session_name": name}, timeout=60))
        ctx.expect(not opened.is_error and opened.title == STATES_TITLE, f"the fixture did not load: {opened.text[:300]}")
        set_cookie(ctx, writer, kept, "1", persistent=True)
        set_cookie(ctx, writer, lost, "1")
        sent = page_cookies(ctx, writer)
        ctx.expect(sent.get(kept) == "1" and sent.get(lost) == "1", f"the cookies were not sent before the quit: {sent}")
        before = session_status(ctx, session)
        tabs_before = [tab.get("id") for tab in before.get("tabs") or []]
        ctx.expect(before.get("session_name") == name and len(tabs_before) == 1, f"the session before the quit: {before}")

        writer.stop()  # detached at the quit, as a Claude Code that went away
        ctx.app_will_quit()
        answer, exited = scenarios.dev_quit_and_wait()
        ctx.expect(exited, f"the app did not exit after --dev-quit: {answer}")

        starter = ctx.helper()  # launchd starts the app on demand
        record = session_status(ctx, session)
        idle = record.get("idle") or {}
        ctx.record(after_relaunch={k: record.get(k) for k in ("state", "session_name", "tabs", "browser")},
                   idle_after_relaunch=idle)
        ctx.expect(record.get("session_name") == name, f"the name did not come back: {record.get('session_name')}")
        ctx.expect([tab.get("id") for tab in record.get("tabs") or []] == tabs_before, f"the tab did not come back: {record.get('tabs')}")
        ctx.expect(not record.get("browser"), f"a browser was loaded at launch: {record.get('browser')}")
        ctx.expect(idle.get("store_released") is True and (idle.get("last_tier3") or {}).get("cause") == "relaunch",
                   f"status does not show the session unloaded by the relaunch: {idle}")
        starter.stop()

        reader = ctx.helper(session=session, persistent=True, arguments=("--profile", profile))
        read = ReadReply(reader.call("read", {"mode": "text"}, timeout=60))
        ctx.expect(not read.is_error and read.url == page, f"the reattach's read failed or moved: {read.text[:400]}")
        note = restore_note(ctx, read)
        ctx.expect("when Offstage quit" in note and SESSION_ONLY_NOTE in note, f"the note does not say what was lost: {note}")
        after = page_cookies(ctx, reader)
        ctx.record(cookies_after_relaunch=sorted(after))
        ctx.expect(after.get(kept) == "1", "the persistent cookie did not survive the relaunch")
        ctx.expect(lost not in after, "the session-only cookie survived the relaunch")
        restored = session_status(ctx, session)
        ctx.expect(restored.get("session_name") == name and [t.get("id") for t in restored.get("tabs") or []] == tabs_before,
                   f"the restored session: {restored}")
    finally:
        for helper in ctx.helpers:
            helper.stop()
        # The profile's entry goes through a fresh session on it (the case's own, ended by the hook); the app holds the store
        # until it quits, so it is deleted after the quit.
        cleaner = ctx.helper(session=session, persistent=True, arguments=("--profile", profile)) if session else \
            ctx.helper(persistent=True, arguments=("--profile", profile))
        store = scenarios.dev_forget_profile_store(cleaner.session)
        cleaner.stop()
        ctx.app_will_quit()
        _, exited = scenarios.dev_quit_and_wait()
        if exited and isinstance(store, str):
            scenarios.delete_store(store)
        ctx.record(store_deleted=exited and not (isinstance(store, str) and scenarios.store_folders(store)))

CRASH_NOTE = "The process of this session's tab"


def crash_recovery(ctx):
    """ofs-3jg.13: kill -9 of one session's WebContent process (its pid read from `status --json`); the next read reports the
    crash in a note right after the outcome line, once, and the page's text is back, with the same tab id and the
    session-only cookie; status counts the crash; a second session's process keeps its pid and its page."""
    import os
    import signal

    ensure_fixture_server()
    victim, bystander = ctx.helper(), ctx.helper()
    first, second = f"{ORIGIN}/nav-target.html", f"{ORIGIN}/states.html"
    for helper, url, title in ((victim, first, TARGET_TITLE), (bystander, second, STATES_TITLE)):
        opened = Reply(helper.call("navigate", {"url": url}, timeout=60))
        ctx.expect(not opened.is_error and opened.title == title, f"the fixture did not load: {opened.text[:300]}")
    token = f"t{int(time.time() * 1000) % 10**9}"
    set_cookie = evaluate(victim, "return await (await fetch(path, {cache: 'no-store'})).json()", world="page",
                          arguments={"path": f"/api/set-cookie?name={COOKIE_NAME}&value={token}"})
    ctx.expect(not set_cookie.is_error, f"the session-only cookie was not set: {set_cookie.text[:300]}")
    moved = Reply(victim.call("navigate", {"url": second}, timeout=60))
    ctx.expect(not moved.is_error and moved.title == STATES_TITLE, f"the second page did not load: {moved.text[:300]}")
    before, other_before = session_status(ctx, victim.session), session_status(ctx, bystander.session)
    pids, other_pids = web_content_pids(before), web_content_pids(other_before)
    tabs_before = [tab.get("id") for tab in before.get("tabs") or []]
    crashes_before = ((ctx.scenarios.status_report(windows=False) or {}).get("idle_unload") or {}).get("webcontent_crashes") or 0
    ctx.record(victim_pids=pids, bystander_pids=other_pids, tabs_before=tabs_before, crashes_before=crashes_before)
    ctx.expect(len(pids) == 1 and len(other_pids) == 1 and pids != other_pids,
               f"expected one web content process for each session: {pids} {other_pids}")

    os.kill(pids[0], signal.SIGKILL)
    crashes = crashes_before
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        crashes = ((ctx.scenarios.status_report(windows=False) or {}).get("idle_unload") or {}).get("webcontent_crashes") or 0
        if crashes > crashes_before:
            break
        time.sleep(0.2)
    ctx.expect(crashes == crashes_before + 1, f"status did not count the crash: {crashes_before} -> {crashes}")

    read = ReadReply(victim.call("read", {"mode": "text"}, timeout=60))
    head = read.text.partition("<untrusted-page-content>")[0].splitlines()
    details = [line for line in head[1:] if not line.startswith(("pageChanged:", "input:"))]
    ctx.record(read_head=head[:4])
    ctx.expect(not read.is_error and read.url == second, f"the read after the crash failed or moved: {read.text[:400]}")
    ctx.expect(bool(details) and details[0].startswith(CRASH_NOTE), f"the reply does not start with the crash note: {head[:4]}")
    for lost in ("script state", "form fields", "same tab id"):
        ctx.expect(lost in details[0], f"the note does not mention {lost!r}: {details[0]}")
    ctx.expect(STATES_TITLE in read.text, f"the page's text did not come back: {read.text[:300]}")
    again = ReadReply(victim.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(not again.is_error and CRASH_NOTE not in again.text, f"the note was said twice: {again.text[:300]}")

    after, other_after = session_status(ctx, victim.session), session_status(ctx, bystander.session)
    ctx.record(victim_pids_after=web_content_pids(after), bystander_pids_after=web_content_pids(other_after))
    ctx.expect([tab.get("id") for tab in after.get("tabs") or []] == tabs_before, f"the tab id changed: {after.get('tabs')}")
    ctx.expect(len(web_content_pids(after)) == 1 and web_content_pids(after) != pids, f"the page is not in a new process: {web_content_pids(after)}")
    ctx.expect(page_cookies(ctx, victim).get(COOKIE_NAME) == token, "the session-only cookie did not survive the crash")
    ctx.expect(web_content_pids(other_after) == other_pids, f"the other session's process changed: {other_pids} -> {web_content_pids(other_after)}")
    untouched = ReadReply(bystander.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(not untouched.is_error and CRASH_NOTE not in untouched.text and STATES_TITLE in untouched.text,
               f"the other session's read was touched: {untouched.text[:300]}")


CASES = {"idle-suspend": idle_suspend, "idle-unload-restore": idle_unload_restore, "idle-hosting-switch": idle_hosting_switch,
         "idle-paused-by-call": idle_paused_by_call, "idle-paused-by-handoff": idle_paused_by_handoff,
         "idle-loaded-cap": idle_loaded_cap, "idle-tier3-restore": idle_tier_three_restore, "idle-unload-now": idle_unload_now,
         "idle-unload-floor": idle_unload_floor, "idle-relaunch-restore": idle_relaunch_restore,
         "idle-crash-recovery": crash_recovery}

# How each case may run under harness/e2e.zsh --parallel (harness/e2e/scopes.py): "session-local" when it touches only
# the pages of the sessions it starts, "app-global: <why>" when it must run alone.
SCOPES = {
    "idle-hosting-switch": ("app-global: holds a live page to 55 frames a second and records the app's process footprints, "
                            "which other sessions' load would change"),
    # The idle setting and the idle clock are the session's own, and the cases read only their session's record.
    "idle-suspend": "session-local",
    "idle-paused-by-call": "session-local",
    "idle-paused-by-handoff": "session-local",
    # Tier 2 and its restore act on the case's own session; the app-wide restore times are recorded, not checked.
    "idle-unload-restore": "session-local",
    "idle-loaded-cap": ("app-global: sets the app's loaded-session cap, which applies to every session, and reads the "
                        "app-wide idle_unload section"),
    # Tier 3 and Unload Now act on the case's own session; another session's network process only changes the pass's
    # network_process, which the cases accept in any of its values.
    "idle-tier3-restore": "session-local",
    "idle-unload-now": "session-local",
    "idle-unload-floor": ("app-global: reads the app's footprint and process counts 8 s after the unload, which any other "
                          "session's browser would change, and the app-wide idle_unload section"),
    "idle-relaunch-restore": "app-global: quits the app and lets launchd start it again",
    # Kills the case's own session's process; the app-wide crash count is read as a difference around the kill.
    "idle-crash-recovery": "app-global: reads the app-wide webcontent_crashes count, which another session's crash would change",
}
