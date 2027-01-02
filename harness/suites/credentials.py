"""The credentials suite: sign_in (ofs-57v.8) and fill_totp (ofs-57v.9) through the real helper and app, on the run's
credential provider (harness/e2e/provider.py: the fixture provider unless --provider 1password).

Implemented: tool-sign-in, sign-in-match, sign-in-candidates, sign-in-origin-mismatch, sign-in-http-refused and
sign-in-no-form-cleared (ofs-57v.8), and sign-in-cross-origin-frame (ofs-285.1: sign-in.html from localhost in a frame of
harness/fixtures/pages/sign-in-frame.html on 127.0.0.1, read with refs into the frame, a 127.0.0.1 login refused as
origin_mismatch naming the frame's origin, then the frame's own login filled and submitted in the frame, every event
trusted). No case reaches no_matching_item: both fixture origins have logins, and no other
loopback origin reaches the fixture server; SignInTests (WebKitEngineTests) covers it with a fixture file of its own.

sign-in-live-on-demand (ofs-24d, written, not yet run against the app): sign-in.html?raf puts its form back only from
requestAnimationFrame, which a hidden tab never runs. The navigate settles hidden and a read reports the rendering wait with
no form; sign_in then takes the tab live in place before its form search (the credential trigger), finds and fills both
fields and signs in, and its reply says the tab went live and went on with the call.

On --route nsevent (ofs-781) each page is made live after it loads (`navigate`: the hosting dev hook, the window parked at
alpha 0 off every display), as the act suite does, since NSEvents go only to a page's own host window: the fills, one-time
codes, key presses and clicks then take the NSEvent route, which types every text per key from the start. A code field in a
frame stays input unavailable there too (the route types per key only into the main frame). A session the leak gate's
fault cases pin to the SPI route keeps its hidden hosting.

fill_totp's cases (ofs-57v.9) run on harness/fixtures/pages/totp-single.html, totp-six-box.html and totp-frame.html on
localhost, where the fixture provider has the `totp` login: tool-fill-totp (the tool end to end on a single field, the
login chosen without an id, no code where the provider has none, a code field in a frame), totp-single (one trusted
keydown and keyup per digit and no paste, and a page that rejects the code), totp-six-box (a split code typed from the
first box, reached from another) and totp-stuck (a page that keeps part of the code in a field it will not let be cleared:
reads go through scrubbed while evaluate stays refused, ofs-fwl). totp-split and totp-split-rejected (ofs-m0j) run on
totp-split.html, split code entries that submit themselves at the sixth digit: six boxes of a controlled component with
and without maxlength, keydown-driven boxes, one input under six display boxes and a one-time-code field; accepted with
no Enter of Offstage's own, rejected (the page empties the boxes: code_rejected, the page's error readable), and a wrong
code kept in boxes that take a removal only from Backspace (emptied by Backspace keys). A submit asks the fixture server (/api/totp-check)
whether the code is the `totp` item's for this period or a neighbor; the page then goes to <page>?verified=1. With the fixture provider a case checks that, and
that no code (this period's or a neighbor's) is in any reply, the helper's trace or log, or the session's spill folder.

The leak gate's forcing cases (ofs-57v.10) drive secrets down the paths a leak could hide in, for harness/leaks.zsh to
search afterward (harness/e2e.zsh --record <dir>, then harness/leaks.zsh <dir>): sign-in-password-retry (sign-in.html?nopaste
refuses pastes into the password field, so the fixture password goes in again per key; then again in a session pinned to the
SPI route with the dev fault whole-text-key-press, so the retry is one key press of the whole password, whose summary from
WebKit quotes it), totp-invalid-key-press (fill_totp with that fault: the code goes as one key press, an invalid key name)
and session-cookie-nowhere (a fixture login sets the HttpOnly sid cookie; whoami proves it went with a request). Each checks
the replies, the helper's trace, log and received lines and the spill folder itself; a fault case also checks the app's
log line that says the fault fired, and pins its session to the SPI route whatever --route says.

fetch-session-cookie-nowhere (ofs-5uz.9) logs in with the fetch tool's POST from the page, fetches /api/whoami from the page
and, from a tab on localhost, through Offstage's own connection with copied cookies (127.0.0.1's cookie answers there, and
localhost's own whoami answers 401), then checks read-only refusing a POST; the sid cookie's and the login token's values
are nowhere, for harness/leaks.zsh as well.

requests-token-nowhere (ofs-xqd.3) loads harness/fixtures/pages/requests.html, whose script fetches the fixture token
from /api/token and puts it in the query of its next request. The requests list shows that address with the token
hidden, and a url filter on part of the token matches nothing, since filters see only the shown address; the detail of
the /api/token GET fetches it again into a file whose token field is redacted, and the detail of the GET with the token
in its query fetches that address again with the token whole and shows it hidden. The token's value is in no reply,
the helper's trace or log, or the spill folder.

requests-bearer-replay (ofs-5uz.35) loads harness/fixtures/pages/requests-bearer.html, whose script calls /api/whoami
and /api/bearer-echo with the fixture token in an Authorization header (the test session has no sid cookie, so only the
header gets a 200). Each GET's detail is fetched again with the page's headers: 200, the block lists Authorization as
redacted and names it among the replayed headers with X-Fx-Client, never Cookie; the echo's copy of the token in the
fetched body is redacted. The token's value is in no reply, the helper's trace or log, or the spill folder, for
harness/leaks.zsh as well.

Each call answers its own question: before a login's first fill in a Claude session the app asks the person (ofs-ml8.8),
so `sign_in` and `fill_totp` here answer through the dev hook (`offstage-mcp --dev-approval`) while the call runs, as
the menu's Allow for This Session does. sign-in-first-fill-approval and first-fill-approval-ends check the question
itself: the menu row and its answers (read through `status --json`, the menu never opened), the icon, denial, allow, a
second session, an id that is not the frame's, a pause and the session's end.

passkey-register-sign-in (ofs-0y0.19) runs the agent-owned passkey shim through the app on
harness/fixtures/pages/passkey.html on localhost, a relying party that verifies its own answers with WebCrypto: Register
asks the person (Allow Once, Deny) and is answered Allow Once through the dev hook; the first Sign in asks (Allow Once,
Allow for This Session, Deny) and is answered Allow for This Session, which covers the second; a later Register is denied.
The test session keeps no logins, so its passkey lives in memory only and never reaches the Keychain: `status --json`
lists no localhost passkey.

notification-first-fill and notification-passkeys (ofs-ml8.5, ofs-ab4) check the system notification each question makes
the app post, through the runner's notification opt-out (harness/e2e/notifications.py): while the run holds it, a wait is
withheld, never posted, and `status --json` lists it (app.notifications.waits) with the text it would have posted, the
session's menu row title and a body naming what the question approves (the login's title and the site's host, or the
passkey's site), never the origin's scheme or port, a path, the item id, a username or a password, and the Options its
kind offers (the menu's answers, then Show in Menu). The wait ends with its question. A click on its notification, and its
Show in Menu, are rehearsed through `offstage-mcp --dev-notification-click [--action show-in-menu]`: the session's row
comes first in the menu, the question's Allow item is the one highlighted (ofs-4hx), and the menu-or-fallback choice is
made, but nothing is shown and no person span is held, so the rehearsal cannot file an activation near the question as
the person's (`person_span` says a real click holds one). Nothing is posted and the permission is never asked during
either case.

notification-allow and notification-deny (ofs-ab4) answer a login's first fill from its notification's Options through
`offstage-mcp --dev-notification-click <id> --action allow|deny`: rehearsed, the question stays; with `--answer`, the
app answers it through the dev approval path (the one `--dev-approval` uses), and the call fills or is denied as the
menu's answer would have it. A login offers no Allow Once, the wait ends with the answer, and an answer on the ended wait
lands nowhere.

The page is harness/fixtures/pages/sign-in.html on both fixture origins: 127.0.0.1, where the fixture provider has two
logins (login-a, login-b), and localhost, where it has one (totp). A submit posts the two values to the fixture server,
which names the creds.json item they match, and the page goes to sign-in.html?signed-in=<item>; so with the fixture
provider a case checks that the right item went in without any value passing through the case. The cases learn item ids
from sign_in's own replies, never from creds.json, so an attended `--provider 1password` run works with test logins saved
for http://127.0.0.1 (two) and http://localhost (one); there the signed-in item reads "other". With the fixture provider,
the cases also check that no fixture password is in any reply, the helper's trace or log, or the session's spill folder.
"""

import importlib.util
import json
import os
import re
import sys
import threading
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from skeleton import ORIGIN, ReadReply, Reply, ensure_fixture_server, spill_folder  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PORT2 = os.environ.get("FIXTURE_PORT2", "18462")
LOCAL_ORIGIN = f"http://localhost:{PORT2}"
# A name under localhost that reaches the same loopback server, as the corpus pages do. The origin matcher allows http
# only on localhost itself, 127/8 and ::1, so this http origin is refused.
OFF_MAC_ORIGIN = f"http://sign-in.localhost:{os.environ.get('FIXTURE_PORT1', '18461')}"
PAGE = "sign-in.html"
MARKER_OPEN = "<untrusted-page-content>"
SIGN_IN_TIMEOUT = 150  # the provider's 60 s approval window for each field, and the settle


APPROVAL_POLL_S = 0.1  # between the dev hook's answers while a credential call runs


def answered_call(ctx, helper, tool, arguments, timeout, answer="allow"):
    """Calls `tool` while a thread answers each question the call asks the person (a login's first fill in a Claude session,
    ofs-ml8.8) through the dev hook: `allow` as the menu's Allow for This Session, `deny` as its Deny. Returns the reply and
    the choices given, in order; a call that asks nothing (a login the session allows, a listing, a refusal before the
    fill) is answered nothing. An error from the dev hook fails the case."""
    stop = threading.Event()
    given, problems = [], []

    def answer_questions():
        while not stop.is_set():
            answered = ctx.scenarios.dev_approval(helper.session, answer)
            if "error" in answered:
                problems.append(answered["error"])
                return
            if answered.get("answered"):
                given.append(answered.get("choice"))
            stop.wait(APPROVAL_POLL_S)

    thread = threading.Thread(target=answer_questions, daemon=True)
    thread.start()
    try:
        reply = Reply(helper.call(tool, arguments, timeout=timeout))
    finally:
        stop.set()
        thread.join(timeout=60)
    ctx.expect(not problems, f"the approval dev hook failed: {problems[0] if problems else ''}")
    return reply, given


def sign_in(ctx, helper, answer="allow", **arguments):
    """sign_in, with each first-fill question answered as `answer` (`answered_call`)."""
    reply, _ = answered_call(ctx, helper, "sign_in", arguments, SIGN_IN_TIMEOUT, answer)
    return reply


def navigate(ctx, helper, url):
    """Opens `url` in the helper's current tab; on --route nsevent the tab is then made live (`make_live`)."""
    reply = Reply(helper.call("navigate", {"url": url}, timeout=60))
    ctx.expect(not reply.is_error, f"{url} did not load: {reply.text}")
    make_live(ctx, helper)
    return reply


def make_live(ctx, helper):
    """On --route nsevent, makes the helper's tab live after a load, as the act suite's `load` does (ofs-781, ofs-5uz.25):
    NSEvents go only to a page's own host window, so on a hidden tab every fill, key press and click of the route is
    refused as input unavailable. The hosting dev hook parks the window at alpha 0 off every display. A session pinned to
    the SPI route for a dev fault (`pin_whole_text_fault`) keeps its hidden hosting, which that route reaches."""
    if ctx.route != "nsevent" or getattr(helper, "pinned_to_spi", False):
        return
    answer = ctx.scenarios.dev_hosting(helper.session, "live")
    if "dev hooks are disabled" in answer.get("error", ""):
        ctx.skip("the app is not signed for development, so the hosting hook is off")
    ctx.expect("error" not in answer and answer.get("hosting") == "live", f"--dev-hosting live answered {answer}")
    # A switch to live keeps the page (ofs-fyc): a replaced view would load it again, its script running twice (the
    # requests cases' page then lists its requests twice).
    reloaded = [switch for switch in answer.get("switches", []) if switch.get("to") == "live" and switch.get("method") == "replaced"]
    ctx.expect(not reloaded, f"the switch to live loaded the page again: {reloaded}")


def page_value(helper, script):
    """A page-world value from evaluate's JSON body (the fixture's globals live in the page's world)."""
    return evaluated(helper, script)[1]


def evaluated(helper, script):
    """evaluate's reply for `script` in the page's world, and the value from its JSON body (None when it has none)."""
    reply = Reply(helper.call("evaluate", {"script": script, "world": "page"}, timeout=60))
    lines = reply.text.splitlines()
    inside = lines[lines.index(MARKER_OPEN) + 1:] if MARKER_OPEN in lines else []
    blank = inside.index("") if "" in inside else len(inside)
    body = "\n".join(inside[blank + 1:-1])
    return reply, json.loads(body) if body else None


def field_events(helper):
    """Every event on the page's two login fields since it loaded, and its submits."""
    state = page_value(helper, "return __fixture.report().state") or {}
    return state.get("login_field_events", 0), state.get("submits", 0)


def outside(reply):
    """The reply's lines before the untrusted block."""
    lines = reply.text.splitlines()
    return lines[:lines.index(MARKER_OPEN)] if MARKER_OPEN in lines else lines


def candidate_ids(reply):
    return re.findall(r'^login \d+: item "([^"]+)"', reply.text, re.MULTILINE)


def signed_in_item(ctx, reply):
    """The item the server matched, from the signed-in page's address in the reply ("other" when no creds.json item)."""
    match = re.search(r"sign-in\.html\?signed-in=([^\s&]+)", reply.text)
    ctx.expect(match is not None, f"the reply names no signed-in page: {reply.text}")
    return (match.group(1) if match else "").replace("%2F", "/")


