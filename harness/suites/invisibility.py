"""The invisibility suite: what live hosting leaves behind in the window server (M1 exit, M2).

Implemented: invisible-100-actions-3-sessions (ofs-5uz.17: 108 actions over 3 sessions at once, no Dock icon, every
counter at 0, on every --route), live-close-no-window-leak (ofs-8sr, a regression guard for ofs-bls),
live-windows-policy and live-session-one-window (ofs-ml8.2). Each switches sessions to live hosting
with `offstage-mcp --dev-hosting live`, which only a dev-signed app answers. The runner's own invariants (no window on a display, no
activation, no frontmost change) are checked around each case as for every suite.
"""

import json
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from skeleton import ORIGIN, ReadReply, Reply, ensure_fixture_server  # noqa: E402

TAB_COUNT = 10
SETTLE_SECONDS = 6  # how long the window count gets to fall back after the closes
SAMPLE_INTERVAL = 0.25
STATUS_BAR_LEVEL = 25  # NSWindow.Level.statusBar


def app_pid(ctx):
    pid = ctx.scenarios.app_pid_from_launchd()
    ctx.expect(pid is not None, "the app is not running")
    return pid


def listed_count(ctx, pid):
    """Windows the window server lists for the app, on screen or not (CGWindowListCopyWindowInfo
    with optionAll)."""
    return ctx.scenarios.listed_windows(pid)["count"]


def switch_hosting(ctx, helper, mode):
    answer = ctx.scenarios.dev_hosting(helper.session, mode)
    if "dev hooks are disabled" in answer.get("error", ""):
        ctx.skip("the app is not signed for development, so the hosting hook is off")
    ctx.expect(answer.get("hosting") == mode, f"--dev-hosting {mode} answered {answer}")


def open_tab(ctx, helper):
    """Opens a blank tab; tabs new leads its reply with the new tab's id (ofs-5uz.28)."""
    reply = helper.call("tabs", {"action": "new"}, timeout=60)
    text = ((reply or {}).get("result", {}).get("content") or [{}])[0].get("text", "")
    match = re.match(r"([0-9a-f-]{36}): opened this tab and made it current", text)
    ctx.expect(match is not None, f"tabs new did not open a tab: {text[:200]!r}")
    return match.group(1)


def close_tab(ctx, helper, tab):
    reply = helper.call("tabs", {"action": "close", "tab": tab}, timeout=60)
    result = (reply or {}).get("result", {})
    ctx.expect(reply is not None and not result.get("isError"), f"closing {tab} failed: {reply}")


def settle_to(ctx, pid, target, seconds=SETTLE_SECONDS):
    """Samples the listed-window count until it is at most `target`, or `seconds` pass. Returns
    (reached, samples), the samples being the counts seen, oldest first."""
    deadline = time.monotonic() + seconds
    seen = []
    while True:
        seen.append(listed_count(ctx, pid))
        if seen[-1] <= target:
            return True, seen
        if time.monotonic() >= deadline:
            return False, seen
        time.sleep(SAMPLE_INTERVAL)


def warm_up(ctx, helper):
    """One live open and close first: AppKit makes a stray text-input window the first time a page
    is hosted in a window (ofs-iz7), and it stays, so it belongs to the baseline."""
    switch_hosting(ctx, helper, "live")
    close_tab(ctx, helper, open_tab(ctx, helper))
    switch_hosting(ctx, helper, "hidden")


def live_close_no_window_leak(ctx):
    """ofs-8sr: 10 live tabs opened and closed leave the app's listed-window count where it began."""
    helper = ctx.helper()
    pid = app_pid(ctx)
    open_tab(ctx, helper)  # the session's browser exists, with one tab, before it goes live
    warm_up(ctx, helper)
    time.sleep(2)  # let the warm-up's windows finish closing before the baseline is read
    baseline = listed_count(ctx, pid)

    switch_hosting(ctx, helper, "live")
    opened = [open_tab(ctx, helper) for _ in range(TAB_COUNT)]
    during = listed_count(ctx, pid)
    ctx.expect(during > baseline, f"live tabs made no window (baseline {baseline}, with {TAB_COUNT} open {during}); is hosting live?")
    for tab in opened:
        close_tab(ctx, helper, tab)

    # The first tab the helper opened is still live and owns one window.
    reached, seen = settle_to(ctx, pid, baseline + 1)
    ctx.expect(reached, f"after closing {TAB_COUNT} live tabs the app still lists {seen[-1]} windows, baseline {baseline} (+1 for the open tab); counts seen {seen}")
    switch_hosting(ctx, helper, "hidden")
    reached, seen = settle_to(ctx, pid, baseline)
    ctx.expect(reached, f"back to hidden, the app lists {seen[-1]} windows, baseline {baseline}; counts seen {seen}")


