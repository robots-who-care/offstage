"""The idle suite: what a page costs while nobody drives it, and how it gets back to that (M3).

Implemented: idle-hosting-switch (ofs-3jg.3). idle-suspend and idle-unload-restore are listed without a function
(None) and report as unimplemented until their tasks add one.

idle-hosting-switch switches a session between live and hidden hosting with `offstage-mcp --dev-hosting`, which only a
dev-signed app answers. Process states and footprints come from `offstage-mcp status --json`, the app's own source
(WebKit's process snapshot); never footprint(1). The runner's invariants (no window on a display, no activation, no
frontmost change) are checked around the case as for every suite.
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
MINIMUM_FPS = 55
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
    """ofs-3jg.3: a page switched live renders (visible, 55 fps or more); switched back to hidden it reports hidden and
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


# None: listed, not written yet (the runner reports it as unimplemented).
CASES = {"idle-suspend": None, "idle-unload-restore": None, "idle-hosting-switch": idle_hosting_switch}

# How each case may run under harness/e2e.zsh --parallel (harness/e2e/scopes.py): "session-local" when it touches only
# the pages of the sessions it starts, "app-global: <why>" when it must run alone.
SCOPES = {
    "idle-hosting-switch": ("app-global: holds a live page to 55 frames a second and records the app's process footprints, "
                            "which other sessions' load would change"),
}