def expect_item(ctx, reply, wanted):
    """With the fixture provider, the server matched the values to `wanted`; with another provider, the page signed in."""
    item = signed_in_item(ctx, reply)
    if ctx.provider == "fixture":
        ctx.expect(item == wanted, f"the page signed in with {item!r}, wanted {wanted!r}")
    else:
        ctx.expect(item != "", "the page did not sign in")


def fixture_passwords(ctx):
    if ctx.provider != "fixture":
        return []
    items = json.loads((ROOT / "harness/fixtures/creds.json").read_text()).get("items", [])
    return [item["password"] for item in items if item.get("password")]


def expect_passwords_nowhere(ctx, helper, replies):
    """No fixture password in any reply, the helper's trace or log, or the session's spill folder. Failures name where,
    never the value."""
    passwords = fixture_passwords(ctx)
    if not passwords:
        ctx.record(password_scan="skipped: not the fixture provider")
        return
    for index, reply in enumerate(replies):
        ctx.expect(not any(value in reply.text for value in passwords), f"reply {index + 1} holds a fixture password: {reply.outcome!r}")
    for path in (helper.trace_path, helper.log_path):
        recorded = path.read_text() if path.exists() else ""
        ctx.expect(not any(value in recorded for value in passwords), f"{path.name} holds a fixture password")
    folder = spill_folder(helper.session)
    spilled = [path for path in folder.rglob("*") if path.is_file()] if folder.exists() else []
    for path in spilled:
        data = path.read_bytes()
        ctx.expect(not any(value.encode() in data for value in passwords), f"spill file {path.name} holds a fixture password")
    ctx.record(password_scan="done", spill_files_checked=len(spilled))


# The cases.

WENT_LIVE = "This tab went live: it was hidden, and its page "


def session_browser(ctx, helper):
    """The helper's session's `browser` record in `status --json`: hosting and automatic_switches."""
    report = ctx.scenarios.status_report(windows=False)
    ctx.expect(report is not None, "status --json was not answered")
    record = next((s for s in (report or {}).get("sessions", []) if s.get("claude_session_id") == helper.session), None) or {}
    browser = record.get("browser") or {}
    ctx.expect(bool(browser), f"status --json has no browser for the session: {record}")
    return browser


def sign_in_live_on_demand(ctx):
    """ofs-24d on localhost (one login, `totp`): sign-in.html?raf takes its form out as it loads and puts it back only from
    requestAnimationFrame, so a hidden tab never shows it. The navigate settles hidden with no switch; a read has no form
    and its rendering line says the page asked for an animation frame. sign_in takes the tab live in place before its form
    search (the credential trigger; its window parked at alpha 0 off every display, held by the runner's window probe),
    finds both fields, fills them and signs in with the `totp` login; its reply says the tab went live and went on with the
    call, and status lists one switch, `live on demand (credential)`. On --route nsevent every page is made live
    after it loads (`navigate`), so there is no switch of the credential's own and the case checks the sign-in only."""
    ensure_fixture_server()
    helper = ctx.helper()
    opened = navigate(ctx, helper, f"{LOCAL_ORIGIN}/{PAGE}?raf")
    hidden = ctx.route != "nsevent"
    if hidden:
        ctx.expect(WENT_LIVE not in opened.text, f"the navigate took the tab live: {opened.text}")
        read = Reply(helper.call("read", {}, timeout=60))
        ctx.expect(not read.is_error and "Remember me" not in read.text, f"the read has the form in a hidden tab: {read.text}")
        ctx.expect(any(line.startswith("rendering: this tab is hidden, and its page asked for 1 animation frame") for line in outside(read)),
                   f"the read has no rendering line: {outside(read)}")
        browser = session_browser(ctx, helper)
        ctx.expect(browser.get("hosting") == "hidden" and not browser.get("automatic_switches"), f"not hidden before sign_in: {browser}")
    reply = sign_in(ctx, helper)
    ctx.expect(not reply.is_error and reply.outcome.startswith("Filled the username and the password of the saved login"), f"{reply.text}")
    ctx.expect("The page then loaded a new page." in reply.outcome, f"{reply.outcome}")
    expect_item(ctx, reply, "fixture/totp")
    if hidden:
        ctx.expect(any(line.startswith(f"{WENT_LIVE}asked for 1 animation frame") and "and went on with the call." in line
                       for line in outside(reply)), f"sign_in's reply does not say the tab went live: {outside(reply)}")
        browser = session_browser(ctx, helper)
        switches = browser.get("automatic_switches") or []
        ctx.record(switches=switches)
        ctx.expect(browser.get("hosting") == "live" and len(switches) == 1 and switches[0].get("method") == "in-place"
                   and (switches[0].get("reason") or "").startswith("live on demand (credential): the hidden page asked for 1 animation frame"),
                   f"status does not list the credential's switch: {browser}")
    expect_passwords_nowhere(ctx, helper, [reply])


def tool_sign_in(ctx):
    """The tool end to end on 127.0.0.1: the two logins are listed, the first is chosen by id, both fields fill, Enter in
    the password field submits, the next page loads (which releases the fill lock: a read works at once), and no password
    appears anywhere."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    listed = sign_in(ctx, helper)
    ids = candidate_ids(listed)
    ctx.expect(not listed.is_error and listed.outcome.startswith("choose a login: 2 saved logins match"), f"{listed.text}")
    ctx.expect(len(ids) == 2, f"two candidates, got {ids}")
    chosen = ids[0] if ids else "fixture/login-a"
    signed = sign_in(ctx, helper, item=chosen)
    ctx.expect(not signed.is_error, f"{signed.text}")
    ctx.expect("pressed Enter in the password field to submit. The page then loaded a new page." in signed.outcome, f"{signed.outcome}")
    ctx.expect(f'login: item "{chosen}"' in outside(signed), f"{outside(signed)}")
    expect_item(ctx, signed, chosen)
    read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(not read.is_error and "fx-signed-in" in read.text, f"the read after the sign-in failed: {read.text[:300]!r}")
    expect_passwords_nowhere(ctx, helper, [listed, signed, read])


def sign_in_match(ctx):
    """One login for the frame's origin (localhost): sign_in fills from it without asking and the submit signs in."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/{PAGE}")
    reply = sign_in(ctx, helper)
    ctx.expect(not reply.is_error and reply.outcome.startswith("Filled the username and the password of the saved login"), f"{reply.text}")
    ctx.expect("The page then loaded a new page." in reply.outcome, f"{reply.outcome}")
    ctx.expect(f"frame origin: {LOCAL_ORIGIN}" in outside(reply), f"{outside(reply)}")
    expect_item(ctx, reply, "fixture/totp")
    expect_passwords_nowhere(ctx, helper, [reply])


def sign_in_candidates(ctx):
    """Two logins for the frame's origin: they are listed (ids, titles, one-time code) and nothing is typed, not one event
    on the login fields; then the second fills by its id and signs in."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    listed = sign_in(ctx, helper)
    ids = candidate_ids(listed)
    ctx.expect(not listed.is_error and len(ids) == 2, f"{listed.text}")
    ctx.expect(all("one-time code: " in line for line in outside(listed) if line.startswith("login ")), f"{outside(listed)}")
    events, submits = field_events(helper)
    ctx.expect(events == 0 and submits == 0, f"listing typed into the page: {events} field events, {submits} submits")
    chosen = ids[1] if len(ids) > 1 else "fixture/login-b"
    signed = sign_in(ctx, helper, item=chosen)
    ctx.expect(not signed.is_error and "The page then loaded a new page." in signed.outcome, f"{signed.text}")
    expect_item(ctx, signed, chosen)
    expect_passwords_nowhere(ctx, helper, [listed, signed])


def sign_in_origin_mismatch(ctx):
    """An item for localhost, given by id on the 127.0.0.1 page: origin_mismatch with frame_origin and item_domains, not one
    event on the login fields, no submit. The id comes from a localhost sign-in with submit false (that page is then left)."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/{PAGE}")
    learned = sign_in(ctx, helper, submit=False)
    match = re.search(r'^login: item "([^"]+)"', learned.text, re.MULTILINE)
    ctx.expect(not learned.is_error and match is not None, f"the localhost login was not used: {learned.text}")
    item = match.group(1) if match else "fixture/totp"
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    reply = sign_in(ctx, helper, item=item)
    ctx.expect(reply.is_error and reply.outcome == f'origin_mismatch: the login "{item}" is not for this frame\'s origin; nothing was filled.',
               f"{reply.text}")
    ctx.expect(f"frame_origin: {ORIGIN}" in outside(reply), f"{outside(reply)}")
    domains = next((line for line in outside(reply) if line.startswith("item_domains: ")), "")
    ctx.expect("localhost" in domains, f"item_domains does not name localhost: {domains!r}")
    events, submits = field_events(helper)
    ctx.expect(events == 0 and submits == 0, f"the mismatch typed into the page: {events} field events, {submits} submits")
    expect_passwords_nowhere(ctx, helper, [learned, reply])


def sign_in_http_refused(ctx):
    """A sign-in form on an http origin that is not this Mac's (a name under localhost, which the matcher does not treat as
    loopback): http_refused before the provider is asked, with and without an item, and nothing typed."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{OFF_MAC_ORIGIN}/{PAGE}")
    for arguments in ({}, {"item": "fixture/login-a"}):
        reply = sign_in(ctx, helper, **arguments)
        ctx.expect(reply.is_error and reply.outcome.startswith(f"http_refused: the sign-in form's frame is {OFF_MAC_ORIGIN}"),
                   f"{arguments}: {reply.text}")
    events, submits = field_events(helper)
    ctx.expect(events == 0 and submits == 0, f"a refused sign-in typed into the page: {events} field events, {submits} submits")


def sign_in_no_form_cleared(ctx):
    """A page with no sign-in form (nav-target.html) is no_sign_in_form, and a failing sign-in page (?fail) is cleared:
    the call empties both fields, the lock lifts, and a read shows the page's error."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{ORIGIN}/nav-target.html")
    none = sign_in(ctx, helper)
    ctx.expect(none.is_error and none.outcome.startswith("no_sign_in_form: "), f"{none.text}")
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}?fail=1")
    listed = sign_in(ctx, helper)
    ids = candidate_ids(listed)
    failed = sign_in(ctx, helper, item=ids[0] if ids else "fixture/login-a")
    ctx.expect(not failed.is_error and "The sign-in did not move on" in failed.outcome and "so the fill lock lifted" in failed.text,
               f"{failed.text}")
    read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(not read.is_error and "fx-wrong-password" in read.text, f"the read after the cleared sign-in failed: {read.text[:300]!r}")
    lengths = page_value(helper, "return [document.getElementById('user').value.length, document.getElementById('pass').value.length]")
    ctx.expect(lengths == [0, 0], f"the fields were not cleared: lengths {lengths}")
    expect_passwords_nowhere(ctx, helper, [none, listed, failed, read])


# fill_totp (ofs-57v.9).

TOTP_TIMEOUT = 150  # the provider's approval window, the rollover wait (under 5 s), the typing and the settle


FRAME_PAGE = "sign-in-frame.html"


def frame_events(helper):
    """What the sign-in frame of sign-in-frame.html sent up to the top page (common.js files a frame's events under its
    name): {type: {count, untrusted, isTrusted, ...}}. evaluate runs in the main frame only."""
    report = page_value(helper, "return __fixture.report()") or {}
    return (report.get("frames") or {}).get("login", {})