def live_windows_policy(ctx):
    """With a live session open, every Offstage window is excluded from capture and from Mission
    Control and the window cycle (the M1 exit check)."""
    helper = ctx.helper()
    open_tab(ctx, helper)
    switch_hosting(ctx, helper, "live")
    open_tab(ctx, helper)
    try:
        report = ctx.scenarios.status_report(windows=True)
        ctx.expect(report is not None, "status --json --windows got no answer")
        record = next((s for s in report["sessions"] if s["claude_session_id"] == helper.session), None)
        ctx.expect(record and record.get("browser", {}).get("hosting") == "live", f"status does not show the session live: {record and record.get('browser')}")
        listed = report["app"].get("windows") or []
        ctx.expect(any("HostWindow" in w["class"] for w in listed), f"no live host window listed: {[w['class'] for w in listed]}")
        # The menubar item's NSStatusBarWindow belongs to the system: it is meant to be seen, sits at
        # the status bar level and takes its own collection behavior. The window probe skips it too.
        windows = [w for w in listed if w["level"] < STATUS_BAR_LEVEL]
        ctx.expect(windows, "status --windows listed no windows below the status bar with a live session open")
        for window in windows:
            label = f"window {window['number']} ({window['class']})"
            ctx.expect(window["sharing_type"] == "none", f"{label} has sharingType {window['sharing_type']}")
            behavior = window["collection_behavior"]
            ctx.expect("transient" in behavior and "ignoresCycle" in behavior, f"{label} has collectionBehavior {behavior}")
    finally:
        switch_hosting(ctx, helper, "hidden")


OPENER_PAGE = f"{ORIGIN}/tabs-opener.html?mode=stay"
OPENER_TITLE = "Fixture tabs opener"
PARKED_LIMIT = -10000  # a parked window's frame starts at (-30000, -30000), far beyond every display


def host_windows(ctx):
    """The app's host windows below the status bar level, from `status --json --windows`, and every listed window
    below that level."""
    report = ctx.scenarios.status_report(windows=True)
    ctx.expect(report is not None, "status --json --windows got no answer")
    listed = [w for w in report["app"].get("windows") or [] if w["level"] < STATUS_BAR_LEVEL]
    return [w for w in listed if "HostWindow" in w["class"]], listed, report


def session_hosting(report, session):
    record = next((s for s in report["sessions"] if s["claude_session_id"] == session), None)
    return (record or {}).get("browser", {}).get("hosting")


def page_tabs(helper):
    """The helper's tab ids with their opener, oldest first, from the tabs tool's list."""
    text = Reply(helper.call("tabs", {"action": "list"}, timeout=60)).text
    entries = []
    for line in text.splitlines():
        match = re.match(r"^([0-9a-f-]{36})(?: \((.*)\))?$", line)
        if match:
            opener = re.search(r"opened by (\S+?)(?:,|$)", match.group(2) or "")
            entries.append({"id": match.group(1), "current": (match.group(2) or "").split(", ")[0] == "current",
                            "opened_by": opener.group(1) if opener else None})
    return entries


def evaluate(helper, script, **arguments):
    return ReadReply(helper.call("evaluate", {"script": script, "world": "page", **arguments}, timeout=60))


def parsed(body):
    try:
        return json.loads(body)
    except ValueError:
        return None


