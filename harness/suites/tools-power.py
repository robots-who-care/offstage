"""The tools-power suite: the power tools through the real helper and app (M5).

Implemented: tool-tabs (ofs-5uz.6), tool-evaluate (ofs-5uz.7; its repeatable retry after a navigation, ofs-5uz.4), tool-screenshot (ofs-5uz.11), tool-steps (ofs-5uz.10), tool-fetch (ofs-5uz.9), and tool-requests and requests-fill-locked (ofs-xqd.3).

While a session has more than one open tab the agent opened, a call that names no tab is refused (ofs-5uz.28), so
tool-tabs names its tab once it has opened a second one, and checks the refusal on the way.
"""

import json
import os
import re
import struct
import sys
import time
import urllib.request
import uuid
import zlib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from skeleton import INLINE_LIMIT, MARKER_CLOSE, MARKER_OPEN, ORIGIN, PREVIEW_LENGTH, ReadReply, Reply, ensure_fixture_server, spill_folder  # noqa: E402

TARGET_TITLE = "Fixture nav target"
STATES_TITLE = "Fixture control states"
STAMP_TITLE = "Fixture reload stamp"
OPENER_TITLE = "Fixture tabs opener"
POPUP_TITLE = "Fixture tabs popup"

_ENTRY = re.compile(r"^(\S+)(?: \((.*)\))?$")


def tabs(helper, **arguments):
    return Reply(helper.call("tabs", arguments, timeout=60))


def navigate(helper, **arguments):
    return Reply(helper.call("navigate", arguments, timeout=60))


def listing(helper):
    """The tab list as [{id, current, opened_by, url, title}], oldest first."""
    reply = tabs(helper, action="list")
    entries = []
    for line in reply.text.splitlines():
        if line.startswith("  url: ") and entries:
            entries[-1]["url"] = line[len("  url: "):]
        elif line.startswith("  title: ") and entries:
            entries[-1]["title"] = line[len("  title: "):]
        elif not line.startswith((" ", "<")) and (match := _ENTRY.match(line)) and re.fullmatch(r"[0-9a-f-]{36}", match.group(1)):
            flags = match.group(2) or ""
            opener = re.search(r"opened by (\S+?)(?:,|$)", flags)
            entries.append({"id": match.group(1), "current": flags.split(", ")[0] == "current",
                            "opened_by": opener.group(1) if opener else None, "url": None, "title": None})
    return reply, entries


TAB_POLL_SECONDS = 0.05  # between tab lists while a popup opens or closes; each list is one quick tools/call


def wait_for_tabs(ctx, helper, condition, what, seconds=15):
    """Polls the tab list until `condition(entries)` holds; popups arrive after the page script runs."""
    deadline = time.monotonic() + seconds
    entries = []
    while time.monotonic() < deadline:
        _, entries = listing(helper)
        if condition(entries):
            return entries
        time.sleep(TAB_POLL_SECONDS)
    ctx.expect(False, f"timed out waiting for {what}; the tabs were {entries}")


def three_tabs(ctx, helper):
    """Opens three tabs: nav target, states, and a blank one. Returns their ids."""
    first = tabs(helper, action="new", url=f"{ORIGIN}/nav-target.html")
    ctx.expect(not first.is_error and first.title == TARGET_TITLE, f"the first tab did not load: {first.text}")
    second = tabs(helper, action="new", url=f"{ORIGIN}/states.html")
    ctx.expect(not second.is_error and second.title == STATES_TITLE, f"the second tab did not load: {second.text}")
    ctx.expect(not tabs(helper, action="new").is_error, "a blank tab did not open")
    _, entries = listing(helper)
    ctx.expect(len(entries) == 3, f"expected three tabs: {entries}")
    return [entry["id"] for entry in entries]


def check_three_tab_list(ctx, helper, ids):
    reply, entries = listing(helper)
    ctx.expect("3 open tabs." in reply.outcome, f"outcome {reply.outcome!r}")
    ctx.expect([e["id"] for e in entries] == ids, f"ids changed: {entries}")
    ctx.expect(entries[0]["url"] == f"{ORIGIN}/nav-target.html" and entries[0]["title"] == TARGET_TITLE, f"tab 1: {entries[0]}")
    ctx.expect(entries[1]["url"] == f"{ORIGIN}/states.html" and entries[1]["title"] == STATES_TITLE, f"tab 2: {entries[1]}")
    ctx.expect(entries[2]["url"] == "about:blank", f"the blank tab: {entries[2]}")
    ctx.expect([e["id"] for e in entries if e["current"]] == [ids[2]], f"the newest tab should be current: {entries}")


def check_select_and_close(ctx, helper, ids):
    """Select makes a tab current; with three agent tabs a navigate that names none is refused and loads nothing
    (ofs-5uz.28), and one that names the tab acts on it alone; close forgets a tab; closing back to one agent tab lets
    calls name none again."""
    selected = tabs(helper, action="select", tab=ids[0])
    ctx.expect(not selected.is_error and "is now current" in selected.outcome, f"select failed: {selected.text}")
    _, entries = listing(helper)
    ctx.expect([e["id"] for e in entries if e["current"]] == [ids[0]], f"select did not make the tab current: {entries}")
    stamped = f"{ORIGIN}/reload-stamp.html"
    refused = navigate(helper, url=stamped)
    ctx.expect(refused.is_error and refused.outcome.startswith("Nothing was sent: 3 tabs that agents opened are open"),
               f"a navigate naming no tab with three agent tabs was not refused: {refused.text}")
    ctx.expect(all(tab in refused.text.split(MARKER_OPEN)[0] for tab in ids), f"the refusal does not name every tab: {refused.text}")
    landed = navigate(helper, url=stamped, tab=ids[0])
    ctx.expect(not landed.is_error and landed.title == STAMP_TITLE, f"navigate naming the selected tab failed: {landed.text}")
    _, entries = listing(helper)
    ctx.expect(entries[0]["url"] == stamped, f"navigate did not act on the named tab: {entries}")
    ctx.expect(entries[1]["url"] == f"{ORIGIN}/states.html", f"navigate touched another tab: {entries}")

    closed = tabs(helper, action="close", tab=ids[1])
    ctx.expect(not closed.is_error and "Closed tab" in closed.outcome, f"close failed: {closed.text}")
    _, entries = listing(helper)
    ctx.expect([e["id"] for e in entries] == [ids[0], ids[2]], f"close left {entries}")
    gone = tabs(helper, action="select", tab=ids[1])
    ctx.expect(gone.is_error, f"a closed tab could be selected: {gone.text}")
    closed = tabs(helper, action="close", tab=ids[2])
    ctx.expect(not closed.is_error and f"Tab {ids[0]} is current" in closed.outcome, f"closing the blank tab failed: {closed.text}")