def sign_in_cross_origin_frame(ctx):
    """A sign-in form in a cross-origin frame (ofs-285.1): sign-in-frame.html on 127.0.0.1 holds sign-in.html from localhost.
    A snapshot read lists the frame's fields with refs marked [frame=1] and names the frame cross-origin in its file; a login
    for the top page's origin (its id learned from the listing on 127.0.0.1's own sign-in page), given by id, is
    origin_mismatch naming the frame's origin (refused by the first-fill approval check), with not one event in the frame;
    sign_in with no item fills from the frame's one login (localhost's), Enter submits in the frame, every event there is
    trusted, a text read shows the frame signed in while the top page stays, and no password is anywhere. On --route
    nsevent the session is pinned to the SPI route first: that route types per key only into the main frame."""
    ensure_fixture_server()
    helper = ctx.helper()
    if ctx.route == "nsevent":
        answer = ctx.scenarios.dev_input_route(helper.session, "spi", [])
        ctx.route_pins.append({"route": "spi", "missing": [], "faults": [], "answer": answer})
        ctx.expect("error" not in answer and answer.get("route") == "spi", f"the app refused the SPI route pin: {answer.get('error', answer)}")
        helper.pinned_to_spi = True
    # A login for the top page's origin, learned from sign_in's listing on 127.0.0.1's own sign-in page (it types nothing).
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    listed = sign_in(ctx, helper)
    ids = candidate_ids(listed)
    ctx.expect(not listed.is_error and ids, f"127.0.0.1's logins were not listed: {listed.text}")
    top_item = ids[0] if ids else "fixture/login-a"
    navigate(ctx, helper, f"{ORIGIN}/{FRAME_PAGE}")

    snapshot = ReadReply(helper.call("read", {"mode": "snapshot"}, timeout=90))
    ctx.expect(not snapshot.is_error, f"{snapshot.text[:600]}")
    for name in ("Username", "Password"):
        line = re.search(r'^\s*- textbox "%s" \[ref=(\d+_\d+_\d+)\][^\n]*\[frame=1\]' % name, snapshot.text, re.MULTILINE)
        ctx.expect(line is not None, f"the snapshot lists no {name} field with a ref in frame 1: {snapshot.text[:900]}")
    ctx.expect(snapshot.facts.get("omitted inline", "").endswith("0 frames the read could not reach"), f"{snapshot.facts}")
    ctx.expect("incomplete read" not in snapshot.facts, f"{snapshot.facts}")
    snapshot_file = Path(snapshot.facts.get("file", ""))
    full = snapshot_file.read_text(encoding="utf-8") if snapshot_file.is_file() else ""
    ctx.expect(f"#   frame=1 cross-origin: {LOCAL_ORIGIN}/sign-in.html" in full, f"the snapshot file {snapshot_file} lists no cross-origin frame")

    refused = sign_in(ctx, helper, item=top_item)
    # The first-fill approval check runs before any fill, so an item not saved for the frame's origin is refused there,
    # in its words (LoginApproval), before the fill's own origin check could refuse it.
    ctx.expect(refused.is_error and refused.outcome == (f'origin_mismatch: the login "{top_item}" is not one of the saved logins '
                                                        f"for {LOCAL_ORIGIN}, the sign-in form's frame; nothing was filled. "
                                                        "Call sign_in without item to list the logins for this page."),
               f"{refused.text}")
    ctx.expect(f"frame_origin: {LOCAL_ORIGIN}" in outside(refused), f"{outside(refused)}")
    quiet = frame_events(helper)
    typed = {kind: quiet.get(kind, {}).get("count", 0) for kind in ("keydown", "beforeinput", "input", "paste")}
    ctx.expect(not any(typed.values()), f"the refused sign-in reached the frame: {typed}")

    signed = sign_in(ctx, helper)
    ctx.expect(not signed.is_error and signed.outcome.startswith("Filled the username and the password of the saved login"), f"{signed.text}")
    ctx.expect(any(line.startswith(f"frame origin: {LOCAL_ORIGIN} (a frame inside the page") for line in outside(signed)), f"{outside(signed)}")
    ctx.expect(any(line.startswith("submit: pressed Enter in the password field") for line in outside(signed)), f"{outside(signed)}")
    if ctx.provider == "fixture":
        ctx.expect('login: item "fixture/totp"' in signed.text, f"{outside(signed)}")
    events = frame_events(helper)
    untrusted = {kind: seen.get("untrusted") for kind, seen in events.items() if seen.get("untrusted")}
    ctx.expect(events.get("input", {}).get("count", 0) >= 2 and not untrusted, f"the frame's events: {events}")
    read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
    wanted = "fx-signed-in fixture/totp" if ctx.provider == "fixture" else "fx-signed-in "
    ctx.expect(not read.is_error and wanted in read.text, f"the frame did not sign in: {read.text[:600]!r}")
    ctx.expect(f"url: {ORIGIN}/{FRAME_PAGE}" in read.text, "the top page did not stay")
    expect_passwords_nowhere(ctx, helper, [listed, snapshot, refused, signed, read])


def fill_totp(ctx, helper, answer="allow", **arguments):
    """fill_totp, with each first-fill question answered as `answer` (`answered_call`)."""
    reply, _ = answered_call(ctx, helper, "fill_totp", arguments, TOTP_TIMEOUT, answer)
    return reply


def snapshot_ref(ctx, helper, name):
    """The ref of the textbox `name` in a snapshot read."""
    reply = Reply(helper.call("read", {"mode": "snapshot"}, timeout=90))
    match = re.search(r'^- textbox "%s" \[ref=([^\]]+)\]' % re.escape(name), reply.text, re.MULTILINE)
    ctx.expect(match is not None, f"the snapshot lists no textbox {name!r} with a ref: {reply.text[:600]}")
    return match.group(1) if match else "1"


def fixture_server():
    """harness/fixtures/server.py as a module (loading it starts no server), for its RFC 6238 code and its cookie value."""
    spec = importlib.util.spec_from_file_location("fixture_server", ROOT / "harness/fixtures/server.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def fixture_codes(ctx):
    """The `totp` item's codes for the last, this and the next period, from the fixture server's own implementation of RFC
    6238 (harness/fixtures/server.py); empty with another provider."""
    if ctx.provider != "fixture":
        return []
    items = json.loads((ROOT / "harness/fixtures/creds.json").read_text()).get("items", [])
    totp = next(item["totp"] for item in items if item.get("id") == "totp")
    now = time.time()
    return sorted({fixture_server().totp_code(totp, now + step * int(totp.get("period", 30))) for step in (-1, 0, 1)})


def expect_codes_nowhere(ctx, helper, replies):
    """No code of the fixture `totp` item (as a whole number, not inside a longer one) in any reply, the helper's trace or
    log, or the session's spill folder. Failures name where, never the value."""
    codes = fixture_codes(ctx)
    if not codes:
        ctx.record(code_scan="skipped: not the fixture provider")
        return
    pattern = re.compile(r"(?<!\d)(?:%s)(?!\d)" % "|".join(codes))
    for index, reply in enumerate(replies):
        ctx.expect(not pattern.search(reply.text), f"reply {index + 1} holds a one-time code: {reply.outcome!r}")
    for path in (helper.trace_path, helper.log_path):
        recorded = path.read_text() if path.exists() else ""
        ctx.expect(not pattern.search(recorded), f"{path.name} holds a one-time code")
    folder = spill_folder(helper.session)
    spilled = [path for path in folder.rglob("*") if path.is_file()] if folder.exists() else []
    for path in spilled:
        ctx.expect(not pattern.search(path.read_bytes().decode("utf-8", "replace")), f"spill file {path.name} holds a one-time code")
    ctx.record(code_scan="done", spill_files_checked=len(spilled))


def expect_verified(ctx, helper, reply):
    """With the fixture provider the page took the code (the server compared it) and the read after the lock lifted shows it."""
    ctx.expect(not reply.is_error, f"{reply.text}")
    ctx.expect("The page then loaded a new page." in reply.outcome, f"{reply.outcome}")
    if ctx.provider == "fixture":
        read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
        ctx.expect(not read.is_error and "fx-verified" in read.text, f"the page did not take the code: {read.text[:300]!r}")


def stored_record(helper):
    """The key record the fixture page kept in sessionStorage (a fill leaves the page fill-locked until it loads another)."""
    raw = page_value(helper, "return sessionStorage.getItem('totp-record')")
    return json.loads(raw) if raw else {}


def expect_one_press_per_digit(ctx, record, boxes=False):
    """One trusted keydown and keyup per digit, no paste; the submit's Enter (the tool's default) is at most one more press,
    after the digits."""
    keys = record.get("keys", [])
    digits = [key for key in keys if str(key.get("key", "")).isdigit()]
    enters = [key for key in keys if key.get("key") == "Enter"]
    others = [key for key in keys if key not in digits and key not in enters]
    downs = [key for key in digits if key["type"] == "keydown"]
    ups = [key for key in digits if key["type"] == "keyup"]
    ctx.expect(len(downs) == 6 and len(ups) == 6, f"want one keydown and one keyup per digit, got {len(downs)} and {len(ups)}")
    ctx.expect(len(enters) <= 2 and (not enters or keys.index(enters[0]) > keys.index(downs[-1] if downs else keys[0])),
               f"want at most one Enter press, after the digits, got {[(k['type'], keys.index(k)) for k in enters]}")
    ctx.expect(not others, f"keys other than the digits and Enter: {[(k['type'], k.get('key')) for k in others]}")
    ctx.expect(all(key["isTrusted"] for key in keys), "a key event was not trusted")
    ctx.expect(record.get("pastes") == 0, f"the code was pasted: {record.get('pastes')} paste events")
    if boxes:
        ctx.expect([key["box"] for key in downs] == list(range(6)), f"the digits were not typed from the first box in order: {[key['box'] for key in downs]}")


def tool_fill_totp(ctx):
    """The tool end to end on localhost: the one login with a code is chosen without an id, the code is typed, Enter submits,
    the page loads the next page (which lifts the fill lock), and no code appears anywhere. 127.0.0.1, whose logins have no
    code, is no_matching_item with nothing typed; a code field in a frame fails as an input that is not there."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-single.html")
    ref = snapshot_ref(ctx, helper, "Verification code")
    typed = fill_totp(ctx, helper, ref=ref)
    ctx.expect(typed.outcome.startswith("Typed the one-time code of the saved login") and "pressed Enter in the field to submit" in typed.outcome,
               f"{typed.text}")
    expect_verified(ctx, helper, typed)
    ctx.expect(any(line.startswith("login: item ") for line in outside(typed)), f"{outside(typed)}")
    ctx.expect(f"frame origin: {LOCAL_ORIGIN}" in outside(typed), f"{outside(typed)}")
    ctx.expect("entry: per-key (a one-time-code field, typed per key)" in outside(typed), f"{outside(typed)}")
    expect_codes_nowhere(ctx, helper, [typed])

    navigate(ctx, helper, f"{ORIGIN}/totp-single.html")
    other = fill_totp(ctx, helper, ref=snapshot_ref(ctx, helper, "Verification code"))
    ctx.expect(other.is_error and other.outcome.startswith(f"no_matching_item: no saved login with a one-time code matches {ORIGIN}"),
               f"{other.text}")
    ctx.expect(page_value(helper, "return window.__totp.keys.length") == 0, "a refused call typed into the page")

    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-frame.html")
    framed = fill_totp(ctx, helper, ref=snapshot_ref(ctx, helper, "Verification code"))
    ctx.expect(framed.is_error and framed.outcome == "fill failed: input unavailable.", f"{framed.text}")
    ctx.expect("never pasted" in framed.text, f"{framed.text}")
    expect_codes_nowhere(ctx, helper, [other, framed])


def totp_single(ctx):
    """A single code field: one trusted keydown and keyup per digit, no paste, then (with submit false) the page is left
    fill-locked, and a page that rejects the code at the last digit (emptying the field) fails as value not accepted, says
    the page rejected the code, and shows its error to a read, with no code anywhere."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-single.html")
    typed = fill_totp(ctx, helper, ref=snapshot_ref(ctx, helper, "Verification code"))
    expect_verified(ctx, helper, typed)
    expect_one_press_per_digit(ctx, stored_record(helper))

    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-single.html?reject=1")
    rejected = fill_totp(ctx, helper, ref=snapshot_ref(ctx, helper, "Verification code"))
    ctx.expect(rejected.is_error and rejected.outcome == f"fill failed: value not accepted. {CODE_REJECTED_SENTENCE}", f"{rejected.text}")
    read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(not read.is_error and "fx-rejected" in read.text, f"the page does not show its rejection: {read.text[:300]!r}")
    expect_codes_nowhere(ctx, helper, [typed, rejected, read])


def totp_six_box(ctx):
    """A split code reached from its fourth box: typed from the first, one trusted keydown and keyup per digit, in boxes 0 to
    5; and a page that rejects it and clears the boxes fails as value not accepted and says the page rejected the code."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-six-box.html")
    typed = fill_totp(ctx, helper, ref=snapshot_ref(ctx, helper, "Digit 4"))
    expect_verified(ctx, helper, typed)
    ctx.expect("entry: per-key (a one-time-code group of 6 boxes, typed per key from the first box)" in outside(typed), f"{outside(typed)}")
    expect_one_press_per_digit(ctx, stored_record(helper), boxes=True)

    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-six-box.html?reject=1")
    rejected = fill_totp(ctx, helper, ref=snapshot_ref(ctx, helper, "Digit 1"))
    ctx.expect(rejected.is_error and rejected.outcome == f"fill failed: value not accepted. {CODE_REJECTED_SENTENCE}", f"{rejected.text}")
    expect_codes_nowhere(ctx, helper, [typed, rejected])


# fill_totp on split code entries (ofs-m0j): harness/fixtures/pages/totp-split.html.

SPLIT_PAGE = "totp-split.html"
ACTED_SENTENCE = "The page acted on the code by itself after its last digit, so Offstage sent no submit of its own."
CODE_REJECTED = "code_rejected: the page did not take the code."
CODE_REJECTED_SENTENCE = ("The page then emptied the code field by itself and loaded no new page, so it rejected the code (a wrong "
                          "or expired code, or one already used); the page is left as it is: read it to see what it says, and "
                          "call fill_totp again for a new code if the page asks for one.")
# What the page saw, counted in the page (never the keys themselves): the digit keydowns' boxes, the Enter and Backspace
# keydowns, whether every key was trusted, pastes, submits and the checks' results.
SPLIT_SEEN = """
const r = JSON.parse(sessionStorage.getItem('totp-record') || 'null') || { keys: [], pastes: -1, submits: -1, results: [] };
return { digitBoxes: r.keys.filter(k => /^[0-9]$/.test(k.key)).map(k => k.box),
         enters: r.keys.filter(k => k.key === 'Enter').length, backspaces: r.keys.filter(k => k.key === 'Backspace').length,
         trusted: r.keys.every(k => k.isTrusted), pastes: r.pastes, submits: r.submits, results: r.results };