def check_parked_policy(ctx, windows, step):
    """Every window below the status bar has the policy; a host window is parked, and any other window (AppKit's
    text-input window, ofs-iz7, which sits at the bottom-left of the main display) is not ordered in."""
    for window in windows:
        label = f"{step}: window {window['number']} ({window['class']})"
        if "HostWindow" in window["class"]:
            x, y = window["frame"][0], window["frame"][1]
            ctx.expect(x <= PARKED_LIMIT and y <= PARKED_LIMIT, f"{label} is not parked: frame {window['frame']}")
        else:
            ctx.expect(not window["is_visible"], f"{label} is ordered in at {window['frame']}")
        ctx.expect(window["sharing_type"] == "none", f"{label} has sharingType {window['sharing_type']}")
        behavior = window["collection_behavior"]
        ctx.expect("transient" in behavior and "ignoresCycle" in behavior, f"{label} has collectionBehavior {behavior}")


def live_session_one_window(ctx):
    """ofs-ml8.2: two live sessions have exactly one host window each, the one with a second tab and a popup included
    (its window holds the live tab and the popup), parked, sharing none, transient and ignoresCycle; the tab that
    stopped being live was not navigated; back to hidden, the count returns to where it began."""
    ensure_fixture_server()
    a, b = ctx.helper(), ctx.helper()
    for helper in (a, b):
        opened = Reply(helper.call("navigate", {"url": OPENER_PAGE}, timeout=60))
        ctx.expect(not opened.is_error and opened.title == OPENER_TITLE, f"the opener did not load: {opened.text[:300]}")
    marked = evaluate(a, "window.__mark = 'kept'; return window.__mark")
    ctx.expect(not marked.is_error and marked.body == '"kept"', f"the page state was not set: {marked.text[:300]}")
    baseline, _, _ = host_windows(ctx)
    ctx.record(baseline_host_windows=len(baseline))
    ctx.expect(not baseline, f"host windows with every page hidden: {baseline}")
    try:
        for helper in (a, b):
            switch_hosting(ctx, helper, "live")
        live, listed, report = host_windows(ctx)
        ctx.expect(session_hosting(report, a.session) == "live" and session_hosting(report, b.session) == "live",
                   "status does not show both sessions live")
        ctx.record(two_live_sessions=[{"number": w["number"], "web_views": w.get("web_views")} for w in live])
        ctx.expect(len(live) == 2, f"two live sessions should have two host windows: {live}")
        ctx.expect(sorted(w.get("web_views") for w in live) == [1, 1], f"each window should hold one view: {live}")
        check_parked_policy(ctx, listed, "two live sessions")

        # Session A: a second tab opens as the live one (the first leaves the window, in place), then its page opens a
        # popup, which joins the window. With two agent tabs every call names its tab (ofs-5uz.28).
        first = page_tabs(a)
        second = Reply(a.call("tabs", {"action": "new", "url": OPENER_PAGE}, timeout=60))
        ctx.expect(not second.is_error and second.title == OPENER_TITLE, f"the second tab did not load: {second.text[:300]}")
        second_tab = second.outcome.split(":", 1)[0]
        clicked = evaluate(a, "document.getElementById('open').click(); return true", tab=second_tab)
        ctx.expect(not clicked.is_error, f"clicking the opener's button failed: {clicked.text[:300]}")
        deadline = time.monotonic() + 15
        while len(page_tabs(a)) < len(first) + 2 and time.monotonic() < deadline:
            time.sleep(0.25)
        entries = page_tabs(a)
        ctx.expect(len(entries) == len(first) + 2 and entries[-1]["opened_by"], f"the popup did not open: {entries}")
        live, listed, report = host_windows(ctx)
        views = sorted(w.get("web_views") for w in live)
        ctx.record(with_tab_and_popup=[{"number": w["number"], "web_views": w.get("web_views")} for w in live])
        ctx.expect(len(live) == 2, f"still one host window per live session after a second tab and a popup: {live}")
        ctx.expect(views == [1, 2], f"session A's window should hold its live tab and the popup, B's one view: {live}")
        check_parked_policy(ctx, listed, "a second tab and a popup")

        # The tab that stopped being live kept its page: the same script state, so no navigation.
        selected = Reply(a.call("tabs", {"action": "select", "tab": first[0]["id"]}, timeout=60))
        ctx.expect(not selected.is_error, f"selecting the first tab failed: {selected.text[:300]}")
        kept = evaluate(a, "return [window.__mark, document.visibilityState]", tab=first[0]["id"])
        ctx.record(first_tab_after_live_change=kept.body)
        ctx.expect(not kept.is_error and parsed(kept.body) == ["kept", "hidden"],
                   f"the tab that stopped being live lost its page or is not hidden: {kept.body!r}")
    finally:
        reports = {}
        for name, helper in (("a", a), ("b", b)):
            answer = ctx.scenarios.dev_hosting(helper.session, "hidden")
            reports[name] = [{k: r.get(k) for k in ("from", "to", "method", "willSuspend", "reason")}
                             for r in answer.get("switches", [])]
        ctx.record(to_hidden=reports)
    after, listed, _ = host_windows(ctx)
    ctx.record(after_hidden_host_windows=len(after))
    ctx.expect(len(after) == len(baseline), f"back to hidden, the app still has host windows: {after}")