def press_sign_in(ctx, helper, **arguments):
    """Clicks the opener's button, whose handler opens the popup. A page's own script gets null from window.open
    (ofs-deg), so the click comes from evaluate, whose call carries a user gesture (measured in ofs-5uz.7). The click
    tool (ofs-vhe.18) could do this with a trusted click; this case keeps evaluate's, the path it measured."""
    clicked = evaluate(helper, "document.getElementById('open').click()", world="page", **arguments)
    ctx.expect(not clicked.is_error, f"clicking the opener's button failed: {clicked.text}")


def check_popup_becomes_hidden_tab(ctx, helper):
    """A page opens a popup: it is a tab, tied to its opener, and does not take over. With one agent tab and the popup,
    calls that name no tab still work (popups do not count toward ofs-5uz.28's rule) and act on the opener."""
    _, before = listing(helper)
    current = next(e["id"] for e in before if e["current"])
    opened = navigate(helper, url=f"{ORIGIN}/tabs-opener.html?mode=stay")
    ctx.expect(not opened.is_error and opened.title == OPENER_TITLE, f"the opener did not load: {opened.text}")
    press_sign_in(ctx, helper)
    entries = wait_for_tabs(ctx, helper, lambda found: len(found) == len(before) + 1, "the popup to appear")
    popup = entries[-1]
    ctx.expect(popup["opened_by"] == current, f"the popup should name its opener {current}: {popup}")
    ctx.expect([e["id"] for e in entries if e["current"]] == [current], f"the popup took over: {entries}")
    entries = wait_for_tabs(ctx, helper, lambda found: found[-1]["title"] == POPUP_TITLE, "the popup to load")
    read = ReadReply(helper.call("read", {}, timeout=60))
    ctx.expect(not read.is_error and read.title == OPENER_TITLE, f"with one agent tab and a popup, a read naming no tab failed: {read.text[:400]}")
    tabs(helper, action="select", tab=popup["id"])
    closed = tabs(helper, action="close", tab=popup["id"])
    ctx.expect(not closed.is_error and f"Tab {current} is current" in closed.outcome,
               f"closing the popup should hand current back to its opener: {closed.text}")


def check_oauth_popup(ctx, helper):
    """An OAuth-style popup posts to its opener and closes itself; only the opener is left. It runs in a second agent
    tab, so each call names it (ofs-5uz.28), by the id that leads tabs new's reply."""
    new = tabs(helper, action="new")
    tab = new.outcome.split(":", 1)[0]
    ctx.expect(not new.is_error and re.fullmatch(r"[0-9a-f-]{36}", tab), f"tabs new did not lead with the tab's id: {new.text}")
    opened = navigate(helper, url=f"{ORIGIN}/tabs-opener.html?mode=oauth", tab=tab)
    ctx.expect(not opened.is_error, f"the opener did not load: {opened.text}")
    press_sign_in(ctx, helper, tab=tab)
    entries = wait_for_tabs(ctx, helper, lambda found: any(e["title"] == "Fixture tabs opener got oauth-done" for e in found),
                            "the opener to hear from the popup")
    entries = wait_for_tabs(ctx, helper, lambda found: not any(e["opened_by"] for e in found), "the popup to close")
    ctx.expect(sum(1 for e in entries if e["current"]) == 1, f"exactly one tab should be current: {entries}")


def tool_tabs(ctx):
    """ofs-5uz.6: with 3 tabs, list reports id, URL and title and select and close work; a popup is
    a hidden tab; an OAuth-style popup posts to its opener and closes. The runner's invariants
    check that no Offstage window reached a display during the case."""
    ensure_fixture_server()
    helper = ctx.helper()
    ctx.expect(tabs(helper, action="list").outcome.startswith("There are no open tabs"), "a new session should have no tabs")
    ids = three_tabs(ctx, helper)
    check_three_tab_list(ctx, helper, ids)
    check_select_and_close(ctx, helper, ids)
    check_popup_becomes_hidden_tab(ctx, helper)
    check_oauth_popup(ctx, helper)


EVALUATE_TITLE = "Fixture evaluate"


def evaluate(helper, script, **arguments):
    return ReadReply(helper.call("evaluate", {"script": script, **arguments}, timeout=60))


def block(reply):
    """The lines inside the reply's untrusted block, after its notice line."""
    inside = reply.text.partition(MARKER_OPEN + "\n")[2].rpartition("\n" + MARKER_CLOSE)[0]
    return inside.split("\n")[1:]


def check_evaluate_worlds(ctx, helper, address):
    """A page global is seen in the page world only, the page's JSON.stringify does not reach the isolated world,
    and arguments are bound as variables in both."""
    isolated = evaluate(helper, "return typeof window.pageSecretValue")
    ctx.expect(not isolated.is_error and isolated.body == '"undefined"', f"the isolated world saw the page global: {isolated.text}")
    ctx.expect(isolated.outcome == "The script ran in the isolated world and returned a string of 9 characters.", f"outcome {isolated.outcome!r}")
    page = evaluate(helper, "return window.pageSecretValue", world="page")
    ctx.expect(not page.is_error and page.body == '"fx-page-global-41c7"', f"the page world did not see the page global: {page.text}")
    ctx.expect(page.outcome.startswith("The script ran in the page's world"), f"outcome {page.outcome!r}")
    stringify = evaluate(helper, "return JSON.stringify({ a: 1 })")
    ctx.expect(stringify.body == '"{\\"a\\":1}"', f"the page's JSON.stringify reached the isolated world: {stringify.text}")
    bound = evaluate(helper, "return { sum: first + second.length, heading: document.getElementById(id).textContent }",
                     arguments={"first": 2, "second": [1, 2, 3], "id": "heading"}, world="page")
    ctx.expect(not bound.is_error and json.loads(bound.body) == {"heading": "Evaluate fixture", "sum": 5}, f"arguments: {bound.text}")
    ctx.expect(bound.has_block and bound.url == address and bound.title == EVALUATE_TITLE, f"no url and title in the block: {bound.text}")
    ctx.expect(bound.text.rstrip("\n").endswith(MARKER_CLOSE) and bound.text.count(MARKER_OPEN) == 1, f"the result is not in the untrusted block: {bound.text}")


def check_evaluate_spill(ctx, helper):
    """An oversized result is a 0600 file in the session's spill folder holding the whole JSON; the reply gives its path,
    size and a head, all under the untrusted label."""
    reply = evaluate(helper, "return 'x'.repeat(20000) + document.title")
    ctx.expect(not reply.is_error, f"the large result failed: {reply.text[:400]}")
    ctx.expect(reply.outcome == "The script ran in the isolated world and returned a string of 20016 characters.", f"outcome {reply.outcome!r}")
    ctx.expect(reply.facts.get("spilled", "").startswith(f"the text is over {INLINE_LIMIT} characters"), f"not spilled: {reply.facts}")
    path = Path(reply.facts.get("file", ""))
    ctx.expect(path.parent == spill_folder(helper.session) and path.is_file(), f"spill file {path}")
    ctx.expect(oct(path.stat().st_mode & 0o777) == "0o600", f"spill file mode {oct(path.stat().st_mode & 0o777)}")
    full = path.read_text(encoding="utf-8")
    ctx.expect(json.loads(full) == "x" * 20000 + EVALUATE_TITLE, f"the file does not hold the whole result ({len(full)} characters)")
    ctx.expect(reply.facts.get("size", "").startswith(f"{len(full)} characters, {path.stat().st_size} bytes"), f"size {reply.facts.get('size')!r}")
    preview = reply.body.split("\n", 1)[1] if "\n" in reply.body else ""
    ctx.expect(len(preview) == PREVIEW_LENGTH and full.startswith(preview), "the inline head is not the file's start")
    ctx.expect(reply.has_block and len(reply.text) < INLINE_LIMIT, f"{len(reply.text)} characters inline")