"""


def textbox_refs(ctx, helper):
    """The refs of the snapshot's text boxes, in order (the split page's boxes have no names of their own but the first)."""
    reply = Reply(helper.call("read", {"mode": "snapshot"}, timeout=90))
    refs = re.findall(r'^\s*- textbox(?: "[^"]*")? \[ref=([^\]]+)\]', reply.text, re.MULTILINE)
    ctx.expect(bool(refs), f"the snapshot lists no textbox with a ref: {reply.text[:600]}")
    return refs or ["1"]


def split_seen(helper):
    return page_value(helper, SPLIT_SEEN) or {}


def totp_split(ctx):
    """Split code entries that submit themselves at the sixth digit (ofs-m0j), each reached from a box other than the first
    where it has one: six boxes of a controlled component with maxlength 1, the same with no maxlength (the page keeping one
    digit per box itself: the pattern fill_totp failed on before, typing one digit and reporting value not accepted), keydown
    driven boxes, one real input under six display boxes, and a one-time-code field as the control. Each: the code typed
    from the first box with one trusted key per digit and no paste, the page's own submit answered by the fixture server,
    no Enter of Offstage's own (the reply says the page acted by itself), the next page loaded, and no code anywhere."""
    ensure_fixture_server()
    helper = ctx.helper()
    replies = []
    for query, box, group in (("kind=react", 3, True), ("kind=react&nomax", 3, True), ("kind=keydown&nomax", 5, True),
                              ("kind=covered", 0, False), ("kind=single", 0, False)):
        navigate(ctx, helper, f"{LOCAL_ORIGIN}/{SPLIT_PAGE}?{query}")
        refs = textbox_refs(ctx, helper)
        ctx.expect(len(refs) == (6 if group else 1), f"{query}: {len(refs)} text boxes")
        typed = fill_totp(ctx, helper, ref=refs[min(box, len(refs) - 1)])
        replies.append(typed)
        ctx.expect(not typed.is_error and ACTED_SENTENCE in typed.outcome and "The page then loaded a new page." in typed.outcome,
                   f"{query}: {typed.text}")
        target = "a one-time-code group of 6 boxes, typed per key from the first box" if group else "a one-time-code field, typed per key"
        ctx.expect(f"entry: per-key ({target})" in outside(typed), f"{query}: {outside(typed)}")
        seen = split_seen(helper)
        ctx.expect(seen.get("digitBoxes") == (list(range(6)) if group else [0] * 6), f"{query}: digit boxes {seen.get('digitBoxes')}")
        ctx.expect(seen.get("trusted") is True and seen.get("pastes") == 0, f"{query}: {seen}")
        ctx.expect(seen.get("enters") == 0 and seen.get("submits") == 1, f"{query}: one submit, the page's own: {seen}")
        if ctx.provider == "fixture":
            ctx.expect(seen.get("results") == [True], f"{query}: the server did not take the code: {seen.get('results')}")
            read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
            replies.append(read)
            ctx.expect(not read.is_error and "fx-verified" in read.text, f"{query}: {read.text[:300]!r}")
    expect_codes_nowhere(ctx, helper, replies)


def totp_split_rejected(ctx):
    """Split code entries that reject the code at their own submit (&refuse: wrong after a server round trip, whatever the
    code) and empty every box: fill_totp types the code once, sends no Enter, and answers code_rejected as an error with
    the page left as it is, every box empty, the fill lock lifted and the page's error readable. Then a wrong code the page
    keeps in boxes that take a removal only from Backspace (&keep&strict): the code did not take, and the call empties every
    box with Backspace keys and lifts the lock. No code anywhere."""
    ensure_fixture_server()
    helper = ctx.helper()
    replies = []
    for query in ("kind=react&nomax&strict&refuse", "kind=keydown&refuse", "kind=covered&refuse", "kind=single&refuse&latency=0"):
        navigate(ctx, helper, f"{LOCAL_ORIGIN}/{SPLIT_PAGE}?{query}")
        refs = textbox_refs(ctx, helper)
        rejected = fill_totp(ctx, helper, ref=refs[-1])
        replies.append(rejected)
        ctx.expect(rejected.is_error and CODE_REJECTED_SENTENCE in rejected.outcome, f"{query}: {rejected.text}")
        ctx.expect(rejected.outcome.startswith(CODE_REJECTED) or rejected.outcome.startswith("fill failed: value not accepted."),
                   f"{query}: {rejected.outcome}")
        lifted, held = evaluated(helper, "return [...document.querySelectorAll('#entry input')].map(f => f.value).join('').length")
        ctx.expect(not lifted.is_error and held == 0, f"{query}: the boxes were not emptied or the lock holds: {lifted.text[:300]}")
        seen = split_seen(helper)
        ctx.expect(seen.get("enters") == 0 and seen.get("submits") == 1 and seen.get("results") == [False],
                   f"{query}: the code went once, by the page's own submit: {seen}")
        read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
        replies.append(read)
        ctx.expect(not read.is_error and "fx-bad-code" in read.text, f"{query}: the page's error does not read: {read.text[:300]!r}")
        ctx.expect(page_value(helper, "return location.search") == f"?{query}", f"{query}: the page was reloaded")

    query = "kind=react&nomax&strict&keep&refuse"
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/{SPLIT_PAGE}?{query}")
    refs = textbox_refs(ctx, helper)
    kept = fill_totp(ctx, helper, ref=refs[3])
    replies.append(kept)
    ctx.expect(not kept.is_error and "The code did not take within the settle time" in kept.outcome, f"{query}: {kept.text}")
    ctx.expect(f"cleared: the code field (ref {refs[3]}), so the fill lock lifted" in outside(kept), f"{query}: {outside(kept)}")
    lifted, held = evaluated(helper, "return [...document.querySelectorAll('#entry input')].map(f => f.value).join('').length")
    ctx.expect(not lifted.is_error and held == 0, f"{query}: the boxes were not emptied or the lock holds: {lifted.text[:300]}")
    seen = split_seen(helper)
    ctx.expect(seen.get("backspaces", 0) >= 6 and seen.get("trusted") is True, f"{query}: not emptied with Backspace keys: {seen}")
    expect_codes_nowhere(ctx, helper, replies)


# The leak gate's forcing cases (ofs-57v.10). Each drives a secret down a path a leak could hide in and checks the replies,
# the helper's trace and log and the session's spill folder itself; harness/leaks.zsh then searches the run's record
# (harness/e2e.zsh --record) and the unified log for every fixture secret, the session cookie and the summary strings.

WHOLE_TEXT_FAULT = "whole-text-key-press"
FAULT_LINE = "dev fault whole-text-key-press: sent a per-key entry as one key press"
# The interaction SPI's summaries that quote what was typed: a key press of a text that is no key name, and text input.
SPI_SUMMARIES = ("is not a valid key", "fell back to typing each character", "Inserted text into")
FAULT_LOG_WAIT_S = 20  # the app's notice line reaches log show within a few seconds


def expect_nowhere(ctx, helper, replies, pattern, what):
    """`pattern` matches nothing in any reply, the helper's trace or log, or the session's spill folder. A failure names
    the place and `what`, with every match masked."""
    for index, reply in enumerate(replies):
        ctx.expect(not pattern.search(reply.text), f"reply {index + 1} holds {what}: {pattern.sub('[masked]', reply.outcome)!r}")
    for path in (helper.trace_path, helper.log_path, getattr(helper, "received_path", None)):
        recorded = path.read_text(errors="replace") if path and path.exists() else ""
        ctx.expect(not pattern.search(recorded), f"{path.name if path else ''} holds {what}")
    folder = spill_folder(helper.session)
    spilled = [path for path in folder.rglob("*") if path.is_file()] if folder.exists() else []
    for path in spilled:
        ctx.expect(not pattern.search(path.read_bytes().decode("utf-8", "replace")), f"spill file {path.name} holds {what}")
    return len(spilled)


def expect_summaries_nowhere(ctx, helper, replies):
    """No interaction SPI summary string anywhere `expect_nowhere` looks."""
    expect_nowhere(ctx, helper, replies, re.compile("|".join(re.escape(text) for text in SPI_SUMMARIES)), "an SPI summary string")


def log_start():
    """A log show start a second before now, in local time."""
    return time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(time.time() - 1))


def pin_whole_text_fault(ctx, helper):
    """Pins the session to the SPI route with the whole-text-key-press dev fault (dev-signed builds only), whatever
    --route the run has: per-key entry then sends the whole text as one key press, which WebKit types character by character
    and answers with a summary that quotes the text, as a key name it does not know."""
    answer = ctx.scenarios.dev_input_route(helper.session, "spi", [], faults=[WHOLE_TEXT_FAULT])
    ctx.route_pins.append({"route": "spi", "missing": [], "faults": [WHOLE_TEXT_FAULT], "answer": answer})
    ctx.expect("error" not in answer and answer.get("route") == "spi" and answer.get("faults") == [WHOLE_TEXT_FAULT],
               f"the app refused the {WHOLE_TEXT_FAULT} fault pin: {answer.get('error', answer)}")
    helper.pinned_to_spi = True  # its pages stay hidden on --route nsevent too (`make_live`)


def expect_fault_fired(ctx, start, characters=None):
    """The app logged the fault's line since `start` (a log show time), for `characters` characters when given: the fault
    really changed how the text went in."""
    deadline = time.monotonic() + FAULT_LOG_WAIT_S
    while True:
        lines = [line for line in ctx.scenarios.app_log(start=start).splitlines() if FAULT_LINE in line]
        if characters is not None:
            lines = [line for line in lines if f"({characters} characters)" in line]
        if lines or time.monotonic() > deadline:
            break
        time.sleep(1)
    ctx.expect(bool(lines), f"the app's log has no {FAULT_LINE!r} line" + (f" for {characters} characters" if characters else "")
               + f" since {start}: the fault did not fire")
    return len(lines)


def nopaste_record(helper):
    """What sign-in.html?nopaste kept in sessionStorage: refused pastes and key presses in the password field."""
    raw = page_value(helper, "return sessionStorage.getItem('nopaste-record')")
    return json.loads(raw) if raw else {}


def sign_in_password_retry(ctx):
    """The fixture password typed again per key: on sign-in.html?nopaste (localhost), whose password field refuses pastes,
    sign_in's paste leaves the field empty and the password goes in again per key. The page refused a paste and saw only
    trusted key presses, at least one per character, and the server matched the item. On --route nsevent the first session's
    password goes in per key from the start, as that route types (the page then refuses no paste), on a live tab. Then the
    same in a second session pinned to the SPI route with the whole-text-key-press fault, whatever --route says, so the retry
    goes as one key press of the whole password and WebKit's summary quotes it; the app logs that the fault fired. In neither
    is a password or a summary string in any reply, the helper's trace or log, or the spill folder."""
    ensure_fixture_server()
    items = json.loads((ROOT / "harness/fixtures/creds.json").read_text()).get("items", [])
    length = next((len(item["password"]) for item in items if item.get("id") == "totp"), 1) if ctx.provider == "fixture" else 1
    for faulty in (False, True):
        label = "with the whole-text fault" if faulty else "per key"
        helper = ctx.helper()
        start = log_start()
        if faulty:
            pin_whole_text_fault(ctx, helper)
        navigate(ctx, helper, f"{LOCAL_ORIGIN}/{PAGE}?nopaste=1")
        reply = sign_in(ctx, helper)
        ctx.expect(not reply.is_error and reply.outcome.startswith("Filled the username and the password of the saved login"),
                   f"{label}: {reply.text}")
        ctx.expect("The page then loaded a new page." in reply.outcome, f"{label}: {reply.outcome}")
        expect_item(ctx, reply, "fixture/totp")
        record = nopaste_record(helper)
        if ctx.route == "nsevent" and not faulty:
            ctx.expect(record.get("pasteBlocks", 0) == 0,
                       f"{label}: the NSEvent route types per key from the start, yet the password field refused a paste: {record}")
        else:
            ctx.expect(record.get("pasteBlocks", 0) >= 1,
                       f"{label}: the password field refused no paste, so nothing forced the retry: {record}")
        ctx.expect(record.get("keys", 0) >= length and record.get("untrusted") == 0,
                   f"{label}: want at least {length} trusted key presses in the password field, got {record}")
        fired = expect_fault_fired(ctx, start) if faulty else 0
        read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
        ctx.expect(not read.is_error and "fx-signed-in" in read.text, f"{label}: the read after the sign-in failed: {read.text[:300]!r}")
        expect_passwords_nowhere(ctx, helper, [reply, read])
        expect_summaries_nowhere(ctx, helper, [reply, read])
        ctx.record(**{("faulty" if faulty else "plain"): {"paste_blocks": record.get("pasteBlocks"), "keys": record.get("keys"),
                                                          "fault_lines": fired}})


def totp_invalid_key_press(ctx):
    """fill_totp with a deliberately invalid key press: the session is pinned to the SPI route with the whole-text-key-press
    fault, so the code goes as one key press of the whole code, which is no key name; WebKit types each digit and answers
    "'<code>' is not a valid key, but we successfully fell back to typing each character ...". The page still gets one
    trusted keydown and keyup per digit and no paste and takes the code, the app logs that the fault fired for 6
    characters, and neither the code nor a summary string is in any reply, the helper's trace or log, or the spill folder."""
    ensure_fixture_server()
    helper = ctx.helper()
    start = log_start()
    pin_whole_text_fault(ctx, helper)
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-single.html")
    typed = fill_totp(ctx, helper, ref=snapshot_ref(ctx, helper, "Verification code"))
    expect_verified(ctx, helper, typed)
    ctx.expect("entry: per-key (a one-time-code field, typed per key)" in outside(typed), f"{outside(typed)}")
    expect_one_press_per_digit(ctx, stored_record(helper))
    fired = expect_fault_fired(ctx, start, characters=6)
    expect_codes_nowhere(ctx, helper, [typed])
    expect_summaries_nowhere(ctx, helper, [typed])
    ctx.record(fault_lines=fired)