# invisible-100-actions-3-sessions (ofs-5uz.17).

CLICK_NAMES = ("Bravo", "Delta", "Echo", "Foxtrot", "Golf", "India", "Juliet")  # targeting.html's unique button names
CLICKS_PER_SESSION = 16
FILLS_PER_SESSION = 8
PRESSES_PER_SESSION = 12
PRESS_CYCLE = ("ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown")  # keys that keep the focus in the field
SESSION_COUNT = 3


def call(helper, tool, **arguments):
    return Reply(helper.call(tool, arguments, timeout=90))


def page_value(helper, script):
    """A page-world value from evaluate's JSON body."""
    reply = call(helper, "evaluate", script=script, world="page")
    lines = reply.text.splitlines()
    inside = lines[lines.index("<untrusted-page-content>") + 1:] if "<untrusted-page-content>" in lines else []
    blank = inside.index("") if "" in inside else len(inside)
    body = "\n".join(inside[blank + 1:-1])
    try:
        return json.loads(body) if body else None
    except json.JSONDecodeError as error:
        raise AssertionError(f"evaluate's body is not JSON ({error}): {reply.text[:600]!r}") from None


def application_type(pid):
    """LaunchServices' type for the app: UIElement for an agent app with no Dock icon, Foreground for one with a Dock
    icon (`lsappinfo info -only ApplicationType <pid>`, read only)."""
    out = subprocess.run(["lsappinfo", "info", "-only", "ApplicationType", str(pid)], capture_output=True, text=True,
                         timeout=10).stdout
    match = re.search(r'type="(\w+)"', out)
    return match.group(1) if match else None


def act_in_session(ctx, helper, number, route, errors, counts):
    """One session's share: 16 clicks on targeting.html, then on press-keys.html 8 fills and 12 key presses (on --route js,
    which presses no keys, 20 fills). Each action must go through and reach the page; on --route nsevent each page is made
    live after it loads, as the act suite does. Problems go to `errors` instead of raising, since this runs in a thread."""
    label = f"session {number}"
    try:
        def load(page):
            reply = call(helper, "navigate", url=f"{ORIGIN}/{page}")
            ctx.expect(not reply.is_error, f"{label}: {page} did not load: {reply.text[:200]}")
            if route == "nsevent":
                switch_hosting(ctx, helper, "live")

        load(f"targeting.html?session={number}")
        page_value(helper, "__fixture.reset(); return true")
        for index in range(CLICKS_PER_SESSION):
            name = CLICK_NAMES[index % len(CLICK_NAMES)]
            reply = call(helper, "click", role="button", name=name, exact=True)
            ctx.expect(not reply.is_error, f"{label}: click {index + 1} on {name}: {reply.text[:300]}")
            counts["click"] += 1
        tally = page_value(helper, "return __fixture.report().state.click_total ?? 0")
        ctx.expect(tally == CLICKS_PER_SESSION, f"{label}: targeting.html counted {tally} clicks, wanted {CLICKS_PER_SESSION}")

        load("press-keys.html")
        fills = FILLS_PER_SESSION + (PRESSES_PER_SESSION if route == "js" else 0)
        value = ""
        for index in range(fills):
            value = f"fx-s{number}-{index}"
            reply = call(helper, "fill", fields=[{"role": "textbox", "name": "Press field", "value": value}])
            ctx.expect(not reply.is_error, f"{label}: fill {index + 1}: {reply.text[:300]}")
            counts["fill"] += 1
        shown = page_value(helper, "return document.getElementById('field').value")
        ctx.expect(shown == value, f"{label}: the field holds {shown!r}, wanted {value!r}")
        if route != "js":
            page_value(helper, "__fixture.reset(); return true")
            for index in range(PRESSES_PER_SESSION):
                key = PRESS_CYCLE[index % len(PRESS_CYCLE)]
                reply = call(helper, "press", key=key)
                ctx.expect(not reply.is_error, f"{label}: press {index + 1} ({key}): {reply.text[:300]}")
                counts["press"] += 1
            # Counted in the page: the whole key log is over the inline limit.
            downs = page_value(helper, "const d = (__fixture.report().state.keys || []).filter(k => k.type === 'keydown'); "
                                       "return { count: d.length, trusted: d.filter(k => k.isTrusted === true).length }") or {}
            ctx.expect(downs.get("count") == PRESSES_PER_SESSION and downs.get("trusted") == PRESSES_PER_SESSION,
                       f"{label}: the page saw {downs}, wanted {PRESSES_PER_SESSION} trusted keydowns")
    except Exception as error:  # noqa: BLE001 - reported by the case after the join
        errors.append(str(error))