def check_evaluate_failures(ctx, helper):
    """A script error is a tool error naming the exception and its line, its message only in the block (and its name
    too when the page chose it); a held confirm fails the call at once, naming the dialog, and the dialog tool answers
    it."""
    thrown = evaluate(helper, "const missing = null;\nreturn missing.property")
    ctx.expect(thrown.is_error, f"a throwing script was not an error: {thrown.text}")
    ctx.expect(thrown.outcome == "The script threw TypeError at line 2, column 15; what it did before that stays done. "
               "Fix the script and run it again.", f"outcome {thrown.outcome!r}")
    ctx.expect(any(line.startswith("exception: TypeError: null is not an object") for line in block(thrown)),
               f"the message is not in the block: {thrown.text}")
    ctx.expect("null is not an object" not in thrown.text.partition(MARKER_OPEN)[0], f"the message is outside the block: {thrown.text}")
    chosen = evaluate(helper, "throw { name: 'FxChosenName', message: 'fx-chosen-message' }")
    ctx.expect(chosen.is_error and chosen.outcome == "The script threw an exception; what it did before that stays done. "
               "Fix the script and run it again.", f"a page-chosen name reached the outcome: {chosen.text}")
    ctx.expect("exception: FxChosenName: fx-chosen-message" in block(chosen), f"the chosen name is not in the block: {chosen.text}")
    ctx.expect("FxChosenName" not in chosen.text.partition(MARKER_OPEN)[0], f"the chosen name is outside the block: {chosen.text}")
    syntax = evaluate(helper, "document.title = 'fx-syntax-ran';\nreturn (;")
    ctx.expect(syntax.is_error and syntax.outcome.startswith("The script did not run: it has a SyntaxError at line 2."), f"syntax: {syntax.text}")
    title = evaluate(helper, "return document.title", world="page")
    ctx.expect(title.body == json.dumps(EVALUATE_TITLE), f"a script with a syntax error ran: {title.text}")

    started = time.monotonic()
    held = evaluate(helper, "return confirm('fx-evaluate-confirm')", world="page")
    elapsed = time.monotonic() - started
    ctx.expect(held.is_error and held.outcome.startswith("blocked: a confirm (dialog 1) is open on tab"), f"the confirm did not end the call: {held.text}")
    ctx.expect("If the script opened it, the script waits there" in held.outcome, f"no hint about the waiting script: {held.outcome!r}")
    ctx.expect(elapsed < 10, f"the call took {elapsed:.1f} s with a confirm held")
    refused = evaluate(helper, "return 1")
    ctx.expect(refused.is_error and refused.outcome.startswith("blocked: a confirm (dialog 1)"), f"a call ran while the confirm was held: {refused.text}")
    answered = Reply(helper.call("dialog", {"action": "accept"}, timeout=60))
    ctx.expect(not answered.is_error, f"the dialog tool did not answer the confirm: {answered.text}")
    after = evaluate(helper, "return 'fx-after'")
    ctx.expect(not after.is_error and after.body == '"fx-after"', f"evaluate did not work after the answer: {after.text}")


def tool_evaluate(ctx):
    """ofs-5uz.7: evaluate runs in the isolated world by default and in the page's world when asked; a page global is
    visible only in the page world; arguments bind; the result is JSON in the untrusted block, spilled to a 0600 file
    with its path and size when it is over the inline limit; script errors and a held confirm are tool errors. The
    profile switch and the fill lock are covered by the Swift tests (no e2e control sets them)."""
    ensure_fixture_server()
    helper = ctx.helper()
    address = f"{ORIGIN}/evaluate.html"
    opened = navigate(helper, url=address)
    ctx.expect(not opened.is_error and opened.title == EVALUATE_TITLE, f"the fixture did not load: {opened.text}")
    check_evaluate_worlds(ctx, helper, address)
    check_evaluate_spill(ctx, helper)
    check_evaluate_failures(ctx, helper)
    check_evaluate_repeatable(ctx, helper)


REPEATABLE_SCRIPT = """const doc = new URLSearchParams(location.search).get('doc') || '1';
if (doc === '1') { setTimeout(() => location.assign(location.pathname + '?doc=2'), 100); await new Promise(r => setTimeout(r, 10000)); }
return doc;"""
RAN_AGAIN = "retried: the page loaded another document while the script ran, so it was run again in the new one"


def check_evaluate_repeatable(ctx, helper):
    """ofs-5uz.4: a script marked repeatable that the page cuts off by loading another document runs once more in the new
    one: no error, the retried line before the untrusted block, the new document's answer and address. A non-boolean
    repeatable is an invalid request. No unmarked version here: it would wait for the old document's collector or the
    30 s timeout (the Swift NavigationRetryTests cover it)."""
    opened = navigate(helper, url=f"{ORIGIN}/nav-retry.html?doc=1")
    ctx.expect(not opened.is_error, f"nav-retry.html did not load: {opened.text}")
    ran = evaluate(helper, REPEATABLE_SCRIPT, repeatable=True)
    ctx.expect(not ran.is_error, f"the repeatable script failed: {ran.text}")
    ctx.expect(RAN_AGAIN in ran.text.partition(MARKER_OPEN)[0], f"no retried line before the block: {ran.text}")
    ctx.expect(ran.body == json.dumps("2"), f"not the new document's answer: {ran.body!r}")
    ctx.expect(ran.url is not None and "doc=2" in ran.url, f"not the new document's address: {ran.url!r}")
    wrong = evaluate(helper, "return 1", repeatable="yes")
    ctx.expect(wrong.is_error and "repeatable must be true or false" in wrong.text, f"repeatable 'yes' was accepted: {wrong.text}")


SCREENSHOT_TITLE = "Screenshot fixture"
MEDIA_TITLE = "Screenshot media"
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


def screenshot(helper, **arguments):
    """The raw response, for its content items, and its Reply."""
    response = helper.call("screenshot", arguments, timeout=60)
    return response, Reply(response)