def session_cookie_nowhere(ctx):
    """The fixture session cookie: a page on 127.0.0.1 logs in to the fixture server (/api/login sets the HttpOnly sid
    cookie, which the page's own script cannot see), a navigation to /api/whoami shows the session works (the cookie went
    with the request), and a read follows. The cookie's value is in no reply, the helper's trace or log, or the spill
    folder."""
    ensure_fixture_server()
    helper = ctx.helper()
    opened = navigate(ctx, helper, f"{ORIGIN}/login.html")
    login, answer = evaluated(helper, "const answer = await fetch('/api/login', {method: 'POST', headers: {'Content-Type': "
                                      "'application/json'}, body: JSON.stringify({username: 'fixture-user', password: 'correct horse'})});"
                                      " return {status: answer.status, cookie: document.cookie};")
    ctx.expect(isinstance(answer, dict) and answer.get("status") == 200, f"the fixture login failed: {login.text[:300]!r}")
    ctx.expect("logged_in=1" in answer.get("cookie", "") and "sid=" not in answer.get("cookie", ""),
               f"want the readable logged_in cookie and not the HttpOnly sid: {answer.get('cookie')!r}")
    whoami = navigate(ctx, helper, f"{ORIGIN}/api/whoami")
    read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(not read.is_error and "fixture-user" in read.text, f"the session cookie did not reach /api/whoami: {read.text[:300]!r}")
    cookie = fixture_server().SESSION
    spilled = expect_nowhere(ctx, helper, [opened, login, whoami, read], re.compile(re.escape(cookie)), "the fixture session cookie")
    ctx.record(cookie_scan="done", spill_files_checked=spilled)


def fetched(ctx, helper, arguments, error=False):
    """fetch's reply for `arguments`; a case expects it to succeed unless `error`."""
    reply = Reply(helper.call("fetch", arguments, timeout=60))
    ctx.expect(reply.is_error == error, f"fetch {arguments.get('url')!r}: {reply.text[:400]!r}")
    return reply


def fetch_session_cookie_nowhere(ctx):
    """The fetch tool (ofs-5uz.9) through the session's login. On 127.0.0.1, fetch posts the fixture login from the page:
    /api/login sets the HttpOnly sid cookie in the session's store, and the reply shows no Set-Cookie (a page's fetch never
    sees one) and no token (the body's token field is redacted). fetch of /api/whoami then answers 200 for fixture-user from
    the page. From a tab on localhost, fetch of 127.0.0.1's /api/whoami goes on Offstage's own connection with copies of the
    session's 127.0.0.1 cookies and answers 200, and fetch of localhost's own /api/whoami answers 401: the cookie is
    127.0.0.1's. After navigate turns read-only on, a POST is refused and says so, and a GET still answers. The cookie's and
    the token's values are in no reply, the helper's trace or log, or the spill folder."""
    ensure_fixture_server()
    helper = ctx.helper()
    server = fixture_server()
    replies = [navigate(ctx, helper, f"{ORIGIN}/login.html")]
    login = fetched(ctx, helper, {"url": "/api/login", "method": "POST", "headers": {"Content-Type": "application/json"},
                                  "body": json.dumps({"username": "fixture-user", "password": "correct horse"})})
    replies.append(login)
    ctx.expect(login.outcome.startswith("Fetched with POST: status 200"), f"the fixture login failed: {login.text[:400]!r}")
    ctx.expect("route: from the tab's page" in login.text, f"want the page's route: {login.text[:400]!r}")
    ctx.expect('"token":"[redacted]"' in login.text.replace(" ", ""), f"want the token field redacted: {login.text[:600]!r}")
    ctx.expect("set-cookie" not in login.text.lower(), f"a page's fetch shows no Set-Cookie: {login.text[:600]!r}")
    _, cookie = evaluated(helper, "return document.cookie")
    ctx.expect(isinstance(cookie, str) and "logged_in=1" in cookie and "sid=" not in cookie,
               f"want the readable logged_in cookie and not the HttpOnly sid: {cookie!r}")

    whoami = fetched(ctx, helper, {"url": "/api/whoami"})
    replies.append(whoami)
    ctx.expect(whoami.outcome.startswith("Fetched with GET: status 200") and "fixture-user" in whoami.text,
               f"the session cookie did not go with the page's fetch: {whoami.text[:400]!r}")

    replies.append(navigate(ctx, helper, f"{LOCAL_ORIGIN}/{PAGE}"))
    copied = fetched(ctx, helper, {"url": f"{ORIGIN}/api/whoami"})
    replies.append(copied)
    ctx.expect(copied.outcome.startswith("Fetched with GET: status 200") and "fixture-user" in copied.text,
               f"the copied cookie did not reach 127.0.0.1: {copied.text[:400]!r}")
    ctx.expect("route: Offstage's own connection" in copied.text, f"want Offstage's own connection: {copied.text[:400]!r}")
    other = fetched(ctx, helper, {"url": f"{LOCAL_ORIGIN}/api/whoami"})
    replies.append(other)
    ctx.expect(other.outcome.startswith("Fetched with GET: status 401"), f"127.0.0.1's cookie reached localhost: {other.text[:400]!r}")

    replies.append(Reply(helper.call("navigate", {"url": f"{ORIGIN}/login.html", "read_only": True}, timeout=60)))
    ctx.expect(not replies[-1].is_error, f"read-only did not turn on: {replies[-1].text[:300]!r}")
    refused = fetched(ctx, helper, {"url": "/api/login", "method": "POST", "body": "{}"}, error=True)
    replies.append(refused)
    ctx.expect("read-only refuses fetch requests that write" in refused.text, f"want the read-only refusal: {refused.text[:400]!r}")
    still = fetched(ctx, helper, {"url": "/api/whoami"})
    replies.append(still)
    ctx.expect("status 200" in still.outcome, f"a GET in read-only: {still.text[:400]!r}")

    pattern = re.compile("|".join(re.escape(value) for value in (server.SESSION, server.TOKEN)))
    spilled = expect_nowhere(ctx, helper, replies, pattern, "the fixture session cookie or token")
    ctx.expect(spilled >= 4, f"want the fetched bodies in the spill folder, found {spilled} files")
    ctx.record(cookie_scan="done", spill_files_checked=spilled)


def requests_token_nowhere(ctx):
    """The requests tool (ofs-xqd.3) on the fixture token: requests.html fetches /api/token and sends the token in the
    query of its next request. The list hides it in that address; a url filter on its tail matches nothing; the /api/token
    GET's detail is fetched again into a file with the token field redacted; the detail of the GET that carried the token
    fetches that address again and shows it hidden. The token is in no reply, the helper's trace or log, or the spill
    folder."""
    ensure_fixture_server()
    helper = ctx.helper()
    token = fixture_server().TOKEN
    replies = [navigate(ctx, helper, f"{ORIGIN}/requests.html")]
    deadline = time.monotonic() + 20
    while True:
        listed = Reply(helper.call("requests", {"since": "all"}, timeout=60))
        lines = [line for line in listed.text.splitlines() if re.match(r"#\d+ ", line)]
        done = any(line.endswith("/api/delay?ms=0&tag=fx-requests-frame") for line in lines)
        if done or listed.is_error or time.monotonic() > deadline:
            break
        time.sleep(0.25)
    replies.append(listed)
    ctx.expect(done and not listed.is_error, f"the page's requests did not all answer: {listed.text[:1200]!r}")
    carried = [line for line in lines if "tag=fx-requests-token" in line]
    fetched_token = [line for line in lines if line.endswith("/api/token?step=get")]
    ctx.expect(len(carried) == 1 and carried[0].endswith("&access_token=[redacted]"), f"want the token hidden in the address: {carried}")
    ctx.expect(len(fetched_token) == 1, f"want one /api/token GET: {lines}")

    probe = Reply(helper.call("requests", {"since": "all", "url": token[-8:]}, timeout=60))
    replies.append(probe)
    ctx.expect(not probe.is_error and probe.outcome.startswith("No requests that the tab holds match url"),
               f"a filter on the token's tail matched: {probe.outcome!r}")

    for line in fetched_token + carried:
        number = int(line[1:].split(" ", 1)[0])
        detail = Reply(helper.call("requests", {"detail": number}, timeout=60))
        replies.append(detail)
        ctx.expect(not detail.is_error and " fetched again with GET: status 200" in detail.outcome, f"detail #{number}: {detail.text[:600]!r}")
    ctx.expect('"token":"[redacted]"' in replies[-2].text.replace(" ", ""), f"want the token field redacted: {replies[-2].text[:800]!r}")
    ctx.expect("access_token=[redacted]" in replies[-1].text, f"want the address's token hidden: {replies[-1].text[:800]!r}")

    spilled = expect_nowhere(ctx, helper, replies, re.compile(re.escape(token)), "the fixture token")
    ctx.expect(spilled >= 2, f"want both details' bodies in the spill folder, found {spilled} files")
    ctx.record(token_scan="done", spill_files_checked=spilled)


def requests_bearer_replay(ctx):
    """The requests tool's header replay (ofs-5uz.35): requests-bearer.html calls /api/whoami and /api/bearer-echo with
    the fixture token in an Authorization header set by its script. Each detail sends the GET again with the page's
    headers and gets 200 (without the header, whoami answers this cookie-less session 401); the block shows Authorization
    redacted, the replayed line names it and X-Fx-Client, and no Cookie; the echo's copy of the token is redacted. The token
    is in no reply, the helper's trace or log, or the spill folder."""
    ensure_fixture_server()
    helper = ctx.helper()
    token = fixture_server().TOKEN
    replies = [navigate(ctx, helper, f"{ORIGIN}/requests-bearer.html")]
    deadline = time.monotonic() + 20
    while True:
        listed = Reply(helper.call("requests", {"since": "all"}, timeout=60))
        lines = [line for line in listed.text.splitlines() if re.match(r"#\d+ ", line)]
        called = [line for line in lines if re.match(r"#\d+ GET 200 fetch .*/api/(whoami|bearer-echo)\?step=bearer$", line)]
        if len(called) == 2 or listed.is_error or time.monotonic() > deadline:
            break
        time.sleep(0.25)
    replies.append(listed)
    ctx.expect(len(called) == 2 and not listed.is_error, f"the page's two bearer calls did not both answer 200: {listed.text[:1200]!r}")

    for line in called:
        number = int(line[1:].split(" ", 1)[0])
        detail = Reply(helper.call("requests", {"detail": number}, timeout=60))
        replies.append(detail)
        ctx.expect(not detail.is_error and " fetched again with GET: status 200" in detail.outcome,
                   f"detail #{number} was not answered 200 with the page's headers: {detail.text[:800]!r}")
        lower = detail.text.lower()
        replayed = next((row for row in lower.splitlines() if row.startswith("replayed: ")), "")
        ctx.expect("authorization (redacted)" in replayed and "x-fx-client" in replayed and "cookie" not in replayed,
                   f"detail #{number}'s replayed line: {replayed!r}")
        ctx.expect("\n  authorization: [redacted]\n" in lower and "\n  x-fx-client: fx-requests-bearer\n" in lower,
                   f"detail #{number}'s request headers: {detail.text[:1200]!r}")
    ctx.expect("seen credentials: [redacted]; client: fx-requests-bearer" in replies[-1].text,
               f"want the echoed token redacted: {replies[-1].text[:1200]!r}")
    replies.append(Reply(helper.call("requests", {"since": "all"}, timeout=60)))

    spilled = expect_nowhere(ctx, helper, replies, re.compile(re.escape(token)), "the fixture token")
    ctx.expect(spilled >= 2, f"want both details' bodies in the spill folder, found {spilled} files")
    ctx.record(token_scan="done", spill_files_checked=spilled)


# The person's approval of a login's first fill in each Claude session (ofs-ml8.8).

SIGN_IN_DETAIL = "An agent wants to sign in with it. It never sees the password."


def first_fill_helper(ctx):
    """A helper whose session id starts with 6 random hex characters, the part its menu row shows, so the row is this run's
    (as menu-session-badges finds its row)."""
    return ctx.helper(session=f"{uuid.uuid4().hex[:6]}-e2e-{uuid.uuid4().hex[:8]}")


def candidate_titles(reply):
    """The listing's titles by item id, unescaped (sign_in quotes them as JSON strings)."""
    pairs = re.findall(r'^login \d+: item "((?:[^"\\]|\\.)*)", title "((?:[^"\\]|\\.)*)"', reply.text, re.MULTILINE)
    return {json.loads(f'"{item}"'): json.loads(f'"{title}"') for item, title in pairs}


def quoted(text):
    """`text` as sign_in quotes it in a reply."""
    return json.dumps(text, ensure_ascii=False)[1:-1]


def call_in_thread(helper, tool, arguments, timeout):
    """Starts `tool` on a thread, nobody answering its question. Returns (thread, box); box["reply"] is the reply."""
    box = {}

    def run():
        try:
            box["reply"] = Reply(helper.call(tool, arguments, timeout=timeout))
        except Exception as error:  # noqa: BLE001 - reported by the case that joins the thread
            box["error"] = repr(error)

    thread = threading.Thread(target=run, daemon=True)
    thread.start()
    return thread, box


def joined_reply(ctx, thread, box, timeout=60):
    thread.join(timeout=timeout)
    ctx.expect(not thread.is_alive(), f"the call did not return within {timeout} s of its answer")
    ctx.expect("reply" in box, f"the call failed: {box.get('error')}")
    return box["reply"]