def invisible_100_actions_3_sessions(ctx):
    """ofs-5uz.17, the 'truly invisible' decision as a test: 3 sessions act at once, 36 actions each (16 clicks on
    targeting.html, then 8 fills and 12 key presses on press-keys.html; 20 fills on --route js, which presses no keys),
    108 in all, each reaching its page. While they run the app stays an agent app with no Dock icon (LaunchServices'
    type UIElement, read before, every second and after). The runner's invariants around the case check the rest: the
    app's counters (no activation, no window on a display, no frontmost change, nothing active outside an injection)
    stay at 0, and no unattributed frontmost change is seen. Runs on every --route; on nsevent each page is made live
    (parked at alpha 0 off every display) after it loads."""
    ensure_fixture_server()
    route = ctx.route
    helpers = [ctx.helper() for _ in range(SESSION_COUNT)]
    pid = app_pid(ctx)
    types = [application_type(pid)]
    errors, counts = [], {"click": 0, "fill": 0, "press": 0}
    started = time.monotonic()
    threads = [threading.Thread(target=act_in_session, args=(ctx, helper, number, route, errors, counts))
               for number, helper in enumerate(helpers, start=1)]
    [thread.start() for thread in threads]
    while any(thread.is_alive() for thread in threads):
        types.append(application_type(pid))
        time.sleep(1)
    [thread.join() for thread in threads]
    types.append(application_type(pid))
    took = time.monotonic() - started
    total = sum(counts.values())
    ctx.record(actions=counts, total_actions=total, seconds=round(took, 1), application_types=sorted(set(map(str, types))),
               type_samples=len(types))
    ctx.expect(not errors, f"{len(errors)} session(s) failed: {errors}")
    ctx.expect(total >= 100, f"only {total} actions ran: {counts}")
    ctx.expect(all(kind == "UIElement" for kind in types), f"the app was not an agent app throughout (a Dock icon): {sorted(set(map(str, types)))}")


CASES = {
    "invisible-100-actions-3-sessions": invisible_100_actions_3_sessions,
    "live-close-no-window-leak": live_close_no_window_leak,
    "live-windows-policy": live_windows_policy,
    "live-session-one-window": live_session_one_window,
}

# How each case may run under harness/e2e.zsh --parallel (harness/e2e/scopes.py): "session-local" when it touches only
# the pages of the sessions it starts, "app-global: <why>" when it must run alone.
SCOPES = {
    "invisible-100-actions-3-sessions": "app-global: drives three sessions of its own and samples the app's Dock state",
    "live-close-no-window-leak": "app-global: counts every window the app lists",
    "live-windows-policy": "app-global: checks every window the app has",
    "live-session-one-window": "app-global: counts the app's host windows",
}
