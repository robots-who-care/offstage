"""The credentials suite: sign_in (ofs-57v.8) and fill_totp (ofs-57v.9) through the real helper and app, on the run's
credential provider (harness/e2e/provider.py: the fixture provider unless --provider 1password).

Implemented: tool-sign-in, sign-in-match, sign-in-candidates, sign-in-origin-mismatch, sign-in-http-refused and
sign-in-no-form-cleared (ofs-57v.8). No case reaches no_matching_item: both fixture origins have logins, and no other
loopback origin reaches the fixture server; SignInTests (WebKitEngineTests) covers it with a fixture file of its own.

fill_totp's cases (ofs-57v.9) run on harness/fixtures/pages/totp-single.html, totp-six-box.html and totp-frame.html on
localhost, where the fixture provider has the `totp` login: tool-fill-totp (the tool end to end on a single field, the
login chosen without an id, no code where the provider has none, a code field in a frame), totp-single (one trusted
keydown and keyup per digit and no paste, and a page that rejects the code) and totp-six-box (a split code typed from the
first box, reached from another). A submit asks the fixture server (/api/totp-check) whether the code is the `totp` item's
for this period or a neighbor; the page then goes to <page>?verified=1. With the fixture provider a case checks that, and
that no code (this period's or a neighbor's) is in any reply, the helper's trace or log, or the session's spill folder.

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
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from skeleton import ORIGIN, Reply, ensure_fixture_server, spill_folder  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PORT2 = os.environ.get("FIXTURE_PORT2", "18462")
LOCAL_ORIGIN = f"http://localhost:{PORT2}"
# A name under localhost that reaches the same loopback server, as the corpus pages do. The origin matcher allows http
# only on localhost itself, 127/8 and ::1, so this http origin is refused.
OFF_MAC_ORIGIN = f"http://sign-in.localhost:{os.environ.get('FIXTURE_PORT1', '18461')}"
PAGE = "sign-in.html"
MARKER_OPEN = "<untrusted-page-content>"
SIGN_IN_TIMEOUT = 150  # the provider's 60 s approval window for each field, and the settle


def sign_in(helper, **arguments):
    return Reply(helper.call("sign_in", arguments, timeout=SIGN_IN_TIMEOUT))


def navigate(ctx, helper, url):
    reply = Reply(helper.call("navigate", {"url": url}, timeout=60))
    ctx.expect(not reply.is_error, f"{url} did not load: {reply.text}")
    return reply


def page_value(helper, script):
    """A page-world value from evaluate's JSON body (the fixture's globals live in the page's world)."""
    reply = Reply(helper.call("evaluate", {"script": script, "world": "page"}, timeout=60))
    lines = reply.text.splitlines()
    inside = lines[lines.index(MARKER_OPEN) + 1:] if MARKER_OPEN in lines else []
    blank = inside.index("") if "" in inside else len(inside)
    body = "\n".join(inside[blank + 1:-1])
    return json.loads(body) if body else None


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