def wait_for_question(ctx, session, timeout=30):
    """Polls the dev hook until `session` has a question waiting; returns its questions."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        listed = ctx.scenarios.dev_approval(session, "list")
        ctx.expect("error" not in listed, f"the approval dev hook failed: {listed.get('error')}")
        if listed.get("pending"):
            return listed["pending"]
        time.sleep(0.05)
    ctx.expect(False, f"no question waited for the person within {timeout} s")


def menu_row(ctx, session, condition, timeout=5):
    """Polls `status --json` until this session's menu row meets `condition`; returns (row, app, seconds waited). The menu is
    never opened: the rows are the ones the status item holds."""
    short_id = session[:6]
    started = time.monotonic()
    row, app = None, {}
    while time.monotonic() - started < timeout:
        report = ctx.scenarios.status_report(windows=False)
        app = (report or {}).get("app") or {}
        rows = app.get("menu_sessions") or []
        # The row names its Claude session (ofs-l9d); an older app's row has the short id in its title or tooltip.
        row = next((candidate for candidate in rows if candidate.get("claude_session_id") == session), None) or next(
            (candidate for candidate in rows if "claude_session_id" not in candidate
             and f" \u00b7 {short_id} \u00b7 " in f"{candidate.get('title') or ''}|{candidate.get('tool_tip') or ''}"), None)
        if row is not None and condition(row):
            return row, app, time.monotonic() - started
        time.sleep(0.05)
    ctx.expect(False, f"the session's menu row did not change as expected within {timeout} s; last row {row}")


def fixture_usernames(ctx):
    if ctx.provider != "fixture":
        return []
    items = json.loads((ROOT / "harness/fixtures/creds.json").read_text()).get("items", [])
    return [item["username"] for item in items if item.get("username")]


def sign_in_first_fill_approval(ctx):
    """ofs-ml8.8: listing logins asks nothing; the first fill of a login in a session waits for the person, with the
    session's menu row saying needs you and showing the question (the frame's origin and the login's title, never a
    username or password) and its two answers, and the icon showing needs-you. Deny fails the call with nothing typed and is
    not remembered; Allow for This Session fills, and covers the session's later sign_in and fill_totp of that login without
    asking. Another session asks again, and an id that is not one of the frame's logins is refused without asking. The menu
    is read through `status --json`, never opened, and the app is never activated."""
    ensure_fixture_server()
    before = ctx.scenarios.status_report(windows=False)["app"]["counters"]
    helper = first_fill_helper(ctx)
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    listed, asked = answered_call(ctx, helper, "sign_in", {}, SIGN_IN_TIMEOUT, answer="deny")
    titles = candidate_titles(listed)
    ctx.expect(not listed.is_error and len(titles) == 2 and not asked, f"listing asked {asked}: {listed.text}")
    item, title = next(iter(titles.items()), ("fixture/login-a", "Login A"))
    question = f"Use the login \u201c{title}\u201d on {ORIGIN}?"

    # The first fill waits for the person: the row says needs you and shows the question.
    thread, box = call_in_thread(helper, "sign_in", {"item": item}, SIGN_IN_TIMEOUT)
    pending = wait_for_question(ctx, helper.session)
    ctx.expect(len(pending) == 1 and pending[0].get("choices") == ["allow_for_session", "deny"], f"{pending}")
    row, app, waited = menu_row(ctx, helper.session, lambda row: bool(row.get("approvals")))
    ctx.record(question_on_menu_after_s=round(waited, 3), icon_state_while_asking=app.get("icon_state"))
    ctx.expect(row.get("badge") == "needs you", f"the row's badge is {row.get('badge')!r}")
    approvals = row.get("approvals") or []
    # The answers by their ids, which do not depend on the menu's language (`choices` holds the titles as shown).
    ctx.expect(len(approvals) == 1 and approvals[0].get("choice_ids") == ["allow_for_session", "deny"]
               and len(approvals[0].get("choices") or []) == 2, f"{approvals}")
    shown = approvals[0].get("prompt", "") if approvals else ""
    if len(title) <= 60:
        ctx.expect(shown == question, f"the question reads {shown!r}, wanted {question!r}")
    ctx.expect(shown.endswith(f"\u201d on {ORIGIN}?"), f"the question does not name the frame's origin: {shown!r}")
    ctx.expect(approvals[0].get("detail") == SIGN_IN_DETAIL if approvals else False, f"{approvals}")
    ctx.expect(not approvals or "frame_line" not in approvals[0], f"a same-origin question has a frame line: {approvals}")
    # The menu's line beneath the row says it needs you and what it asks (ofs-l9d), and the row names its session.
    ctx.expect(row.get("menu_subtitle") == f"Needs you \u00b7 {shown}" and row.get("claude_session_id") == helper.session,
               f"the row's menu line is {row.get('menu_subtitle')!r}: {row}")
    ctx.expect(app.get("icon_state") in ("needs_you", "error"), f"the icon is {app.get('icon_state')!r} while the question waits")
    secrets = fixture_passwords(ctx) + fixture_usernames(ctx)
    ctx.expect(not any(value in json.dumps(approvals, ensure_ascii=False) for value in secrets), "the question holds a username or password")

    answered = ctx.scenarios.dev_approval(helper.session, "deny")
    ctx.expect(answered.get("answered") is True and answered.get("choice") == "deny", f"{answered}")
    denied = joined_reply(ctx, thread, box)
    ctx.expect(denied.is_error and denied.outcome == f'denied: the person denied the use of the saved login "{quoted(title)}" on {ORIGIN} in this '
               f'session; nothing was filled. Do not try this login again unless the person asks you to.', f"{denied.text}")
    events, submits = field_events(helper)
    ctx.expect(events == 0 and submits == 0, f"a denied sign-in typed into the page: {events} field events, {submits} submits")
    menu_row(ctx, helper.session, lambda row: not row.get("approvals") and row.get("badge") != "needs you")

    # A denial is not remembered: the next fill asks again, and Allow for This Session fills.
    signed, asked = answered_call(ctx, helper, "sign_in", {"item": item}, SIGN_IN_TIMEOUT, answer="allow")
    ctx.expect(asked == ["allow_for_session"], f"the fill after a denial asked {asked}")
    ctx.expect(not signed.is_error and "The page then loaded a new page." in signed.outcome, f"{signed.text}")
    ctx.expect("approval: the person allowed this login for this Claude session" in outside(signed), f"{outside(signed)}")
    expect_item(ctx, signed, item)

    # The allow covers the session's next fill of that login: nothing asks (a question would be denied and fail the call).
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    again, asked = answered_call(ctx, helper, "sign_in", {"item": item}, SIGN_IN_TIMEOUT, answer="deny")
    ctx.expect(not again.is_error and not asked, f"the allowed login asked {asked}: {again.text}")

    # fill_totp asks too, and an allow from sign_in covers the login's code.
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/{PAGE}")
    local, asked = answered_call(ctx, helper, "sign_in", {"submit": False}, SIGN_IN_TIMEOUT, answer="allow")
    ctx.expect(not local.is_error and asked == ["allow_for_session"], f"the localhost login asked {asked}: {local.text}")
    match = re.search(r'^login: item "([^"]+)"', local.text, re.MULTILINE)
    local_item = match.group(1) if match else "fixture/totp"
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-single.html")
    typed, asked = answered_call(ctx, helper, "fill_totp", {"ref": snapshot_ref(ctx, helper, "Verification code")}, TOTP_TIMEOUT,
                                 answer="deny")
    ctx.expect(not asked, f"the code of a login the session allows asked {asked}")
    expect_verified(ctx, helper, typed)

    # Another session asks again; an id that is not one of the frame's logins is refused before anything is asked.
    other = first_fill_helper(ctx)
    navigate(ctx, other, f"{ORIGIN}/{PAGE}")
    refused, asked = answered_call(ctx, other, "sign_in", {"item": item}, SIGN_IN_TIMEOUT, answer="deny")
    ctx.expect(asked == ["deny"] and refused.outcome.startswith("denied: "), f"another session asked {asked}: {refused.text}")
    unlisted, asked = answered_call(ctx, other, "sign_in", {"item": local_item}, SIGN_IN_TIMEOUT, answer="deny")
    ctx.expect(not asked and unlisted.is_error and unlisted.outcome.startswith(
        f'origin_mismatch: the login "{local_item}" is not one of the saved logins for {ORIGIN}, the sign-in form\'s frame'), f"{unlisted.text}")
    events, submits = field_events(other)
    ctx.expect(events == 0 and submits == 0, f"the other session's refusals typed into the page: {events} field events, {submits} submits")

    expect_passwords_nowhere(ctx, helper, [listed, denied, signed, again, local])
    expect_passwords_nowhere(ctx, other, [refused, unlisted])
    expect_codes_nowhere(ctx, helper, [typed])
    after = ctx.scenarios.status_report(windows=False)["app"]["counters"]
    for key in ("activations", "frontmost_changes"):
        ctx.record(**{f"{key}_before": before.get(key), f"{key}_after": after.get(key)})
        ctx.expect(after.get(key) == before.get(key), f"{key} changed during the case: {before.get(key)} -> {after.get(key)}")


def first_fill_approval_ends(ctx):
    """ofs-ml8.8: a question ends with its call when the person pauses every session (`paused:`, nothing remembered) and
    when the session ends (`session_ended:`, and the session's allows are forgotten, so its next fill asks again). Nothing
    is typed in either case."""
    ensure_fixture_server()
    helper = first_fill_helper(ctx)
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    listed, _ = answered_call(ctx, helper, "sign_in", {}, SIGN_IN_TIMEOUT, answer="deny")
    titles = candidate_titles(listed)
    ctx.expect(len(titles) == 2, f"{listed.text}")
    (first, _), (second, second_title) = list(titles.items())
    allowed, asked = answered_call(ctx, helper, "sign_in", {"item": first, "submit": False}, SIGN_IN_TIMEOUT, answer="allow")
    ctx.expect(not allowed.is_error and asked == ["allow_for_session"], f"{asked}: {allowed.text}")

    # A pause ends the question; the call fails with paused and nothing is remembered.
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    thread, box = call_in_thread(helper, "sign_in", {"item": second}, SIGN_IN_TIMEOUT)
    wait_for_question(ctx, helper.session)
    try:
        paused = ctx.scenarios.dev_pause("on")
        ctx.expect(paused.get("paused") is True, f"the pause hook failed: {paused}")
        ended = joined_reply(ctx, thread, box)
    finally:
        ctx.scenarios.dev_pause("off")
    ctx.expect(ended.is_error and ended.outcome.startswith(
        "paused: the person paused agents from Offstage's menu bar icon while this call waited for their approval of the "
        f'saved login "{quoted(second_title)}" on {ORIGIN}; nothing was filled.'), f"{ended.text}")
    ctx.expect(ctx.scenarios.dev_approval(helper.session, "list").get("pending") == [], "the question outlived the pause")

    # The session's end ends the question (session_ended) and forgets the session's allows.
    thread, box = call_in_thread(helper, "sign_in", {"item": second}, SIGN_IN_TIMEOUT)
    wait_for_question(ctx, helper.session)
    answer = ctx.scenarios.dev_session_hook(helper.session, "--dev-end-session")
    ctx.expect(answer.get("ended") is True, f"the end-session hook failed: {answer}")
    gone = joined_reply(ctx, thread, box)
    ctx.expect(gone.is_error and gone.outcome == "session_ended: this Offstage session ended while the call waited for the person's "
               "approval; nothing was filled.", f"{gone.text}")
    # The ended session's helper is no longer attached; Claude Code reconnects with the same session id, as in
    # reattach-same-id, and the new session starts with no allows.
    session = helper.session
    helper.stop()
    helper = ctx.helper(session=session)
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    forgotten, asked = answered_call(ctx, helper, "sign_in", {"item": first}, SIGN_IN_TIMEOUT, answer="deny")
    ctx.expect(asked == ["deny"] and forgotten.outcome.startswith("denied: "), f"after the session ended, its allow still held: {asked}")
    events, submits = field_events(helper)
    ctx.expect(events == 0 and submits == 0, f"a refused sign-in typed into the page: {events} field events, {submits} submits")
    expect_passwords_nowhere(ctx, helper, [listed, allowed, ended, gone, forgotten])


# The system notifications of the waits on the person (ofs-ml8.5), through the runner's opt-out.

# The Options each question's notification offers (ofs-ab4): the menu's answers, then Show in Menu.
NOTIFICATION_ACTIONS = {
    "login_approval": ["Allow for This Session", "Deny", "Show in Menu"],
    "passkey_creation": ["Allow Once", "Deny", "Show in Menu"],
    "passkey_sign_in": ["Allow Once", "Allow for This Session", "Deny", "Show in Menu"],
}
# The answer whose menu item a click highlights (ofs-4hx): Allow for This Session, or Allow Once without it.
NOTIFICATION_HIGHLIGHTS = {"login_approval": "allow_for_session", "passkey_creation": "allow_once", "passkey_sign_in": "allow_for_session"}
CLICK_RESPONSES = ("status_menu", "fallback_window", "bring_forward", "menu_already_open")
HIGHLIGHT_ROUTES = ("menu_highlight", "rows_first")


def login_body(title):
    """A login's first-fill notification body (ofs-ab4): the login's title and the fixture origin's host, no scheme or port."""
    return f"Use \u201c{title}\u201d on {ORIGIN.split('//')[-1].rsplit(':', 1)[0]}?"


def notifications_status(ctx):
    """`status --json`'s app.notifications; fails the case when the app reports none."""
    report = ctx.scenarios.status_report(windows=False) or {}
    notifications = (report.get("app") or {}).get("notifications")
    ctx.expect(isinstance(notifications, dict), f"status --json has no notifications object: {notifications}")
    return notifications


def notification_wait(ctx, notification_id, present=True, timeout=5):
    """Polls `status --json` until the wait `notification_id` is listed (or, with present False, gone); returns (wait or
    None, the notifications object)."""
    deadline = time.monotonic() + timeout
    while True:
        notifications = notifications_status(ctx)
        wait = next((w for w in notifications.get("waits") or [] if w.get("id") == notification_id), None)
        if (wait is not None) == present or time.monotonic() >= deadline:
            break
        time.sleep(0.05)
    ctx.expect((wait is not None) == present,
               f"the notification {notification_id} is {'not listed' if present else 'still listed'}: {notifications}")
    return wait, notifications


def expect_withheld_wait(ctx, wait, session, kind, title, body, hidden):
    """A wait of `session` withheld by the opt-out: its kind, its text (`title`, the row's, and `body`, which names what the
    question approves), the Options its kind offers, and none of `hidden` in the text."""
    ctx.expect(wait.get("session") == session, f"the wait names session {wait.get('session')!r}, not {session!r}")
    ctx.expect(wait.get("kind") == kind, f"the wait's kind is {wait.get('kind')!r}, wanted {kind!r}")
    ctx.expect(wait.get("state") == "withheld_for_tests", f"the wait is {wait.get('state')!r} during a test run, not withheld")
    ctx.expect(wait.get("title") == title, f"the notification's title is {wait.get('title')!r}, wanted the row's {title!r}")
    ctx.expect(wait.get("body") == body, f"the notification's body is {wait.get('body')!r}, wanted {body!r}")
    ctx.expect(wait.get("actions") == NOTIFICATION_ACTIONS[kind], f"the notification's Options are {wait.get('actions')!r}")
    shown = f"{wait.get('title')}\n{wait.get('body')}"
    leaked = [value for value in hidden if value and value in shown]
    ctx.expect(not leaked and "http" not in shown, f"the notification names {leaked or 'an address'}: {shown!r}")


def expect_rehearsed_click(ctx, notification_id, session, kind, action=None):
    """Rehearses a click on `notification_id` (or, with `action` "show-in-menu", its Show in Menu): `session`'s row comes
    first, the question's Allow item is the one to highlight, nothing is shown and no span is held; the answer says a real
    click holds the person's span."""
    answer = ctx.scenarios.dev_notification_click(notification_id, action=action)
    click = answer.get("click") or {}
    ctx.record(**{"notification_click" if action is None else "notification_show_in_menu": click})
    ctx.expect(click.get("action") == (None if action is None else "show_in_menu"), f"the click's action is {click.get('action')!r}")
    ctx.expect(click.get("highlight") == NOTIFICATION_HIGHLIGHTS[kind], f"the click highlights {click.get('highlight')!r}")
    route = click.get("highlight_route")
    ctx.expect(route in HIGHLIGHT_ROUTES and (route == "rows_first" or click.get("response") == "status_menu"),
               f"the highlight's route is {route!r} for a {click.get('response')!r} response")
    ctx.expect(click.get("highlight_result") is None, f"a rehearsal tried the highlight: {click}")
    ctx.expect(answer.get("clicked") is True, f"the simulated click did not land: {answer}")
    ctx.expect(click.get("id") == notification_id and click.get("session") == session, f"the click names {click}")
    ctx.expect(click.get("rehearsal") is True, f"the dev hook's click was not a rehearsal: {click}")
    ctx.expect(click.get("person_span") is True, f"a real click would not hold the person's span: {click}")
    ctx.expect(click.get("response") in CLICK_RESPONSES, f"the click's response is {click.get('response')!r}")
    ctx.expect(click.get("first_row_session") == session, f"the menu's first row is {click.get('first_row_session')!r}, not the session's")


def expect_rehearsed_answer(ctx, notification_id, session, approval_id, action, choice, answering, offered=True):
    """Chooses `action` in `notification_id`'s Options through the dev hook: rehearsed (the question stays) or, with
    `answering`, answered through the dev approval path. Returns the answer object."""
    reply = ctx.scenarios.dev_notification_click(notification_id, action=action, answer=answering)
    answer = reply.get("answer") or {}
    ctx.record(**{f"notification_answer_{action}{'_answered' if answering else ''}": answer})
    ctx.expect(reply.get("clicked") is True, f"the simulated answer did not land: {reply}")
    ctx.expect(answer.get("id") == notification_id and answer.get("session") == session and answer.get("approval") == approval_id,
               f"the answer names {answer}")
    ctx.expect(answer.get("choice") == choice and answer.get("rehearsal") is True, f"{answer}")
    ctx.expect(answer.get("offered") is offered, f"the notification {'does not offer' if offered else 'offers'} {choice}: {answer}")
    if offered:
        ctx.expect(answer.get("reason") is None and answer.get("person_span") is True, f"a real answer would not run in the person's span: {answer}")
        ctx.expect(answer.get("answered") is answering, f"answered is {answer.get('answered')!r}, wanted {answering}: {answer}")
    else:
        ctx.expect(answer.get("answered") is False and answer.get("reason") == "the notification does not offer that answer", f"{answer}")
    return answer


def expect_nothing_posted(ctx, before, after):
    """Across the case: nothing posted, the permission not asked, the opt-out still on."""
    for key in ("posted", "authorization_requested", "authorization"):
        ctx.expect(after.get(key) == before.get(key), f"notifications' {key} changed during the case: {before.get(key)} -> {after.get(key)}")
    ctx.expect(after.get("posting") == "off_for_tests", f"notifications are {after.get('posting')!r} during a test run")


def notification_first_fill(ctx):
    """ofs-ml8.5, ofs-ab4, ofs-4hx: a login's first fill waits on the person, and the wait is one notification: while the
    runner's opt-out holds it is withheld, and `status --json` lists it with the session's row title and a body naming the
    login's title and the site's host ("Use “<title>” on 127.0.0.1?"), never the origin's scheme or port, the item id, a
    username or a password, with the Options Allow for This Session, Deny and Show in Menu. A rehearsed click and a
    rehearsed Show in Menu bring the session's row first with its Allow for This Session item the one to highlight, show
    nothing and hold no span. Deny ends the question and the wait, and a click on the ended wait lands nowhere. Nothing is
    posted, the permission is never asked, and the app is never activated."""
    ensure_fixture_server()
    before = ctx.scenarios.status_report(windows=False)["app"]["counters"]
    notified = notifications_status(ctx)
    ctx.expect(notified.get("posting") == "off_for_tests", f"the runner's opt-out is not in place: {notified}")
    helper = first_fill_helper(ctx)
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    listed, _ = answered_call(ctx, helper, "sign_in", {}, SIGN_IN_TIMEOUT, answer="deny")
    titles = candidate_titles(listed)
    ctx.expect(len(titles) == 2, f"{listed.text}")
    item, title = next(iter(titles.items()))

    thread, box = call_in_thread(helper, "sign_in", {"item": item}, SIGN_IN_TIMEOUT)
    try:
        pending = wait_for_question(ctx, helper.session)
        notification_id = f"offstage.approval.{pending[0]['id']}"
        row, _, _ = menu_row(ctx, helper.session, lambda row: bool(row.get("approvals")))
        wait, during = notification_wait(ctx, notification_id)
        ctx.record(notification_wait=wait)
        hidden = [ORIGIN, ORIGIN.split("//")[-1], item] + fixture_passwords(ctx) + fixture_usernames(ctx)
        body = login_body(title) if len(title) <= 60 else wait.get("body")
        expect_withheld_wait(ctx, wait, helper.session, "login_approval", row.get("title"), body, hidden)
        ctx.expect(during.get("withheld_for_tests", 0) > notified.get("withheld_for_tests", 0), f"the wait was not counted: {during}")
        expect_rehearsed_click(ctx, notification_id, helper.session, "login_approval")
        expect_rehearsed_click(ctx, notification_id, helper.session, "login_approval", action="show-in-menu")
    finally:
        answered = ctx.scenarios.dev_approval(helper.session, "deny")
    ctx.expect(answered.get("answered") is True, f"{answered}")
    denied = joined_reply(ctx, thread, box)
    ctx.expect(denied.is_error and denied.outcome.startswith("denied: "), f"{denied.text}")

    _, after = notification_wait(ctx, notification_id, present=False)
    missed = ctx.scenarios.dev_notification_click(notification_id)
    ctx.expect(missed.get("clicked") is False, f"a click on an ended wait landed: {missed}")
    expect_nothing_posted(ctx, notified, after)
    ctx.expect(after.get("clicks", 0) == notified.get("clicks", 0) + 2, f"clicks went {notified.get('clicks')} -> {after.get('clicks')}")
    counters = ctx.scenarios.status_report(windows=False)["app"]["counters"]
    for key in ("activations", "frontmost_changes"):
        ctx.expect(counters.get(key) == before.get(key), f"{key} changed during the case: {before.get(key)} -> {counters.get(key)}")
    expect_passwords_nowhere(ctx, helper, [listed, denied])


def notification_passkeys(ctx):
    """ofs-ml8.5, ofs-ab4: a passkey's creation and its sign-in each wait on the person, and each wait is one notification,
    withheld while the runner's opt-out holds, whose body is the menu's question naming the site ("Create a passkey for
    localhost?", "Sign in to localhost with the agent's passkey?"), never the origin's scheme or port, with the Options its
    menu question offers. Each ends with its answer; a rehearsed click on each brings the session's row first with its
    Allow item the one to highlight. Nothing is posted and the permission is never asked."""
    ensure_fixture_server()
    notified = notifications_status(ctx)
    ctx.expect(notified.get("posting") == "off_for_tests", f"the runner's opt-out is not in place: {notified}")
    helper = first_fill_helper(ctx)
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/{PASSKEY_PAGE}")
    hidden = [LOCAL_ORIGIN, LOCAL_ORIGIN.split("//")[-1]]

    for button, kind, answer, wanted, body in (("Register", "passkey_creation", "allow-once", "fx-registered", CREATE_PROMPT),
                                               ("Sign in", "passkey_sign_in", "deny", "fx-error NotAllowedError: The operation either timed out or was not allowed.", SIGN_IN_PROMPT)):
        thread, box = call_in_thread(helper, "click", {"role": "button", "name": button}, 60)
        try:
            pending = wait_for_question(ctx, helper.session)
            notification_id = f"offstage.approval.{pending[0]['id']}"
            row, _, _ = menu_row(ctx, helper.session, lambda row: bool(row.get("approvals")))
            wait, _ = notification_wait(ctx, notification_id)
            ctx.record(**{f"notification_wait_{kind}": wait})
            expect_withheld_wait(ctx, wait, helper.session, kind, row.get("title"), body, hidden)
            expect_rehearsed_click(ctx, notification_id, helper.session, kind)
        finally:
            answered = ctx.scenarios.dev_approval(helper.session, answer)
        ctx.expect(answered.get("answered") is True, f"{button}: the dev hook did not answer {answer}: {answered}")
        clicked = joined_reply(ctx, thread, box)
        ctx.expect(not clicked.is_error, f"{button}: {clicked.text}")
        reply = Reply(helper.call("wait", {"text": wanted, "timeoutMs": 15000}, timeout=60))
        ctx.expect(not reply.is_error, f"{button}: the page never said {wanted!r}: {reply.text}")
        notification_wait(ctx, notification_id, present=False)

    expect_nothing_posted(ctx, notified, notifications_status(ctx))


def notification_answer_case(ctx, action, choice):
    """A login's first fill answered from its notification's Options (ofs-ab4): the answer rehearsed first leaves the
    question waiting, an answer the login does not offer (Allow Once) is refused, and the answer given through the dev hook
    ends the question and the wait as the menu's answer does. Returns (helper, item, title, the call's reply, the listing's
    reply)."""
    ensure_fixture_server()
    before = ctx.scenarios.status_report(windows=False)["app"]["counters"]
    notified = notifications_status(ctx)
    ctx.expect(notified.get("posting") == "off_for_tests", f"the runner's opt-out is not in place: {notified}")
    helper = first_fill_helper(ctx)
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    listed, _ = answered_call(ctx, helper, "sign_in", {}, SIGN_IN_TIMEOUT, answer="deny")
    titles = candidate_titles(listed)
    ctx.expect(len(titles) == 2, f"{listed.text}")
    item, title = next(iter(titles.items()))

    thread, box = call_in_thread(helper, "sign_in", {"item": item}, SIGN_IN_TIMEOUT)
    answered = {}
    try:
        pending = wait_for_question(ctx, helper.session)
        approval_id = pending[0]["id"]
        notification_id = f"offstage.approval.{approval_id}"
        wait, _ = notification_wait(ctx, notification_id)
        ctx.expect(wait.get("actions") == NOTIFICATION_ACTIONS["login_approval"], f"the notification's Options are {wait.get('actions')!r}")
        expect_rehearsed_answer(ctx, notification_id, helper.session, approval_id, action, choice, answering=False)
        still = ctx.scenarios.dev_approval(helper.session, "list")
        ctx.expect([q.get("id") for q in still.get("pending") or []] == [approval_id], f"a rehearsal answered the question: {still}")
        expect_rehearsed_answer(ctx, notification_id, helper.session, approval_id, "allow-once", "allow_once", answering=False,
                                offered=False)
        answered = expect_rehearsed_answer(ctx, notification_id, helper.session, approval_id, action, choice, answering=True)
    finally:
        if not answered.get("answered"):
            ctx.scenarios.dev_approval(helper.session, "deny")
    reply = joined_reply(ctx, thread, box)

    _, after = notification_wait(ctx, notification_id, present=False)
    last = after.get("last_answer") or {}
    ctx.expect(last.get("id") == notification_id and last.get("answered") is True,
               f"status's last answer disagrees with the hook's answered reply: {last}")
    late = ctx.scenarios.dev_notification_click(notification_id, action=action, answer=True)
    ctx.expect(late.get("clicked") is False, f"an answer on an ended wait landed: {late}")
    expect_nothing_posted(ctx, notified, after)
    ctx.expect(after.get("answers", 0) == notified.get("answers", 0) + 3, f"answers went {notified.get('answers')} -> {after.get('answers')}")
    counters = ctx.scenarios.status_report(windows=False)["app"]["counters"]
    for key in ("activations", "frontmost_changes"):
        ctx.expect(counters.get(key) == before.get(key), f"{key} changed during the case: {before.get(key)} -> {counters.get(key)}")
    return helper, item, title, reply, listed


def notification_allow(ctx):
    """ofs-ab4: a login's first fill allowed from its notification's Allow for This Session (the dev hook's simulated
    action, answering through the dev approval path): rehearsed, the question stays; answered, sign_in fills the login and
    the allow covers the session's next fill without asking, as the menu's Allow for This Session does. Allow Once is not
    offered for a login. The wait ends with the answer, a late answer lands nowhere, nothing is posted, and the app is never
    activated."""
    helper, item, _, signed, listed = notification_answer_case(ctx, "allow", "allow_for_session")
    ctx.expect(not signed.is_error and "The page then loaded a new page." in signed.outcome, f"{signed.text}")
    ctx.expect("approval: the person allowed this login for this Claude session" in outside(signed), f"{outside(signed)}")
    expect_item(ctx, signed, item)
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    again, asked = answered_call(ctx, helper, "sign_in", {"item": item}, SIGN_IN_TIMEOUT, answer="deny")
    ctx.expect(not again.is_error and not asked, f"the login allowed from the notification asked again: {asked}: {again.text}")
    expect_passwords_nowhere(ctx, helper, [listed, signed, again])


def notification_deny(ctx):
    """ofs-ab4: a login's first fill denied from its notification's Deny (the dev hook's simulated action, answering
    through the dev approval path): rehearsed, the question stays; answered, sign_in fails as denied with nothing typed,
    as the menu's Deny does. The wait ends with the answer, a late answer lands nowhere, nothing is posted, and the app is
    never activated."""
    helper, _, title, denied, listed = notification_answer_case(ctx, "deny", "deny")
    ctx.expect(denied.is_error and denied.outcome.startswith(f'denied: the person denied the use of the saved login "{quoted(title)}"'),
               f"{denied.text}")
    events, submits = field_events(helper)
    ctx.expect(events == 0 and submits == 0, f"a denied sign-in typed into the page: {events} field events, {submits} submits")
    expect_passwords_nowhere(ctx, helper, [listed, denied])


PASSKEY_PAGE = "passkey.html"
CREATE_PROMPT = "Create a passkey for localhost?"
SIGN_IN_PROMPT = "Sign in to localhost with the agent's passkey?"


def passkey_press(ctx, helper, button, answer, wanted):
    """Clicks `button` on the passkey page while nobody answers, then answers the question it raises with `answer` through
    the dev hook (none when `answer` is None: then no question may come), and waits for the status line `wanted`. Returns
    the question asked (its id, prompt, detail and choices) or None."""
    thread, box = call_in_thread(helper, "click", {"role": "button", "name": button}, 60)
    question = None
    if answer is not None:
        pending = wait_for_question(ctx, helper.session)
        question = pending[0] if pending else None
        answered = ctx.scenarios.dev_approval(helper.session, answer)
        ctx.expect(answered.get("answered") is True, f"{button}: the dev hook did not answer {answer}: {answered}")
    clicked = joined_reply(ctx, thread, box)
    ctx.expect(not clicked.is_error, f"{button}: {clicked.text}")
    if answer is None:
        listed = ctx.scenarios.dev_approval(helper.session, "list")
        ctx.expect(listed.get("pending") == [], f"{button}: a question came when none should: {listed}")
    reply = Reply(helper.call("wait", {"text": wanted, "timeoutMs": 15000}, timeout=60))
    ctx.expect(not reply.is_error, f"{button}: the page never said {wanted!r}: {reply.text}")
    return question


def passkey_register_sign_in(ctx):
    """ofs-0y0.19: the app sets the passkey shim on every session. On passkey.html (localhost) Register asks the person
    (Allow Once, Deny; the question names the site, never key material, and shows on the session's menu row) and, allowed
    once, registers; the page checks the attestation as a relying party. The first Sign in asks (Allow Once, Allow for This
    Session, Deny); allowed for the session, it signs, and the second Sign in signs without a question, the page verifying
    each ES256 signature and a rising count. A later Register still asks and, denied, is NotAllowedError. The test session's
    passkey is kept in memory only, so status lists no localhost passkey. The app is never activated."""
    ensure_fixture_server()
    before = ctx.scenarios.status_report(windows=False)["app"]["counters"]
    helper = first_fill_helper(ctx)
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/{PASSKEY_PAGE}")

    thread, box = call_in_thread(helper, "click", {"role": "button", "name": "Register"}, 60)
    pending = wait_for_question(ctx, helper.session)
    created = pending[0] if pending else {}
    ctx.expect(created.get("prompt") == CREATE_PROMPT and created.get("choices") == ["allow_once", "deny"], f"{pending}")
    row, _, waited = menu_row(ctx, helper.session, lambda row: bool(row.get("approvals")))
    ctx.record(passkey_question_on_menu_after_s=round(waited, 3))
    approvals = row.get("approvals") or []
    ctx.expect(len(approvals) == 1 and approvals[0].get("choice_ids") == ["allow_once", "deny"]
               and len(approvals[0].get("choices") or []) == 2, f"{approvals}")
    answered = ctx.scenarios.dev_approval(helper.session, "allow-once")
    ctx.expect(answered.get("answered") is True and answered.get("choice") == "allow_once", f"{answered}")
    clicked = joined_reply(ctx, thread, box)
    ctx.expect(not clicked.is_error, f"Register: {clicked.text}")
    registered = Reply(helper.call("wait", {"text": "fx-registered", "timeoutMs": 15000}, timeout=60))
    ctx.expect(not registered.is_error, f"the page did not register: {registered.text}")

    first = passkey_press(ctx, helper, "Sign in", "allow", "fx-signed-in 1")
    ctx.expect((first or {}).get("prompt") == SIGN_IN_PROMPT
               and (first or {}).get("choices") == ["allow_once", "allow_for_session", "deny"], f"{first}")
    passkey_press(ctx, helper, "Sign in", None, "fx-signed-in 2")
    state = page_value(helper, "return window.__passkey") or {}
    ctx.expect(state.get("checks") == ["registration verified", "sign-in 1 verified", "sign-in 2 verified"]
               and not state.get("errors"), f"the page's own checks: {state}")

    denied = passkey_press(ctx, helper, "Register", "deny", "fx-error NotAllowedError: The operation either timed out or was not allowed.")
    ctx.expect((denied or {}).get("choices") == ["allow_once", "deny"], f"creating asked {denied}")

    report = ctx.scenarios.status_report(windows=False) or {}
    passkeys = (report.get("app") or {}).get("passkeys")
    ctx.record(passkeys_in_status=passkeys)
    ctx.expect(isinstance(passkeys, dict), f"status --json has no passkeys object: {passkeys}")
    ctx.expect(not any(site.get("site") == "localhost" for site in (passkeys or {}).get("sites") or []),
               f"the test session's passkey reached the persistent store: {passkeys}")
    after = report.get("app", {}).get("counters", {})
    for key in ("activations", "frontmost_changes"):
        ctx.expect(after.get(key) == before.get(key), f"{key} changed during the case: {before.get(key)} -> {after.get(key)}")


def totp_stuck(ctx):
    """A page that rejects the code at the last digit, keeps its first three digits in the field, echoes them in its error and
    will not let the field be cleared (ofs-fwl): fill_totp fails as value not accepted and cannot clear the field, so the fill
    lock holds, but reads go through: the text and snapshot reads show the error with the echoed digits scrubbed and no run
    of any code, while evaluate stays refused with the lock's own words. Loading the page again lifts the lock."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-single.html?stuck=1")
    typed = fill_totp(ctx, helper, ref=snapshot_ref(ctx, helper, "Verification code"))
    ctx.expect(typed.is_error and typed.outcome == "fill failed: value not accepted.", f"{typed.text}")
    ctx.expect(any("read goes through, with the field and the code left out" in line for line in outside(typed)), f"{outside(typed)}")
    text = Reply(helper.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(not text.is_error and "fx-code-stuck: [redacted] is not a whole code" in text.text,
               f"the read does not show the page's error, scrubbed: {text.text[:400]!r}")
    snapshot = Reply(helper.call("read", {"mode": "snapshot"}, timeout=90))
    ctx.expect(not snapshot.is_error and '"Verification code"' in snapshot.text, f"{snapshot.text[:400]!r}")
    refused = Reply(helper.call("evaluate", {"script": "return document.getElementById('code').value", "world": "page"}, timeout=60))
    ctx.expect(refused.is_error and refused.text.startswith("fill-locked: a field on tab ")
               and "still holds part of a one-time code" in refused.text, f"{refused.text}")
    replies = [typed, text, snapshot, refused]
    expect_codes_nowhere(ctx, helper, replies)
    # No run of three digits of any code in the page text the reads returned (the address line holds the port, refs hold
    # node ids, so both are left out).
    for code in fixture_codes(ctx):
        runs = {code[start:start + 3] for start in range(len(code) - 2)}
        for index, reply in enumerate(replies[1:3]):
            lines = reply.text.splitlines()
            inside = lines[lines.index(MARKER_OPEN) + 1:] if MARKER_OPEN in lines else []
            page = "\n".join(re.sub(r"\[[^\]]*\]", "", line) for line in inside if not line.startswith("url:"))
            ctx.expect(not any(run in page for run in runs), f"read {index + 1} holds a run of a one-time code's digits")
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-single.html")
    lifted, value = evaluated(helper, "return window.__totp.submits")
    ctx.expect(not lifted.is_error and value == 0, f"the page loaded again is still fill-locked: {lifted.text[:300]}")


CASES = {
    "tool-sign-in": tool_sign_in,
    "sign-in-match": sign_in_match,
    "sign-in-candidates": sign_in_candidates,
    "sign-in-origin-mismatch": sign_in_origin_mismatch,
    "sign-in-http-refused": sign_in_http_refused,
    "sign-in-no-form-cleared": sign_in_no_form_cleared,
    # A sign-in form in a cross-origin frame (ofs-285.1).
    "sign-in-cross-origin-frame": sign_in_cross_origin_frame,
    "sign-in-live-on-demand": sign_in_live_on_demand,
    # fill_totp (ofs-57v.9).
    "tool-fill-totp": tool_fill_totp,
    "totp-single": totp_single,
    "totp-six-box": totp_six_box,
    "totp-stuck": totp_stuck,
    # fill_totp on split code entries (ofs-m0j).
    "totp-split": totp_split,
    "totp-split-rejected": totp_split_rejected,
    # The leak gate's forcing cases (ofs-57v.10).
    "sign-in-password-retry": sign_in_password_retry,
    "totp-invalid-key-press": totp_invalid_key_press,
    "session-cookie-nowhere": session_cookie_nowhere,
    # The fetch tool through the session's login (ofs-5uz.9).
    "fetch-session-cookie-nowhere": fetch_session_cookie_nowhere,
    # The requests tool on the fixture token (ofs-xqd.3).
    "requests-token-nowhere": requests_token_nowhere,
    # The requests tool's header replay, Authorization included (ofs-5uz.35).
    "requests-bearer-replay": requests_bearer_replay,
    # The person's approval of a login's first fill (ofs-ml8.8).
    "sign-in-first-fill-approval": sign_in_first_fill_approval,
    "first-fill-approval-ends": first_fill_approval_ends,
    # Agent-owned passkeys with the person's approval (ofs-0y0.19).
    "passkey-register-sign-in": passkey_register_sign_in,
    # The system notification of each wait on the person (ofs-ml8.5).
    "notification-first-fill": notification_first_fill,
    "notification-passkeys": notification_passkeys,
    # Allow and Deny from a notification's Options (ofs-ab4).
    "notification-allow": notification_allow,
    "notification-deny": notification_deny,
}

# How each case may run under harness/e2e.zsh --parallel (harness/e2e/scopes.py): "session-local" when it touches only
# the pages of the sessions it starts, "app-global: <why>" when it must run alone.
SCOPES = {
    "tool-sign-in": "session-local",
    "sign-in-match": "session-local",
    "sign-in-candidates": "session-local",
    "sign-in-origin-mismatch": "session-local",
    "sign-in-http-refused": "session-local",
    "sign-in-no-form-cleared": "session-local",
    "sign-in-cross-origin-frame": "session-local",
    "sign-in-live-on-demand": "session-local",
    "tool-fill-totp": "session-local",
    "totp-single": "session-local",
    "totp-six-box": "session-local",
    "totp-stuck": "session-local",
    "totp-split": "session-local",
    "totp-split-rejected": "session-local",
    "sign-in-password-retry": "app-global: looks in the app's log for the dev fault's line, which names no session",
    "totp-invalid-key-press": "app-global: looks in the app's log for the dev fault's line, which names no session",
    "session-cookie-nowhere": "session-local",
    "fetch-session-cookie-nowhere": "session-local",
    "requests-token-nowhere": "session-local",
    "requests-bearer-replay": "session-local",
    "sign-in-first-fill-approval": ("app-global: reads the menu bar icon and compares the app's activation and frontmost "
                                    "counters before and after"),
    "first-fill-approval-ends": "app-global: pauses every session of the app and ends a session",
    "passkey-register-sign-in": "app-global: compares the app's counters before and after and reads the app's passkey listing",
    "notification-first-fill": ("app-global: reads the app's notification counts before and after, rehearses a click that puts "
                                "the session's rows first in the app's menu, and compares the app's activation and frontmost "
                                "counters"),
    "notification-passkeys": ("app-global: reads the app's notification counts before and after and rehearses a click that "
                              "puts the session's rows first in the app's menu"),
    "notification-allow": ("app-global: reads the app's notification and answer counts before and after and compares the "
                           "app's activation and frontmost counters"),
    "notification-deny": ("app-global: reads the app's notification and answer counts before and after and compares the "
                          "app's activation and frontmost counters"),
}