def png_pixels(data):
    """(width, height, rgb(x, y)) of an 8-bit, non-interlaced RGB or RGBA PNG, decoded with zlib alone; None for any
    other file. The screenshot tool writes such PNGs (ImageIO from an 8-bit sRGB image)."""
    if data[:8] != PNG_SIGNATURE:
        return None
    at, header, packed = 8, None, b""
    while at + 8 <= len(data):
        length, kind = struct.unpack(">I4s", data[at:at + 8])
        body = data[at + 8:at + 8 + length]
        if kind == b"IHDR":
            header = struct.unpack(">IIBBBBB", body)
        elif kind == b"IDAT":
            packed += body
        elif kind == b"IEND":
            break
        at += 12 + length
    if header is None:
        return None
    width, height, depth, color, _, _, interlace = header
    if depth != 8 or color not in (2, 6) or interlace != 0:
        return None
    step = 4 if color == 6 else 3
    stride = width * step
    raw = zlib.decompress(packed)
    rows, previous = [], bytearray(stride)
    for y in range(height):
        start = y * (stride + 1)
        kind, row = raw[start], bytearray(raw[start + 1:start + 1 + stride])
        for i in range(stride):
            left = row[i - step] if i >= step else 0
            up = previous[i]
            corner = previous[i - step] if i >= step else 0
            if kind == 1:
                row[i] = (row[i] + left) & 0xFF
            elif kind == 2:
                row[i] = (row[i] + up) & 0xFF
            elif kind == 3:
                row[i] = (row[i] + (left + up) // 2) & 0xFF
            elif kind == 4:
                guess = left + up - corner
                pa, pb, pc = abs(guess - left), abs(guess - up), abs(guess - corner)
                row[i] = (row[i] + (left if pa <= pb and pa <= pc else up if pb <= pc else corner)) & 0xFF
        rows.append(bytes(row))
        previous = row
    return width, height, lambda x, y: tuple(rows[y][x * step:x * step + 3])


def near(rgb, wanted, tolerance=8):
    return all(abs(a - b) <= tolerance for a, b in zip(rgb, wanted))


def check_screenshot_reply(ctx, helper, label, response, reply, size, lines):
    """The reply is one text item of `lines` lines holding no image data, and its last two lines name a 0600 PNG of
    `size` (width, height) in the session's spill folder with its pixels and bytes. Returns the PNG's pixel reader."""
    ctx.expect(not reply.is_error, f"{label}: the screenshot failed: {reply.text[:400]}")
    content = ((response or {}).get("result") or {}).get("content") or []
    ctx.expect([item.get("type") for item in content] == ["text"], f"{label}: content items {[item.get('type') for item in content]}")
    ctx.expect("iVBORw0KGgo" not in reply.text and "data:image" not in reply.text, f"{label}: image data in the reply")
    ctx.expect(MARKER_OPEN not in reply.text, f"{label}: a page block in the reply: {reply.text}")
    text_lines = reply.text.rstrip("\n").split("\n")
    ctx.expect(len(text_lines) == lines, f"{label}: {len(text_lines)} lines, not {lines}: {reply.text}")
    path = Path(reply.facts.get("file", ""))
    ctx.expect(text_lines[-2] == f"file: {path}" and path.parent == spill_folder(helper.session), f"{label}: file {path}")
    ctx.expect(re.fullmatch(r"screenshot-\d+-[0-9a-f]{8}\.png", path.name), f"{label}: file name {path.name}")
    ctx.expect(path.is_file() and oct(path.stat().st_mode & 0o777) == "0o600", f"{label}: {path} missing or not 0600")
    data = path.read_bytes()
    decoded = png_pixels(data)
    ctx.expect(decoded is not None, f"{label}: {path} is not an 8-bit RGB or RGBA PNG (starts {data[:16]!r})")
    width, height, rgb = decoded
    ctx.expect((width, height) == size, f"{label}: the PNG is {width}x{height}, not {size[0]}x{size[1]}")
    ctx.expect(text_lines[-1] == f"size: {width}x{height} pixels, {len(data)} bytes", f"{label}: size line {text_lines[-1]!r}")
    return rgb


def automatic_switches(ctx, session):
    """The session browser's `automatic_switches` in `status --json`, oldest first."""
    report = ctx.scenarios.status_report(windows=False)
    ctx.expect(report is not None, "status --json was not answered")
    record = next((s for s in report.get("sessions", []) if s.get("claude_session_id") == session), None)
    ctx.expect(record is not None and record.get("browser"), f"status --json has no browser for the session: {record}")
    return record["browser"].get("automatic_switches") or []


def check_screenshot_viewport(ctx, helper):
    """The viewport is a 1280x800 PNG, one pixel per CSS pixel, with the fixture's red block at the top left and blue
    block at the bottom right on white; the reply is three lines."""
    response, reply = screenshot(helper)
    ctx.expect(reply.outcome == "Took a screenshot of the viewport (1280x800 CSS pixels) and saved it as a PNG.", f"outcome {reply.outcome!r}")
    rgb = check_screenshot_reply(ctx, helper, "viewport", response, reply, (1280, 800), 3)
    for name, x, y, wanted in (("red", 100, 50, (255, 0, 0)), ("blue", 1180, 750, (0, 0, 255)), ("white", 900, 100, (255, 255, 255))):
        ctx.expect(near(rgb(x, y), wanted), f"viewport: {name} at {x},{y} is {rgb(x, y)}")


def check_screenshot_element(ctx, helper):
    """An element by ref from a read: the purple Far button, 3,000 px down, is scrolled into view and captured as a
    160x60 PNG, and the reply says it scrolled; an element target with no ref is an invalid request."""
    read = ReadReply(helper.call("read", {"mode": "snapshot"}, timeout=90))
    ctx.expect(not read.is_error, f"read failed: {read.text[:400]}")
    listing_path = Path(read.facts.get("file", ""))
    ctx.expect(listing_path.is_file(), f"the read saved no snapshot file: {read.facts}")
    far = next((match.group(1) for line in listing_path.read_text(encoding="utf-8").splitlines()
                if line.lstrip().startswith('- button "Far" ') and (match := re.search(r"\[ref=([^\]]+)\]", line))), None)
    ctx.expect(far is not None, "the snapshot lists no Far button with a ref")
    response, reply = screenshot(helper, target="element", ref=far)
    ctx.expect(re.fullmatch(rf"Took a screenshot of ref {re.escape(far)} \(160x60 CSS pixels at \d+,\d+ in the viewport\) and saved it as a PNG\.",
                            reply.outcome), f"outcome {reply.outcome!r}")
    ctx.expect(reply.text.split("\n")[1] == "Scrolled the element into view first: no part of it was in the viewport. The page can "
               "see that scroll.", f"no scroll line: {reply.text}")
    rgb = check_screenshot_reply(ctx, helper, "element", response, reply, (160, 60), 4)
    ctx.expect(near(rgb(80, 30), (128, 0, 128)), f"element: the Far button's center is {rgb(80, 30)}, not purple")

    _, missing = screenshot(helper, target="element")
    ctx.expect(missing.is_error and missing.text.startswith("invalid request: an element screenshot needs ref"), f"no ref: {missing.text}")
    ctx.expect("file" not in missing.facts, f"a refused screenshot named a file: {missing.text}")


def check_screenshot_renders(ctx, helper):
    """A page whose hidden capture holds videos with no frame and canvases drawn only in animation frames renders for
    the capture in its parked window (alpha 0, off every display: the runner's window probe holds the case to that); the
    image holds the video's cyan and the animation-frame WebGL canvas's orange. Three ways are right. The app goes live on
    demand (ofs-57v.15, ofs-24d): the page asks for animation frames while hidden, so the screenshot takes the tab live in
    place before the capture (its reply's notice says the tab went live and went on with the screenshot, status lists one switch
    with a `live on demand (screenshot)` reason), and the capture is live, with no rendering line; or, when the
    navigate's settle reached its cap on the page, that settle took it live (`live on demand (settle)`) and the capture is
    live with no switch of its own. Without going live on demand, the screenshot's detour: the tab goes live for the
    capture and back to hidden, the reply says the page rendered, and status lists both switches."""
    before = len(automatic_switches(ctx, helper.session))
    address = f"{ORIGIN}/screenshot-media.html"
    opened = navigate(helper, url=address)
    ctx.expect(not opened.is_error and opened.title == MEDIA_TITLE, f"the media fixture did not load: {opened.text}")
    on_load = automatic_switches(ctx, helper.session)[before:]
    on_settle = any((switch.get("reason") or "").startswith("live on demand (") for switch in on_load)
    time.sleep(1.0 if on_settle else 0.5)
    response, reply = screenshot(helper)
    ctx.expect(reply.outcome == "Took a screenshot of the viewport (1280x800 CSS pixels) and saved it as a PNG.", f"outcome {reply.outcome!r}")
    at_capture = "This tab went live: it was hidden, and its page " in reply.text and "and went on with the screenshot." in reply.text
    way = "settle" if on_settle else "screenshot" if at_capture else "detour"
    ctx.record(screenshot_way=way)
    if way == "settle":
        ctx.expect("This tab went live: it was hidden, and its page " in opened.text and "and let it settle again." in opened.text,
                   f"the navigate's reply does not say the tab went live: {opened.text}")
        ctx.expect(len(on_load) == 1 and on_load[0].get("to") == "live" and on_load[0].get("method") == "in-place"
                   and on_load[0].get("reason", "").startswith("live on demand (settle): the hidden page "),
                   f"status does not list the switch on demand: {on_load}")
        rgb = check_screenshot_reply(ctx, helper, "rendered", response, reply, (1280, 800), 3)
    elif way == "screenshot":
        ctx.expect(not on_load, f"the navigate switched hosting: {on_load}")
        ctx.expect("The hidden capture held" not in reply.text, f"a detour on a tab that went live first: {reply.text}")
        rgb = check_screenshot_reply(ctx, helper, "rendered", response, reply, (1280, 800), 4)
    else:
        rendering = reply.text.split("\n")[1] if "\n" in reply.text else ""
        ctx.expect(rendering.startswith("The hidden capture held 2 videos with no frame (a hidden page loads no video) and ")
                   and "so the page rendered for this capture (in its hidden window, off every display; " in rendering,
                   f"the page did not render for the capture: {reply.text}")
        ctx.expect("Its page was loaded again" in rendering or "kept the view it rendered in" in rendering, f"no return to hidden: {rendering}")
        rgb = check_screenshot_reply(ctx, helper, "rendered", response, reply, (1280, 800), 4)
    for name, x, y, wanted in (("video", 1000, 90, (0, 255, 255)), ("webgl-raf", 560, 250, (255, 128, 0)),
                               ("canvas2d-raf", 780, 250, (128, 0, 128))):
        ctx.expect(near(rgb(x, y), wanted), f"rendered: the {name} cell at {x},{y} is {rgb(x, y)}")
    switches = automatic_switches(ctx, helper.session)[before:]
    ctx.record(screenshot_switches=switches)
    if way == "settle":
        ctx.expect(len(switches) == 1, f"the capture of a live tab switched hosting: {switches}")
    elif way == "screenshot":
        ctx.expect(len(switches) == 1 and switches[0].get("to") == "live" and switches[0].get("method") == "in-place"
                   and (switches[0].get("reason") or "").startswith("live on demand (screenshot): the hidden page "),
                   f"status does not list the screenshot's switch on demand: {switches}")
    else:
        ctx.expect(len(switches) == 2 and switches[0].get("to") == "live" and switches[0].get("method") == "in-place"
                   and switches[1].get("to") == "hidden", f"status does not list the two switches: {switches}")


def tool_screenshot(ctx):
    """ofs-5uz.11: screenshot writes the viewport, or an element by ref, as a 0600 PNG in the session's spill folder and
    replies with its path and size only (no image data); a page that needs rendering goes live in its parked window: on
    demand before the capture (ofs-24d) or at a navigate's settle that reached its cap (ofs-57v.15), or for the capture and
    back. The fill lock, frames, cut and stale refs are covered by the Swift tests."""
    ensure_fixture_server()
    helper = ctx.helper()
    address = f"{ORIGIN}/screenshot.html"
    opened = navigate(helper, url=address)
    ctx.expect(not opened.is_error and opened.title == SCREENSHOT_TITLE, f"the fixture did not load: {opened.text}")
    check_screenshot_viewport(ctx, helper)
    check_screenshot_element(ctx, helper)
    check_screenshot_renders(ctx, helper)


STEPS_TITLE = "Fixture steps"
_STEP_HEADER = re.compile(r"^step (\d+) of (\d+): (\S+)( \(failed\))?$")


def steps(helper, plan, **arguments):
    """The raw response, for its content items, and its Reply."""
    response = helper.call("steps", {"steps": plan, **arguments}, timeout=180)
    return response, Reply(response)


def step_sections(text):
    """Each step of a combined steps reply as {number, of, tool, failed, lines}, in order: the lines under its header up
    to the next header or the closing not-run line."""
    sections = []
    for line in text.split("\n")[1:]:
        match = _STEP_HEADER.match(line)
        if match:
            sections.append({"number": int(match.group(1)), "of": int(match.group(2)), "tool": match.group(3),
                             "failed": match.group(4) is not None, "lines": []})
        elif sections and not line.startswith("not run: "):
            sections[-1]["lines"].append(line)
    return sections


def headers_outside_blocks(text):
    """True when every untrusted block that opens closes, and no step header sits inside one."""
    inside = False
    for line in text.split("\n"):
        if line == MARKER_OPEN:
            if inside:
                return False
            inside = True
        elif line == MARKER_CLOSE:
            if not inside:
                return False
            inside = False
        elif inside and _STEP_HEADER.match(line):
            return False
    return not inside


def check_steps_in_order(ctx, helper, address):
    """navigate, click, fill and read in one call: one text reply, a header per step in order, each step's reply whole
    under it, and the read sees what the click and the fill caused. steps.html shows each effect only after a 400 ms
    request, so the read has it only because every action settled before the next step started."""
    response, reply = steps(helper, [
        {"tool": "navigate", "arguments": {"url": address}},
        {"tool": "click", "arguments": {"role": "button", "name": "FxStepsAdd"}},
        {"tool": "fill", "arguments": {"fields": [{"role": "textbox", "name": "FxStepsNote", "value": "fx-steps-typed"}]}},
        {"tool": "read"},
    ])
    ctx.expect(not reply.is_error and reply.outcome == "Ran all 4 steps in order.", f"the steps did not all run: {reply.text[:1500]}")
    content = ((response or {}).get("result") or {}).get("content") or []
    ctx.expect([item.get("type") for item in content] == ["text"], f"not one combined text reply: {[item.get('type') for item in content]}")
    sections = step_sections(reply.text)
    ctx.expect([(s["number"], s["of"], s["tool"], s["failed"]) for s in sections]
               == [(1, 4, "navigate", False), (2, 4, "click", False), (3, 4, "fill", False), (4, 4, "read", False)],
               f"the step headers are not in order: {reply.text[:1500]}")
    firsts = [s["lines"][0] if s["lines"] else "" for s in sections]
    ctx.expect(firsts[0] == "Opened the page." and firsts[1].startswith("Clicked") and firsts[2].startswith("Filled")
               and firsts[3] == "Read the page as text.", f"a step's own reply is not under its header: {firsts}")
    for section in sections[1:3]:
        ctx.expect(any(line.startswith("settled in ") for line in section["lines"]), f"{section['tool']} did not settle: {section['lines']}")
    read = sections[3]["lines"] if len(sections) == 4 else []
    ctx.expect(f"title: {STEPS_TITLE}" in read, f"the read is not of the fixture: {read}")
    ctx.expect("fx-steps-clicks 1" in read and "fx-steps-note fx-steps-typed" in read,
               f"the read did not see the click's and the fill's settled effects: {read}")
    ctx.expect("fx-steps-log: add, note" in read, f"the page did not see the click, then the fill: {read}")
    ctx.expect(headers_outside_blocks(reply.text) and reply.text.count(MARKER_OPEN) == 4,
               f"each step should keep its own untrusted block, headers outside: {reply.text[:1500]}")
    ctx.expect(len(reply.text) <= INLINE_LIMIT, f"{len(reply.text)} characters inline")


def check_steps_failure(ctx, helper, address):
    """A plan whose step 2 clicks an element that is not there: the call is an error that names step 2 and its tool,
    carries the click's own reply, and lists steps 3 and 4 as not run; a read afterward shows the page saw neither."""
    fresh = address + "?run=2"
    _, reply = steps(helper, [
        {"tool": "navigate", "arguments": {"url": fresh}},
        {"tool": "click", "arguments": {"role": "button", "name": "FxStepsMissing"}},
        {"tool": "click", "arguments": {"role": "button", "name": "FxStepsNever"}},
        {"tool": "fill", "arguments": {"fields": [{"role": "textbox", "name": "FxStepsNote", "value": "fx-steps-never-typed"}]}},
    ])
    ctx.expect(reply.is_error and reply.outcome == "Step 2 of 4 (click) failed, so steps 3 and 4 were not run.",
               f"the failure does not name step 2: {reply.text[:1500]}")
    sections = step_sections(reply.text)
    ctx.expect([(s["number"], s["tool"], s["failed"]) for s in sections] == [(1, "navigate", False), (2, "click", True)],
               f"the headers should stop at the failed step 2: {reply.text[:1500]}")
    failed = sections[1]["lines"] if len(sections) == 2 else []
    ctx.expect(bool(failed) and failed[0].startswith('No element matches role button named "FxStepsMissing"'),
               f"the click's own reply is not under step 2: {failed}")
    ctx.expect(reply.text.rstrip("\n").split("\n")[-1] == "not run: step 3 (click), step 4 (fill)", f"no not-run line: {reply.text[-300:]}")
    after = ReadReply(helper.call("read", {}, timeout=60))
    ctx.expect(not after.is_error and after.url == fresh, f"the read after the failure is not of the fixture: {after.text[:400]}")
    ctx.expect("fx-steps-never untouched" in after.body and "fx-steps-note none" in after.body,
               f"a step after the failure reached the page: {after.body}")
    ctx.expect(re.search(r"^fx-steps-log:\s*$", after.body, re.MULTILINE) is not None, f"the page logged an action: {after.body}")


def check_steps_counted(ctx, helper):
    """status counts each step that ran as its tool's call, apart in tool_calls_in_steps, and each steps call as steps:
    two steps calls (4 steps, then 2 of 4), and the read after them."""
    report = ctx.scenarios.status_report(windows=False)
    ctx.expect(report is not None, "status --json was not answered")
    record = next((s for s in report.get("sessions", []) if s.get("claude_session_id") == helper.session), None)
    ctx.expect(record is not None, "status --json has no record of the session")
    calls, in_steps = record.get("tool_calls") or {}, record.get("tool_calls_in_steps") or {}
    ctx.record(steps_tool_calls=calls, steps_tool_calls_in_steps=in_steps)
    ctx.expect(calls == {"steps": 2, "navigate": 2, "click": 2, "fill": 1, "read": 2}, f"tool_calls {calls}")
    ctx.expect(in_steps == {"navigate": 2, "click": 2, "fill": 1, "read": 1}, f"tool_calls_in_steps {in_steps}")
    ctx.expect(record.get("tool_calls_total") == 9, f"tool_calls_total {record.get('tool_calls_total')}")


def tool_steps(ctx):
    """ofs-5uz.10: steps runs navigate, click, fill and read in order in one call, each action settled before the next,
    with one combined reply; a failing step stops the call, naming the step, and nothing after it reaches the page; status
    counts each step as its tool's call. The evaluate switch, the tab rule, secrets, the limits and the spill are covered
    by the Swift tests (StepsToolTests, StepsToolPageTests)."""
    ensure_fixture_server()
    helper = ctx.helper()
    address = f"{ORIGIN}/steps.html"
    check_steps_in_order(ctx, helper, address)
    check_steps_failure(ctx, helper, address)
    check_steps_counted(ctx, helper)


LOCAL_ORIGIN = f"http://localhost:{os.environ.get('FIXTURE_PORT2', '18462')}"


def fetch(helper, **arguments):
    return Reply(helper.call("fetch", arguments, timeout=60))


def tool_fetch(ctx):
    """ofs-5uz.9: fetch of the tab's own origin goes from the page, another origin over Offstage's own connection; status
    inline, the body in a 0600 file in the session's spill folder with a preview; a 404 is a reply, not an error; a
    non-HTTP scheme and an agent-supplied Cookie header are refused. (The login, cookie and read-only checks are the
    credentials suite's fetch-session-cookie-nowhere.)"""
    ensure_fixture_server()
    helper = ctx.helper()
    target = f"{ORIGIN}/nav-target.html"
    navigate(helper, url=target)

    same = fetch(helper, url=target)
    ctx.expect(same.outcome.startswith("Fetched with GET: status 200") and not same.is_error, f"same origin: {same.text[:400]!r}")
    ctx.expect("route: from the tab's page" in same.text, f"same origin did not go from the page: {same.text[:600]!r}")
    body = Path(same.facts.get("file", ""))
    ctx.expect(body.parent == spill_folder(helper.session) and body.is_file(), f"the body file {body} is not in the session's spill folder")
    if body.is_file():
        ctx.expect(oct(body.stat().st_mode & 0o777) == "0o600", f"the body file's mode is {oct(body.stat().st_mode & 0o777)}")
        ctx.expect(TARGET_TITLE in body.read_text(errors="replace"), "the body file does not hold the page")
    ctx.expect(TARGET_TITLE in same.text, "the reply has no preview of the body")

    other = fetch(helper, url=f"{LOCAL_ORIGIN}/nav-target.html")
    ctx.expect(other.outcome.startswith("Fetched with GET: status 200"), f"other origin: {other.text[:400]!r}")
    ctx.expect("route: Offstage's own connection" in other.text, f"another origin did not use Offstage's connection: {other.text[:600]!r}")

    missing = fetch(helper, url=f"{ORIGIN}/no-such-page.html")
    ctx.expect(missing.outcome.startswith("Fetched with GET: status 404") and not missing.is_error, f"a 404: {missing.text[:400]!r}")

    for arguments, what in (({"url": "file:///etc/hosts"}, "a file: address"),
                            ({"url": target, "headers": {"Cookie": "a=b"}}, "a Cookie header")):
        refused = fetch(helper, **arguments)
        ctx.expect(refused.is_error, f"{what} was not refused: {refused.text[:300]!r}")
        ctx.expect("a=b" not in refused.text, f"the refusal of {what} quotes the header value")


REQUESTS_PAGE = "requests.html"  # harness/fixtures/pages/requests.html: eight requests in a known order, then "fx-requests done"
REQUESTS_SETTLE_SECONDS = 20


def requests(helper, **arguments):
    return Reply(helper.call("requests", arguments, timeout=60))


def request_lines(reply):
    """The list's request lines (`#<n> <method> ...`) in the untrusted block."""
    return [line for line in reply.text.splitlines() if re.match(r"#\d+ ", line)]


def request_line(ctx, reply, pattern, what):
    """The one list line that matches `pattern` (a regex, matched whole), and its number."""
    found = [line for line in request_lines(reply) if re.fullmatch(pattern, line)]
    ctx.expect(len(found) == 1, f"want one line for {what}, found {len(found)}: {reply.text[-1500:]!r}")
    return (found[0], int(found[0][1:].split(" ", 1)[0])) if found else ("", 0)


def requests_settled(ctx, helper):
    """The list once the fixture page's eight requests have all answered (its frame's is the last); polls the tool, which
    sends nothing itself."""
    deadline = time.monotonic() + REQUESTS_SETTLE_SECONDS
    while True:
        reply = requests(helper, since="all")
        done = any(line.endswith("/api/delay?ms=0&tag=fx-requests-frame") for line in request_lines(reply))
        if (done and " open" not in reply.outcome) or reply.is_error or time.monotonic() > deadline:
            ctx.expect(done and not reply.is_error, f"the page's requests did not all answer: {reply.text[:1500]!r}")
            return reply
        time.sleep(0.25)


def fixture_marks(tag):
    """The rows the fixture server recorded from /api/mark with `tag` (a loopback read, no proxy)."""
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(f"{ORIGIN}/api/marks?tag={tag}", timeout=10) as answer:
        return json.loads(answer.read())


def open_requests_page(ctx, helper):
    """Loads the fixture page with a tag of this case's own for its POST, and waits for its requests."""
    tag = f"fx-requests-{uuid.uuid4().hex[:8]}"
    opened = navigate(helper, url=f"{ORIGIN}/{REQUESTS_PAGE}?tag={tag}")
    ctx.expect(not opened.is_error, f"{REQUESTS_PAGE} did not load: {opened.text[:400]!r}")
    return tag, requests_settled(ctx, helper)


def tool_requests(ctx):
    """ofs-xqd.3: requests lists the tab's requests (method, status, type, timing, document and frame, the address with its
    token hidden); a mark limits the next list to later requests; a GET's detail is fetched again from the page into a 0600
    file in the spill folder with a preview, and the list then shows that fetch as Offstage's; a POST's detail answers
    without a body and sends nothing (the fixture server counts the page's one POST). Filters, the cut, read-only and the
    pause are covered by the Swift tests (RequestsToolTests, RequestsTests)."""
    ensure_fixture_server()
    helper = ctx.helper()
    tag, listed = open_requests_page(ctx, helper)
    ctx.expect(listed.outcome.startswith("8 requests that the tab holds"), f"outcome {listed.outcome!r}")
    ctx.expect("format: #number method status type duration start document address." in listed.text, f"no format line: {listed.text[:800]!r}")
    timing = r"#\d+ {method} {status} {kind} \d+(?:\.\d)?m?s \+\d+\.\d{{3}}s d\d+ {frame} "
    o = re.escape(ORIGIN)
    expected = [
        ("the page", timing.format(method="GET", status=200, kind="document", frame="main") + o + re.escape(f"/{REQUESTS_PAGE}?tag={tag}")),
        ("the token GET", timing.format(method="GET", status=200, kind="fetch", frame="main") + o + re.escape("/api/token?step=get")),
        ("the token in a query", timing.format(method="GET", status=200, kind="fetch", frame="main") + o
         + re.escape("/api/delay?ms=0&tag=fx-requests-token&access_token=[redacted]")),
        ("the POST", timing.format(method="POST", status=204, kind="fetch", frame="main") + o + re.escape(f"/api/mark?tag={tag}&name=post&v=1")),
        ("the redirect", timing.format(method="GET", status=200, kind="fetch", frame="main") + o + re.escape("/redirect?hops=1&to=")
         + r"\S+" + re.escape(f" (redirected 302 to {ORIGIN}/api/delay?ms=0&tag=fx-requests-redirected)")),
        ("the missing image", timing.format(method="GET", status=404, kind="image", frame="main") + o + re.escape("/no-such-image.png")),
        ("the frame", timing.format(method="GET", status=200, kind="document", frame="frame") + o + re.escape("/requests-frame.html")),
        ("the frame's request", timing.format(method="GET", status=200, kind="fetch", frame="frame") + o
         + re.escape("/api/delay?ms=0&tag=fx-requests-frame")),
    ]
    numbers = {what: request_line(ctx, listed, pattern, what)[1] for what, pattern in expected}
    ctx.expect(fixture_server_token() not in listed.text, "the list shows the token")

    marked = requests(helper, mark=True)
    ctx.expect(not marked.is_error and marked.outcome.startswith("Marked after request #"), f"mark: {marked.text[:300]!r}")
    quiet = requests(helper)
    ctx.expect(quiet.outcome.startswith("No requests since the mark"), f"after the mark: {quiet.text[:300]!r}")
    evaluated = Reply(helper.call("evaluate", {"script": "await fetch('/api/delay?ms=0&tag=fx-requests-after'); return 1", "world": "page"},
                                  timeout=60))
    ctx.expect(not evaluated.is_error, f"the page's fetch: {evaluated.text[:300]!r}")
    after = requests(helper)
    ctx.expect(after.outcome.startswith("1 request since the mark"), f"after the page's fetch: {after.text[:600]!r}")
    request_line(ctx, after, timing.format(method="GET", status=200, kind="fetch", frame="main") + o + re.escape("/api/delay?ms=0&tag=fx-requests-after"),
                 "the request after the mark")

    detail = requests(helper, detail=numbers["the token GET"])
    ctx.expect(not detail.is_error and detail.outcome.startswith(f"Request #{numbers['the token GET']} (GET, status 200, ")
               and " fetched again with GET: status 200" in detail.outcome, f"GET detail: {detail.text[:600]!r}")
    ctx.expect("route: from the tab's page" in detail.text, f"the detail did not go from the page: {detail.text[:600]!r}")
    body = Path(detail.facts.get("file", ""))
    ctx.expect(body.parent == spill_folder(helper.session) and body.is_file() and body.name.startswith("requests-"),
               f"the detail's file {body} is not in the session's spill folder")
    if body.is_file():
        ctx.expect(oct(body.stat().st_mode & 0o777) == "0o600", f"the detail's file mode is {oct(body.stat().st_mode & 0o777)}")
        text = body.read_text(errors="replace")
        ctx.expect('"token"' in text and fixture_server_token() not in text, "the file does not hold the redacted body")
    ctx.expect("issued_for" in detail.text and fixture_server_token() not in detail.text, f"no redacted preview: {detail.text[:800]!r}")
    again = requests(helper, since="all", url="api/token")
    ctx.expect(len(request_lines(again)) == 2 and request_lines(again)[-1].endswith("/api/token?step=get (sent by Offstage's fetch)"),
               f"the detail's fetch is not listed as Offstage's: {again.text[-800:]!r}")

    spilled = sorted(spill_folder(helper.session).glob("*"))
    posted = requests(helper, detail=numbers["the POST"])
    ctx.expect(not posted.is_error and posted.outcome.startswith(f"Request #{numbers['the POST']} (POST, status 204, ")
               and "its request and response bodies are not available: Offstage records no bodies, and never sends a POST again"
               in posted.outcome, f"POST detail: {posted.text[:600]!r}")
    ctx.expect(sorted(spill_folder(helper.session).glob("*")) == spilled, "the POST's detail saved a file")
    marks = fixture_marks(tag)
    ctx.expect(len(marks) == 1, f"the fixture server saw {len(marks)} POSTs with this case's tag, want the page's one")
    ctx.record(requests_listed=len(request_lines(listed)))


def fixture_server_token():
    """The fixture server's token (harness/fixtures/server.py TOKEN), which /api/token answers."""
    source = (Path(__file__).resolve().parents[1] / "fixtures/server.py").read_text()
    return re.search(r'^TOKEN = "([^"]+)"', source, re.MULTILINE).group(1)


def requests_fill_locked(ctx):
    """ofs-xqd.3 under the fill lock: after a secret fill into the page's password field, not submitted, the list and a
    detail answer exactly what read answers (`fill-locked: ...`) and send nothing; a mark, which reads nothing of the page,
    still runs. Clearing the field lifts the lock and the list answers again."""
    if ctx.route not in (None, "spi", "js"):
        ctx.skip(f"a secret fill covers the SPI and script routes, not --route {ctx.route}")
    ensure_fixture_server()
    helper = ctx.helper()
    _, listed = open_requests_page(ctx, helper)
    _, number = request_line(ctx, listed, r"#\d+ GET 200 fetch .* " + re.escape(f"{ORIGIN}/api/token?step=get"), "the token GET")
    snapshot = Reply(helper.call("read", {"mode": "snapshot"}, timeout=90))
    match = re.search(r'^- textbox "FxRequestsSecret" \[ref=([^\]]+)\]', snapshot.text, re.MULTILINE)
    ctx.expect(match is not None, f"the snapshot lists no FxRequestsSecret field: {snapshot.text[:800]!r}")
    ref = match.group(1) if match else "?"
    secret = "fx-Requests-Secret-e2e-7d2a"
    filled = Reply(helper.call("fill", {"fields": [{"ref": ref, "value": secret, "secret": True}]}, timeout=90))
    ctx.expect(not filled.is_error, f"the secret fill failed: {filled.text[:400]!r}")

    read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(read.is_error and read.outcome.startswith("fill-locked: "), f"read was not refused: {read.text[:300]!r}")
    seen = len([line for line in request_lines(listed) if "/api/token" in line])
    for arguments in ({}, {"detail": number}, {"since": "all", "type": "api"}):
        locked = requests(helper, **arguments)
        ctx.expect(locked.is_error and locked.text == read.text, f"requests {arguments} was not refused with read's words: {locked.text[:400]!r}")
    marked = requests(helper, mark=True)
    ctx.expect(not marked.is_error and marked.outcome.startswith("Marked after request #"), f"a mark under the lock: {marked.text[:300]!r}")

    cleared = Reply(helper.call("fill", {"fields": [{"ref": ref, "value": ""}]}, timeout=90))
    ctx.expect(not cleared.is_error, f"clearing the field failed: {cleared.text[:300]!r}")
    unlocked = requests(helper, since="all", url="api/token")
    ctx.expect(not unlocked.is_error and len(request_lines(unlocked)) == seen, f"after clearing: {unlocked.text[-800:]!r}")
    replies = [listed, snapshot, filled, read, marked, cleared, unlocked]
    ctx.expect(not any(secret in reply.text for reply in replies), "a reply holds the secret")


CASES = {"tool-tabs": tool_tabs, "tool-evaluate": tool_evaluate, "tool-screenshot": tool_screenshot, "tool-steps": tool_steps,
         "tool-fetch": tool_fetch, "tool-requests": tool_requests, "requests-fill-locked": requests_fill_locked}

# How each case may run under harness/e2e.zsh --parallel (harness/e2e/scopes.py): "session-local" when it touches only
# the pages of the sessions it starts, "app-global: <why>" when it must run alone.
SCOPES = {
    "tool-tabs": "session-local",
    "tool-evaluate": "session-local",
    "tool-screenshot": "session-local",
    "tool-steps": "session-local",
    "tool-fetch": "session-local",
    "tool-requests": "session-local",
    "requests-fill-locked": "session-local",
}