def tool_sign_in(ctx):
    """The tool end to end on 127.0.0.1: the two logins are listed, the first is chosen by id, both fields fill, Enter in
    the password field submits, the next page loads (which releases the fill lock: a read works at once), and no password
    appears anywhere."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    listed = sign_in(helper)
    ids = candidate_ids(listed)
    ctx.expect(not listed.is_error and listed.outcome.startswith("choose a login: 2 saved logins match"), f"{listed.text}")
    ctx.expect(len(ids) == 2, f"two candidates, got {ids}")
    chosen = ids[0] if ids else "fixture/login-a"
    signed = sign_in(helper, item=chosen)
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
    reply = sign_in(helper)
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
    listed = sign_in(helper)
    ids = candidate_ids(listed)
    ctx.expect(not listed.is_error and len(ids) == 2, f"{listed.text}")
    ctx.expect(all("one-time code: " in line for line in outside(listed) if line.startswith("login ")), f"{outside(listed)}")
    events, submits = field_events(helper)
    ctx.expect(events == 0 and submits == 0, f"listing typed into the page: {events} field events, {submits} submits")
    chosen = ids[1] if len(ids) > 1 else "fixture/login-b"
    signed = sign_in(helper, item=chosen)
    ctx.expect(not signed.is_error and "The page then loaded a new page." in signed.outcome, f"{signed.text}")
    expect_item(ctx, signed, chosen)
    expect_passwords_nowhere(ctx, helper, [listed, signed])


def sign_in_origin_mismatch(ctx):
    """An item for localhost, given by id on the 127.0.0.1 page: origin_mismatch with frame_origin and item_domains, not one
    event on the login fields, no submit. The id comes from a localhost sign-in with submit false (that page is then left)."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/{PAGE}")
    learned = sign_in(helper, submit=False)
    match = re.search(r'^login: item "([^"]+)"', learned.text, re.MULTILINE)
    ctx.expect(not learned.is_error and match is not None, f"the localhost login was not used: {learned.text}")
    item = match.group(1) if match else "fixture/totp"
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}")
    reply = sign_in(helper, item=item)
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
        reply = sign_in(helper, **arguments)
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
    none = sign_in(helper)
    ctx.expect(none.is_error and none.outcome.startswith("no_sign_in_form: "), f"{none.text}")
    navigate(ctx, helper, f"{ORIGIN}/{PAGE}?fail=1")
    listed = sign_in(helper)
    ids = candidate_ids(listed)
    failed = sign_in(helper, item=ids[0] if ids else "fixture/login-a")
    ctx.expect(not failed.is_error and "The sign-in did not move on" in failed.outcome and "so the fill lock lifted" in failed.text,
               f"{failed.text}")
    read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(not read.is_error and "fx-wrong-password" in read.text, f"the read after the cleared sign-in failed: {read.text[:300]!r}")
    lengths = page_value(helper, "return [document.getElementById('user').value.length, document.getElementById('pass').value.length]")
    ctx.expect(lengths == [0, 0], f"the fields were not cleared: lengths {lengths}")
    expect_passwords_nowhere(ctx, helper, [none, listed, failed, read])


# fill_totp (ofs-57v.9).

TOTP_TIMEOUT = 150  # the provider's approval window, the rollover wait (under 5 s), the typing and the settle


def fill_totp(helper, **arguments):
    return Reply(helper.call("fill_totp", arguments, timeout=TOTP_TIMEOUT))


def snapshot_ref(ctx, helper, name):
    """The ref of the textbox `name` in a snapshot read."""
    reply = Reply(helper.call("read", {"mode": "snapshot"}, timeout=90))
    match = re.search(r'^- textbox "%s" \[ref=([^\]]+)\]' % re.escape(name), reply.text, re.MULTILINE)
    ctx.expect(match is not None, f"the snapshot lists no textbox {name!r} with a ref: {reply.text[:600]}")
    return match.group(1) if match else "1"


