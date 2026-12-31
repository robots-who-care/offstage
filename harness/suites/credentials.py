"""The credentials suite: sign_in (ofs-57v.8) and fill_totp (ofs-57v.9) through the real helper and app, on the run's
credential provider (harness/e2e/provider.py: the fixture provider unless --provider 1password).

Implemented: tool-sign-in, sign-in-match, sign-in-candidates, sign-in-origin-mismatch, sign-in-http-refused and
sign-in-no-form-cleared (ofs-57v.8). No case reaches no_matching_item: both fixture origins have logins, and no other
loopback origin reaches the fixture server; SignInTests (WebKitEngineTests) covers it with a fixture file of its own. fill_totp's cases (tool-fill-totp, totp-single, totp-six-box) come with ofs-57v.9.

The page is harness/fixtures/pages/sign-in.html on both fixture origins: 127.0.0.1, where the fixture provider has two
logins (login-a, login-b), and localhost, where it has one (totp). A submit posts the two values to the fixture server,
which names the creds.json item they match, and the page goes to sign-in.html?signed-in=<item>; so with the fixture
provider a case checks that the right item went in without any value passing through the case. The cases learn item ids
from sign_in's own replies, never from creds.json, so an attended `--provider 1password` run works with test logins saved
for http://127.0.0.1 (two) and http://localhost (one); there the signed-in item reads "other". With the fixture provider,
the cases also check that no fixture password is in any reply, the helper's trace or log, or the session's spill folder.
"""

import json
import os
import re
import sys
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


CASES = {
    "tool-sign-in": tool_sign_in,
    "sign-in-match": sign_in_match,
    "sign-in-candidates": sign_in_candidates,
    "sign-in-origin-mismatch": sign_in_origin_mismatch,
    "sign-in-http-refused": sign_in_http_refused,
    "sign-in-no-form-cleared": sign_in_no_form_cleared,
    # fill_totp (ofs-57v.9).
    "tool-fill-totp": None,
    "totp-single": None,
    "totp-six-box": None,
}