def fixture_codes(ctx):
    """The `totp` item's codes for the last, this and the next period, from the fixture server's own implementation of RFC
    6238 (harness/fixtures/server.py); empty with another provider."""
    if ctx.provider != "fixture":
        return []
    spec = importlib.util.spec_from_file_location("fixture_server", ROOT / "harness/fixtures/server.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    items = json.loads((ROOT / "harness/fixtures/creds.json").read_text()).get("items", [])
    totp = next(item["totp"] for item in items if item.get("id") == "totp")
    now = time.time()
    return sorted({module.totp_code(totp, now + step * int(totp.get("period", 30))) for step in (-1, 0, 1)})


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
    typed = fill_totp(helper, ref=ref)
    ctx.expect(typed.outcome.startswith("Typed the one-time code of the saved login") and "pressed Enter in the field to submit" in typed.outcome,
               f"{typed.text}")
    expect_verified(ctx, helper, typed)
    ctx.expect(any(line.startswith("login: item ") for line in outside(typed)), f"{outside(typed)}")
    ctx.expect(f"frame origin: {LOCAL_ORIGIN}" in outside(typed), f"{outside(typed)}")
    ctx.expect("entry: per-key (a one-time-code field, typed per key)" in outside(typed), f"{outside(typed)}")
    expect_codes_nowhere(ctx, helper, [typed])

    navigate(ctx, helper, f"{ORIGIN}/totp-single.html")
    other = fill_totp(helper, ref=snapshot_ref(ctx, helper, "Verification code"))
    ctx.expect(other.is_error and other.outcome.startswith(f"no_matching_item: no saved login with a one-time code matches {ORIGIN}"),
               f"{other.text}")
    ctx.expect(page_value(helper, "return window.__totp.keys.length") == 0, "a refused call typed into the page")

    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-frame.html")
    framed = fill_totp(helper, ref=snapshot_ref(ctx, helper, "Verification code"))
    ctx.expect(framed.is_error and framed.outcome == "fill failed: input unavailable.", f"{framed.text}")
    ctx.expect("never pasted" in framed.text, f"{framed.text}")
    expect_codes_nowhere(ctx, helper, [other, framed])


def totp_single(ctx):
    """A single code field: one trusted keydown and keyup per digit, no paste, then (with submit false) the page is left
    fill-locked, and a page that rejects the code at the last digit fails as value not accepted with no code anywhere."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-single.html")
    typed = fill_totp(helper, ref=snapshot_ref(ctx, helper, "Verification code"))
    expect_verified(ctx, helper, typed)
    expect_one_press_per_digit(ctx, stored_record(helper))

    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-single.html?reject=1")
    rejected = fill_totp(helper, ref=snapshot_ref(ctx, helper, "Verification code"))
    ctx.expect(rejected.is_error and rejected.outcome == "fill failed: value not accepted.", f"{rejected.text}")
    read = Reply(helper.call("read", {"mode": "text"}, timeout=60))
    ctx.expect(not read.is_error and "fx-rejected" in read.text, f"the page does not show its rejection: {read.text[:300]!r}")
    expect_codes_nowhere(ctx, helper, [typed, rejected, read])


def totp_six_box(ctx):
    """A split code reached from its fourth box: typed from the first, one trusted keydown and keyup per digit, in boxes 0 to
    5; and a page that rejects it and clears the boxes fails as value not accepted."""
    ensure_fixture_server()
    helper = ctx.helper()
    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-six-box.html")
    typed = fill_totp(helper, ref=snapshot_ref(ctx, helper, "Digit 4"))
    expect_verified(ctx, helper, typed)
    ctx.expect("entry: per-key (a one-time-code group of 6 boxes, typed per key from the first box)" in outside(typed), f"{outside(typed)}")
    expect_one_press_per_digit(ctx, stored_record(helper), boxes=True)

    navigate(ctx, helper, f"{LOCAL_ORIGIN}/totp-six-box.html?reject=1")
    rejected = fill_totp(helper, ref=snapshot_ref(ctx, helper, "Digit 1"))
    ctx.expect(rejected.is_error and rejected.outcome == "fill failed: value not accepted.", f"{rejected.text}")
    expect_codes_nowhere(ctx, helper, [typed, rejected])


CASES = {
    "tool-sign-in": tool_sign_in,
    "sign-in-match": sign_in_match,
    "sign-in-candidates": sign_in_candidates,
    "sign-in-origin-mismatch": sign_in_origin_mismatch,
    "sign-in-http-refused": sign_in_http_refused,
    "sign-in-no-form-cleared": sign_in_no_form_cleared,
    # fill_totp (ofs-57v.9).
    "tool-fill-totp": tool_fill_totp,
    "totp-single": totp_single,
    "totp-six-box": totp_six_box,
}
