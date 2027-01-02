"""The persistence suite: what survives a quit and a relaunch, and how sessions share or keep apart their logins (M6).

Implemented: cookie-quit (ofs-5mq.15), login-survives-relaunch (ofs-5mq.2), optout-leaves-no-trace (ofs-5mq.3),
stores-isolated, same-store-shared and reconnect-same-session (ofs-5mq.4), moved-folder-carry-over (ofs-bkw), and
close-keeps-login (ofs-3jg.12: the close tool ends the session's web content processes, and the next navigate is still signed
in on the same store).

stores-isolated, same-store-shared and reconnect-same-session put each session on a profile made for the run (`--profile
e2e-...-<tag>`, with saved logins, so the sessions share what a person's sessions share) and give its browser a dev store
made for the run (`--dev-store <new uuid>`, set before the first call), never a profile's store: the profiles get no entry
in profile-stores.json, which each case's cleanup checks through `--dev-forget-profile-store`, then it quits the app with
`--dev-quit` and deletes its dev stores. They drive the fixture's cookie login page through the page's own requests (sign
in, sign out, rotate, write script storage) in the page's world, so they work on any input route. They need a dev-signed
app and skip when the app is not.

- stores-isolated: two sessions on two profiles and two stores, at the same time, keep a login, a cookie of one name and a
  localStorage value of one key apart, and a sign-out in one leaves the other signed in.
- same-store-shared: spike 7's same-profile cases (two sessions on one store, one on another) under the sharing model, one
  store per profile: two sessions on one profile and store are told of each other and share a sign-in,
  script storage, 250 cookies written at the same moment, a sign-out and a token rotation at once; a session on another
  profile and store sees none of it and keeps its own login.
- reconnect-same-session: after the helper is restarted with the same session id (as /mcp reconnect does), `tabs` list
  gives the same tab ids, URLs, titles and current tab, and the page is still signed in, before and after a reload.

Concurrent act calls in sessions on different stores are the act suite's at `--parallel N` (harness/e2e/runner.py), which
runs its session-local cases in sessions of their own at once: `harness/e2e.zsh --suite act --parallel 3`.

login-survives-relaunch signs in on the fixture's cookie login page in a session on a profile made for the run
(`--profile e2e-login-<tag>`, with saved logins: the helper is started without OFFSTAGE_TEST_EPHEMERAL), quits the app with
`--dev-quit`, and checks that a new session on the same profile, in the relaunched app, is still signed in through the
30-day cookie and has the page's localStorage, that a session on another profile is signed out, and that a test session
on the same profile (OFFSTAGE_TEST_EPHEMERAL=1, as every other e2e helper is started) keeps nothing. Its cleanup removes
both profiles' entries from the app's profile-stores.json with `--dev-forget-profile-store`, quits the app, and deletes the
two stores, so the run leaves nothing behind; the store identifiers are never printed. It needs a dev-signed app and skips
when the app is not:

    harness/e2e.zsh --suite persistence --only login-survives-relaunch

optout-leaves-no-trace starts a session on a profile made for the run (`--profile e2e-optout-<tag>`, a helper with saved
logins, so the opt-out is what keeps them) whose first navigate passes `saved_logins: false`, signs in on the cookie login
page, and checks the reply and status (`saved_logins` false, `saved_logins_off` "agent"). It then ends that session with
`--dev-forget-profile-store`, whose answer must be that the profile has no store, quits the app with `--dev-quit`, and
checks that a new session on the same profile, keeping saved logins, in the relaunched app, is signed out and sees none of
the page's storage, and that `saved_logins: false` on that session, whose browser is open on the profile's store, is
refused without loading a page. Its cleanup forgets and deletes the one store the second session made, as
login-survives-relaunch does. It needs a dev-signed app and skips when the app is not:

    harness/e2e.zsh --suite persistence --only optout-leaves-no-trace

moved-folder-carry-over signs in on the cookie login page in a session whose project folder was made for the run (with
saved logins), ends it with `--dev-end-session`, renames the folder, and checks that the first session in the moved folder
is offered the old folder's logins: `status --json` lists the offer by the folder's last component, the app's notifications
list its one notification (kind `login_offer`, withheld during the run, titled with the old folder's last component, with
Carry Over, Not Now and Open Settings; `app.notifications.waits`), the status menu's row carries no offer (the offer left the
menu, ofs-507), the reply says only that an offer waits in Offstage's Settings, and no run path appears in any of them. It
answers Carry Over through `offstage-mcp --dev-login-offer carry <profile>` (the answer Settings and the notification use,
with no person span) and checks that the notification goes and that the session's browser, closed by the answer, reopens
signed in.
A second moved folder declined with Not Now stays signed out and is not offered again; a folder whose same-named old folder
still exists is offered nothing. Its cleanup forgets each run folder's store and deletes them after a quit. It needs a
dev-signed app and skips when the app is not:

    harness/e2e.zsh --suite persistence --only moved-folder-carry-over

cookie-quit plays every default variant of `COOKIE_QUIT_VARIANTS` (scripts/e2e/mcp_relay_scenarios.py, the same list
`scripts/test-mcp-relay.zsh cookie-quit` runs: all but the by-name-only ones): a persistent cookie is set on a fresh
store moments before the app is quit, and after launchd starts the app again a reader on the same store must get it back
from the fixture server. Each variant quits the app twice (the quit under test, then the cleanup's) and the app's own
counters restart at 0 with each process, so the case announces both quits with `ctx.app_will_quit` and the runner sums
the counters over the app's processes (harness/e2e/invariants.py, `CounterSegments`): the e2e invariants (no
activation, no window on a display, frontmost unchanged) hold across the whole case, restarts included. It needs a
dev-signed app (`--dev-store`, `--dev-end-session` and `--dev-quit` refuse otherwise) and skips when the app is not.

OFFSTAGE_COOKIE_QUIT_VARIANTS (comma-separated) picks variants, as for the scenario in test-mcp-relay.zsh; a variant
that is by name only (`sigterm`) runs only when named. It never runs the quit-reason scenario.

OFFSTAGE_SPI_DISABLE is read by this case alone. When set, the case sends it to the app that writes each variant's
cookie with `offstage-mcp --dev-spi-disable`, after the writer's store is set and before its page sets the cookie, and
records that it did (`measurements.spi_disable`). The app then runs with those symbols treated as missing until it is
quit; the app that reads the cookie back is a new process and is clean. The variable never reaches the app through its
environment (launchd starts the app, not this process). The red demonstration, which must fail because the flush is
gone:

    OFFSTAGE_SPI_DISABLE='-[WKHTTPCookieStore _flushCookiesToDiskWithCompletionHandler:]' \
        harness/e2e.zsh --suite persistence --only cookie-quit

The entry is the symbol's full identifier; the app refuses a name that matches no header symbol, which fails the case, so
a misspelling cannot pass vacuously.
"""

import json
import os
import re
import shutil
import subprocess
import sys
import threading
import time
import uuid
from pathlib import Path

# Facts of a variant's run that are worth keeping in the result, when the run produced them.
KEPT_FACTS = ("kept", "age_at_quit_s", "quit_log", "network_process_kept", "age_at_network_kill_s",
              "network_gone_after_s", "age_at_signal_s", "exit_after_signal_s", "sigterm_handled_ms",
              "store_deleted", "before_write")


def selected_variants(variants):
    """The variants to run: OFFSTAGE_COOKIE_QUIT_VARIANTS if set, else every one that is not by name only. Unknown
    names are returned too, so the case can fail on them."""
    named = [name.strip() for name in os.environ.get("OFFSTAGE_COOKIE_QUIT_VARIANTS", "").split(",") if name.strip()]
    return named or [name for name, spec in variants.items() if not spec.get("by_name_only")]


def spi_disable_names():
    """The entries of OFFSTAGE_SPI_DISABLE, or []."""
    return [name.strip() for name in os.environ.get("OFFSTAGE_SPI_DISABLE", "").split(",") if name.strip()]


def cookie_quit(ctx):
    """ofs-5mq.15: a cookie set just before a quit is there after the relaunch, in every default variant, with the e2e
    invariants held across both of each variant's quits. Fails, listing every failed check, when any variant loses the
    cookie or any check fails."""
    scenarios = ctx.scenarios
    variants = scenarios.COOKIE_QUIT_VARIANTS
    selected = selected_variants(variants)
    unknown = [name for name in selected if name not in variants]
    ctx.expect(not unknown, f"unknown cookie-quit variant(s) {unknown} (have: {', '.join(variants)})")
    names = spi_disable_names()
    before_write = (lambda _session: scenarios.dev_spi_disable(names)) if names else None
    ctx.record(variants_run=selected, spi_disable=names or None)
    failed, facts_by_variant, checks = [], {}, {}
    for variant in selected:
        results = []

        def report(name, passed, detail="", variant=variant, results=results):
            results.append((name, bool(passed), detail))

        facts = scenarios.cookie_quit_run(variant, report, before_quit=ctx.app_will_quit, before_write=before_write)
        if any("dev hooks are disabled" in str(detail) for _, passed, detail in results if not passed):
            ctx.skip("the app is not signed for development, so the store, unload and quit hooks are off")
        facts_by_variant[variant] = {key: facts[key] for key in KEPT_FACTS if key in facts}
        checks[variant] = {"passed": sum(1 for _, passed, _ in results if passed), "total": len(results)}
        failed += [f"{variant}: {name} ({str(detail)[:200]})" for name, passed, detail in results if not passed]
        ctx.record(facts=facts_by_variant, checks=checks)  # kept when a later variant crashes
    ctx.expect(not failed, f"{len(failed)} cookie-quit check(s) failed: " + "; ".join(failed))


# What a page on the fixture's cookie login (harness/fixtures/pages/cookie-login.html) reports about its session.
LOGIN_STATE_SCRIPT = """
const who = await (await fetch('/auth/whoami', {cache: 'no-store'})).json();
return {signedIn: who.signedIn, valid: who.valid, present: who.present, scriptCookie: document.cookie.includes('fx_js='),
        local: localStorage.getItem('fx_local'), tag: localStorage.getItem('fx_e2e_tag')};
"""

# Signs in as the page's form does, then writes the page's script storage (a 30-day script cookie, localStorage and
# IndexedDB) and a localStorage entry for this run.
SIGN_IN_SCRIPT = """
const response = await fetch('/auth/login', {method: 'POST', headers: {'Content-Type': 'application/json'},
  body: JSON.stringify({username: 'fixture-user', password: 'correct horse'})});
await writeScriptStorage();
localStorage.setItem('fx_e2e_tag', tag);
return {login: response.status, local: localStorage.getItem('fx_local')};
"""

# How long the writer's page stays loaded after its writes before the quit: localStorage and IndexedDB reach disk on
# WebKit's own schedule (the cookie has its own flush at the quit; cookie-quit tests that edge).
STORAGE_SETTLE_SECONDS = 3


def page_value(helper, script, **arguments):
    """A page-world value from evaluate's JSON body, or {"error": <reply text>} when the call failed."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from skeleton import ReadReply

    reply = ReadReply(helper.call("evaluate", {"script": script, "world": "page", **arguments}, timeout=60))
    if reply.is_error:
        return {"error": reply.text[:300]}
    try:
        return json.loads(reply.body)
    except ValueError:
        return {"error": f"not JSON: {reply.body[:300]!r}"}


def saved_logins(scenarios, session):
    """The app's `saved_logins` for a Claude session in `offstage-mcp status --json`, or "missing"."""
    report = scenarios.status_report(windows=False) or {}
    for entry in report.get("sessions", []):
        if entry.get("claude_session_id") == session:
            return entry.get("saved_logins", "missing")
    return "missing"


def login_survives_relaunch(ctx):
    """ofs-5mq.2: a sign-in on a profile with saved logins survives `--dev-quit` and a relaunch, for a new session on the
    same profile; another profile and a test session see none of it. Fails listing every failed check; leaves no store and
    no entry in profile-stores.json behind."""
    scenarios = ctx.scenarios
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from skeleton import ORIGIN, Reply, ensure_fixture_server

    ensure_fixture_server()
    tag = uuid.uuid4().hex[:10]
    profile, other = f"e2e-login-{tag}", f"e2e-login-other-{tag}"
    page = f"{ORIGIN}/cookie-login.html"
    helpers, failed, facts = [], [], {}

    def check(name, passed, detail=""):
        if not passed:
            failed.append(f"{name} ({str(detail)[:300]})")

    def start(name, persistent=True):
        helper = scenarios.Helper(persistent=persistent, arguments=("--profile", name))
        helpers.append(helper)
        ctx.expect(helper.handshake() is not None, "initialize was not answered")
        return helper

    def open_page(helper, label):
        reply = Reply(helper.call("navigate", {"url": page}, timeout=60))
        check(f"{label}: the cookie login page loaded", not reply.is_error, reply.text[:200])

    def stop_all():
        for helper in helpers:
            helper.stop()

    # A dev-signed app, and profiles with nothing saved yet: forgetting a fresh session's store answers forgot false.
    probe = start(profile)
    first = scenarios.dev_forget_profile_store(probe.session)
    probe.stop()
    if isinstance(first, dict) and "dev hooks are disabled" in first.get("error", ""):
        ctx.skip("the app is not signed for development, so the store and quit hooks are off")
    # The answer is never printed when it is a store identifier.
    ctx.expect(first is None, "the run's new profile already had saved logins" if isinstance(first, str)
               else f"--dev-forget-profile-store failed: {first}")

    try:
        writer = start(profile)
        open_page(writer, "writer")
        signed = page_value(writer, SIGN_IN_SCRIPT, arguments={"tag": tag})
        check("the writer signed in and wrote the page's storage", signed.get("login") == 200 and signed.get("local"), signed)
        state = page_value(writer, LOGIN_STATE_SCRIPT)
        check("the writer's page is signed in", state.get("signedIn") is True, state)
        check("the writer's session keeps saved logins (status saved_logins)", saved_logins(scenarios, writer.session) is True,
              saved_logins(scenarios, writer.session))
        time.sleep(STORAGE_SETTLE_SECONDS)

        stop_all()  # no helper of ours is attached at the quit, so none stands down and the next one starts the app
        app_pid = scenarios.app_pid_from_launchd()
        ctx.app_will_quit()
        answer, exited = scenarios.dev_quit_and_wait()
        check("--dev-quit was accepted", '"quitting":true' in answer.replace(" ", ""), answer)
        ctx.expect(exited, f"the app did not exit after --dev-quit: {answer}")

        reader = start(profile)  # launchd starts the app on demand
        new_pid = scenarios.app_pid_from_launchd()
        check("the app was started again under a new pid", new_pid is not None and new_pid != app_pid, f"{app_pid} -> {new_pid}")
        open_page(reader, "reader")
        after = page_value(reader, LOGIN_STATE_SCRIPT)
        facts["reader"] = {key: after.get(key) for key in ("signedIn", "valid", "present", "scriptCookie")}
        facts["session_cookie_after_relaunch"] = (after.get("present") or {}).get("fx_session")
        check("after the relaunch a new session on the same profile is signed in", after.get("signedIn") is True, after)
        check("its 30-day login cookie is the one the writer got", (after.get("valid") or {}).get("fx_persist") is True, after)
        check("the page's 30-day script cookie is there", after.get("scriptCookie") is True, after)
        check("the page's localStorage is there", after.get("local") == signed.get("local") and after.get("tag") == tag, after)
        check("the reader's session keeps saved logins", saved_logins(scenarios, reader.session) is True,
              saved_logins(scenarios, reader.session))

        stranger = start(other)
        open_page(stranger, "another profile")
        seen = page_value(stranger, LOGIN_STATE_SCRIPT)
        check("a session on another profile is signed out and sees no storage",
              seen.get("signedIn") is False and not seen.get("local") and not seen.get("tag") and not seen.get("scriptCookie"), seen)

        test = start(profile, persistent=False)
        open_page(test, "test session")
        forgotten = page_value(test, LOGIN_STATE_SCRIPT)
        check("a test session on the same profile (OFFSTAGE_TEST_EPHEMERAL=1) is signed out and sees no storage",
              forgotten.get("signedIn") is False and not forgotten.get("local") and not forgotten.get("tag"), forgotten)
        check("the test session keeps no saved logins (status saved_logins false)", saved_logins(scenarios, test.session) is False,
              saved_logins(scenarios, test.session))
    finally:
        stop_all()
        # Each profile's entry goes through a fresh session on it, which makes no browser; the app holds the stores until
        # it quits, so they are deleted after the quit.
        stores = []
        for name in (profile, other):
            cleaner = start(name)
            store = scenarios.dev_forget_profile_store(cleaner.session)
            cleaner.stop()
            if isinstance(store, dict):
                failed.append(f"the cleanup could not forget a profile's store ({store.get('error', '')[:200]})")
            elif store:
                stores.append(store)
        stop_all()
        ctx.app_will_quit()
        _, exited = scenarios.dev_quit_and_wait()
        if exited:
            for store in stores:
                scenarios.delete_store(store)
        facts["stores_made"] = len(stores)
        facts["stores_deleted"] = exited and not any(scenarios.store_folders(store) for store in stores)
        ctx.record(**facts)
        check("the run's stores were deleted after the cleanup's quit", facts["stores_deleted"], f"{len(stores)} store(s)")
    ctx.expect(not failed, f"{len(failed)} login-survives-relaunch check(s) failed: " + "; ".join(failed))


def session_status(scenarios, session):
    """The app's status entry for a Claude session in `offstage-mcp status --json`, or {}."""
    report = scenarios.status_report(windows=False) or {}
    return next((entry for entry in report.get("sessions", []) if entry.get("claude_session_id") == session), {})


def optout_leaves_no_trace(ctx):
    """ofs-5mq.3: a session that passed `saved_logins: false` on its first navigate signs in, and after it ends and the app
    is quit and relaunched, a new session on the same profile is signed out and sees none of its storage; the profile never
    got a store from it, and the opt-out is refused once a browser is open on the profile's store. Fails listing every
    failed check; leaves no store and no entry in profile-stores.json behind."""
    scenarios = ctx.scenarios
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from skeleton import ORIGIN, Reply, ensure_fixture_server

    ensure_fixture_server()
    tag = uuid.uuid4().hex[:10]
    profile = f"e2e-optout-{tag}"
    page = f"{ORIGIN}/cookie-login.html"
    helpers, failed, facts = [], [], {}

    def check(name, passed, detail=""):
        if not passed:
            failed.append(f"{name} ({str(detail)[:300]})")

    def start():
        helper = scenarios.Helper(persistent=True, arguments=("--profile", profile))
        helpers.append(helper)
        ctx.expect(helper.handshake() is not None, "initialize was not answered")
        return helper

    def stop_all():
        for helper in helpers:
            helper.stop()

    # A dev-signed app, and a profile with nothing saved yet: forgetting a fresh session's store answers forgot false.
    probe = start()
    first = scenarios.dev_forget_profile_store(probe.session)
    probe.stop()
    if isinstance(first, dict) and "dev hooks are disabled" in first.get("error", ""):
        ctx.skip("the app is not signed for development, so the store and quit hooks are off")
    # The answer is never printed when it is a store identifier.
    ctx.expect(first is None, "the run's new profile already had saved logins" if isinstance(first, str)
               else f"--dev-forget-profile-store failed: {first}")

    try:
        writer = start()
        opened = Reply(writer.call("navigate", {"url": page, "saved_logins": False}, timeout=60))
        check("the opted-out session's first navigate loaded the page", not opened.is_error, opened.text[:300])
        check("its reply says the session keeps no saved logins", "This session keeps no saved logins" in opened.text, opened.text[:300])
        signed = page_value(writer, SIGN_IN_SCRIPT, arguments={"tag": tag})
        check("the opted-out session signed in and wrote the page's storage", signed.get("login") == 200 and signed.get("local"), signed)
        state = page_value(writer, LOGIN_STATE_SCRIPT)
        check("the opted-out session's page is signed in", state.get("signedIn") is True, state)
        status = session_status(scenarios, writer.session)
        facts["writer_status"] = {key: status.get(key) for key in ("saved_logins", "saved_logins_off")}
        check("status says it keeps no saved logins because the agent asked (saved_logins false, saved_logins_off agent)",
              status.get("saved_logins") is False and status.get("saved_logins_off") == "agent", facts["writer_status"])
        again = Reply(writer.call("navigate", {"saved_logins": False}, timeout=60))
        check("asking again answers that it already keeps none", not again.is_error and "already keeps no saved logins" in again.text,
              again.text[:300])
        time.sleep(STORAGE_SETTLE_SECONDS)  # as long as login-survives-relaunch gives storage to reach disk

        # Ends the opted-out session as close does; the profile has no store to forget, since none was made for it.
        made = scenarios.dev_forget_profile_store(writer.session)
        check("the opted-out session made no store for its profile", made is None,
              "a store was made" if isinstance(made, str) else made)
        stop_all()  # no helper of ours is attached at the quit, so none stands down and the next one starts the app
        app_pid = scenarios.app_pid_from_launchd()
        ctx.app_will_quit()
        answer, exited = scenarios.dev_quit_and_wait()
        check("--dev-quit was accepted", '"quitting":true' in answer.replace(" ", ""), answer)
        ctx.expect(exited, f"the app did not exit after --dev-quit: {answer}")

        reader = start()  # launchd starts the app on demand; this session keeps saved logins
        new_pid = scenarios.app_pid_from_launchd()
        check("the app was started again under a new pid", new_pid is not None and new_pid != app_pid, f"{app_pid} -> {new_pid}")
        loaded = Reply(reader.call("navigate", {"url": page}, timeout=60))
        check("the new session loaded the cookie login page", not loaded.is_error, loaded.text[:200])
        after = page_value(reader, LOGIN_STATE_SCRIPT)
        facts["reader"] = {key: after.get(key) for key in ("signedIn", "present", "scriptCookie")}
        check("after the relaunch a new session on the same profile is signed out",
              after.get("signedIn") is False and not any((after.get("present") or {}).values()), after)
        check("it sees none of the opted-out session's page storage",
              not after.get("scriptCookie") and not after.get("local") and not after.get("tag"), after)
        check("the new session keeps saved logins", saved_logins(scenarios, reader.session) is True,
              saved_logins(scenarios, reader.session))
        late = Reply(reader.call("navigate", {"url": f"{page}?late=1", "saved_logins": False}, timeout=60))
        check("saved_logins false once the browser is open on the profile's store is refused",
              late.is_error and "already open on the saved logins" in late.text, late.text[:300])
        where = page_value(reader, "return {href: location.href};")
        check("the refused call loaded no page", "late=1" not in str(where.get("href", where)), where)
    finally:
        stop_all()
        # The second session's browser made the profile's store; a fresh session forgets it, and it is deleted after the
        # quit, as the app holds it until then.
        stores = []
        cleaner = start()
        store = scenarios.dev_forget_profile_store(cleaner.session)
        cleaner.stop()
        if isinstance(store, dict):
            failed.append(f"the cleanup could not forget the profile's store ({store.get('error', '')[:200]})")
        elif store:
            stores.append(store)
        stop_all()
        ctx.app_will_quit()
        _, exited = scenarios.dev_quit_and_wait()
        if exited:
            for store in stores:
                scenarios.delete_store(store)
        facts["stores_made"] = len(stores)
        facts["stores_deleted"] = exited and not any(scenarios.store_folders(store) for store in stores)
        ctx.record(**facts)
        check("the run's store was deleted after the cleanup's quit", facts["stores_deleted"], f"{len(stores)} store(s)")
    ctx.expect(not failed, f"{len(failed)} optout-leaves-no-trace check(s) failed: " + "; ".join(failed))


# MARK: - Concurrent sessions, isolation and reconnect (ofs-5mq.4)

# What the cookie login page and the fixture server say about a session's login and the page's storage, read in the
# page's world: the login (with the generation a rotation raises), which login cookies were sent and which the server
# accepted, the page's script cookie, localStorage and IndexedDB values, and the run's own tag and cookie.
SESSION_STATE_SCRIPT = """
const who = await (await fetch('/auth/whoami', {cache: 'no-store'})).json();
const stored = await new Promise(resolve => {
  const open = indexedDB.open('fx', 1);
  open.onupgradeneeded = () => open.result.createObjectStore('kv');
  open.onerror = () => resolve('open failed');
  open.onsuccess = () => {
    const db = open.result;
    try {
      const get = db.transaction('kv').objectStore('kv').get('stamp');
      get.onsuccess = () => { db.close(); resolve(get.result ?? null); };
      get.onerror = () => { db.close(); resolve('read failed'); };
    } catch (error) { db.close(); resolve(String(error)); }
  };
});
const cookies = Object.fromEntries(document.cookie.split('; ').filter(Boolean)
  .map(pair => [pair.split('=')[0], pair.slice(pair.indexOf('=') + 1)]));
return {signedIn: who.signedIn, generation: who.generation ?? null, valid: who.valid, present: who.present,
        scriptCookie: 'fx_js' in cookies, runCookie: cookies.fx_e2e_run ?? null, local: localStorage.getItem('fx_local'),
        tag: localStorage.getItem('fx_e2e_tag'), indexedDB: stored};
"""

# The page's own requests, as its buttons send them (harness/fixtures/pages/cookie-login.html).
SIGN_IN_ONLY_SCRIPT = """
const response = await fetch('/auth/login', {method: 'POST', headers: {'Content-Type': 'application/json'},
  body: JSON.stringify({username: 'fixture-user', password: 'correct horse'})});
return {status: response.status, generation: (await response.json()).generation ?? null};
"""
SIGN_OUT_SCRIPT = """
const response = await fetch('/auth/logout', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: '{}'});
return {status: response.status};
"""
ROTATE_SCRIPT = """
const response = await fetch('/auth/rotate', {method: 'POST', headers: {'Content-Type': 'application/json'}, body: '{}'});
return {status: response.status, generation: (await response.json()).generation ?? null};
"""
# The page's "Write script storage": one stamp in a 30-day script cookie, localStorage and IndexedDB.
WRITE_STORAGE_SCRIPT = """
await writeScriptStorage();
return {local: localStorage.getItem('fx_local')};
"""
# The run's own marks, under one localStorage key and one cookie name (set by the server, 30 days) in every session.
MARK_SCRIPT = """
localStorage.setItem('fx_e2e_tag', tag);
const response = await fetch(`/api/set-cookie?name=fx_e2e_run&value=${encodeURIComponent(tag)}&max_age=2592000`);
return {status: response.status, tag: localStorage.getItem('fx_e2e_tag')};
"""
# Spike 7's concurrent writes: 100 script cookies and 25 cookies set by the server, named after `tag`.
CONCURRENT_WRITES_SCRIPT = """
for (let i = 0; i < 100; i++) document.cookie = `${tag}_${i}=${i}; Path=/; Max-Age=3600; SameSite=Lax`;
const answers = await Promise.all(Array.from({length: 25}, (_, i) => fetch(`/api/set-cookie?name=${tag}_h${i}&value=${i}`)));
return {tag, failed: answers.filter(answer => !answer.ok).length};
"""
# How many of each tag's script cookies and server cookies the page sees.
COUNT_TAGGED_SCRIPT = """
const names = document.cookie.split('; ').map(pair => pair.split('=')[0]);
const counts = {};
for (const tag of tags) {
  const own = names.filter(name => name.startsWith(tag + '_'));
  counts[tag] = {script: own.filter(name => /^[0-9]+$/.test(name.slice(tag.length + 1))).length,
                 server: own.filter(name => /^h[0-9]+$/.test(name.slice(tag.length + 1))).length};
}
return counts;
"""
WRITES_PER_TAG = {"script": 100, "server": 25}

# A tab's first line in a `tabs` list reply (TabsTool.line): its id, then "(current)" or "(opened by <id>)".
TAB_HEADING = re.compile(r"^(?P<id>[0-9A-Za-z][0-9A-Za-z-]*)(?: \((?P<flags>[^()]*)\))?$")
OPENED_TAB = re.compile(r"^(?P<id>\S+): opened this tab and made it current")


def checker(failed):
    """A check(name, passed, detail) that adds each failed check, with its detail, to `failed`."""
    def check(name, passed, detail=""):
        if not passed:
            failed.append(f"{name} ({str(detail)[:300]})")
        return bool(passed)
    return check


def new_store():
    """A new identifier for a dev store made for this run, deleted after the app quits (`remove_run_state`)."""
    return str(uuid.uuid4()).upper()


def start_on_dev_store(ctx, profile, store):
    """A helper on the run-made profile `profile`, with saved logins (no OFFSTAGE_TEST_EPHEMERAL), whose browser opens the
    dev store `store` when the first call makes it (`--dev-store`), in place of the profile's own: the profile gets no
    entry in profile-stores.json and nothing of the person's is opened. The store is set before any call. Skips the case
    when the app is not dev-signed; fails it when the app refused the store."""
    helper = ctx.helper(persistent=True, arguments=("--profile", profile))
    answer = ctx.scenarios.dev_session_hook(helper.session, "--dev-store", store)
    if "dev hooks are disabled" in str(answer.get("error", "")):
        ctx.skip("the app is not signed for development, so the store and quit hooks are off")
    ctx.expect(str(answer.get("store", "")).upper() == store.upper(),
               f"--dev-store was refused: {str(answer.get('error', answer))[:200]}")
    return helper


def remove_run_state(ctx, stores, profiles, failed, facts):
    """Leaves nothing of the run behind: stops the case's helpers, checks through a fresh session on each run-made profile
    that none got an entry in profile-stores.json (forgetting it, and adding it to `failed`, if one did), quits the app,
    which holds every store it opened until then, and deletes the run's dev stores. Puts the counts in `facts` (never an
    identifier) and each problem in `failed`."""
    scenarios = ctx.scenarios
    for helper in ctx.helpers:
        helper.stop()
    doomed = list(stores)
    for name in profiles:
        try:
            cleaner = ctx.helper(persistent=True, arguments=("--profile", name))
        except AssertionError as error:  # the context's failure: the quit and the deletion must still run
            failed.append(f"the cleanup could not start a session on profile {name} ({str(error)[:200]})")
            continue
        made = scenarios.dev_forget_profile_store(cleaner.session)
        cleaner.stop()
        if isinstance(made, dict):
            failed.append(f"the cleanup could not check profile {name} for a store ({str(made.get('error', ''))[:200]})")
        elif made:
            failed.append(f"profile {name} got a store of its own: a browser opened on it without its dev store")
            doomed.append(made)
    ctx.app_will_quit()
    _, exited = scenarios.dev_quit_and_wait()
    if exited:
        for store in doomed:
            scenarios.delete_store(store)
    left = [store for store in doomed if scenarios.store_folders(store)] if exited else doomed
    facts["stores_made"] = len(doomed)
    facts["stores_deleted"] = not left
    if not exited:
        failed.append("the app did not exit after --dev-quit, so the run's stores could not be deleted")
    elif left:
        failed.append(f"{len(left)} of the run's {len(doomed)} store(s) could not be deleted")


def run_together(*calls):
    """Runs each call on a thread of its own, all released at once, and returns their results in order. A call that
    raised gives {"error": "<type>: <message>"} instead, so one failure cannot hide the others."""
    results = [None] * len(calls)
    gate = threading.Barrier(len(calls))

    def run(index, call):
        try:
            gate.wait(timeout=10)
            results[index] = call()
        except Exception as error:  # noqa: BLE001 - reported as the call's result
            results[index] = {"error": f"{type(error).__name__}: {error}"}

    threads = [threading.Thread(target=run, args=(index, call), daemon=True) for index, call in enumerate(calls)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    return results


def wait_for(read, accept, timeout=3.0, interval=0.1):
    """Calls `read()` until `accept(value)` holds or `timeout` seconds have passed. Returns (the last value, the seconds it
    took to be accepted, or None when it never was)."""
    started = time.monotonic()
    while True:
        value = read()
        if accept(value):
            return value, round(time.monotonic() - started, 2)
        if time.monotonic() - started >= timeout:
            return value, None
        time.sleep(interval)


def signed_in(state, generation=None):
    """Whether a SESSION_STATE_SCRIPT reading is signed in with both login cookies accepted (the session-only one and the
    30-day one), at `generation` when it is given."""
    valid = state.get("valid") or {}
    return (state.get("signedIn") is True and valid.get("fx_session") is True and valid.get("fx_persist") is True
            and (generation is None or state.get("generation") == generation))


def signed_out(state):
    """Whether a reading is signed out with neither login cookie sent."""
    present = state.get("present")
    return state.get("signedIn") is False and isinstance(present, dict) and not any(present.values())


def page_storage(state):
    """The page storage a reading saw: the script cookie, the localStorage value and the IndexedDB value."""
    return {key: state.get(key) for key in ("scriptCookie", "local", "indexedDB")}


def sees_no_storage(state):
    """Whether a reading saw none of the page's storage and none of the run's marks."""
    return (state.get("scriptCookie") is False and state.get("local") is None and state.get("indexedDB") is None
            and state.get("tag") is None and state.get("runCookie") is None)


def sharing_notice(text):
    """Offstage's sharing notice in a reply (ofs-5mq.17): its `profile: ` line before the untrusted block, or None."""
    head = text.split("<untrusted-page-content>", 1)[0]
    return next((line for line in head.splitlines() if line.startswith("profile: ") and "saved logins" in line), None)


def tab_listing(text):
    """The tabs of a `tabs` list reply, oldest first: each tab's id, whether it is current, the tab that opened it, and
    its url and title as listed."""
    lines = text.splitlines()
    entries = []
    for index, line in enumerate(lines):
        match = TAB_HEADING.match(line)
        if not match or index + 1 >= len(lines) or not lines[index + 1].startswith("  url: "):
            continue
        flags = [flag.strip() for flag in (match.group("flags") or "").split(",") if flag.strip()]
        title_line = lines[index + 2] if index + 2 < len(lines) else ""
        entries.append({"id": match.group("id"), "current": "current" in flags,
                        "opened_by": next((flag[len("opened by "):] for flag in flags if flag.startswith("opened by ")), None),
                        "url": lines[index + 1][len("  url: "):],
                        "title": title_line[len("  title: "):] if title_line.startswith("  title: ") else None})
    return entries


def end_like_reconnect(helper, timeout=5):
    """Ends a helper as Claude Code's /mcp reconnect does: its stdin closes and it exits on the end of input. Kills it when
    it is still running after `timeout` seconds. Returns True when it exited by itself."""
    try:
        helper.process.stdin.close()
    except OSError:
        pass
    try:
        helper.process.wait(timeout=timeout)
        return True
    except subprocess.TimeoutExpired:
        helper.stop()
        return False


def login_page(origin):
    return f"{origin}/cookie-login.html"


def stores_isolated(ctx):
    """ofs-5mq.4: two sessions on two profiles made for the run, each on a dev store of its own, work at the same time and
    keep a login, a cookie of one name and a localStorage value of one key apart: A signs in, writes the page's storage
    and marks its store while B marks its own; B is signed out and sees only its own values, A only its own. Then B signs
    in while A signs out: A is signed out and B stays signed in. Neither is told of the other. Fails listing every failed
    check; leaves no store behind."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from skeleton import ORIGIN, Reply, ensure_fixture_server

    ensure_fixture_server()
    scenarios = ctx.scenarios
    tag = uuid.uuid4().hex[:10]
    profiles = [f"e2e-iso-a-{tag}", f"e2e-iso-b-{tag}"]
    stores = [new_store(), new_store()]
    failed, facts = [], {}
    check = checker(failed)
    marks = {"A": f"a-{tag}", "B": f"b-{tag}"}

    a = start_on_dev_store(ctx, profiles[0], stores[0])  # skips here, before any browser, when the app is not dev-signed
    try:
        b = start_on_dev_store(ctx, profiles[1], stores[1])
        sessions = {"A": a, "B": b}
        for label, helper in sessions.items():
            opened = Reply(helper.call("navigate", {"url": login_page(ORIGIN)}, timeout=60))
            check(f"{label}: the cookie login page loaded", not opened.is_error, opened.text[:200])
            check(f"{label}: no sharing notice, since the other session is on another profile",
                  sharing_notice(opened.text) is None, sharing_notice(opened.text))

        def a_writes():
            return (page_value(a, SIGN_IN_ONLY_SCRIPT), page_value(a, WRITE_STORAGE_SCRIPT),
                    page_value(a, MARK_SCRIPT, arguments={"tag": marks["A"]}))

        first, marked_b = run_together(a_writes, lambda: page_value(b, MARK_SCRIPT, arguments={"tag": marks["B"]}))
        signed, written, marked_a = first if isinstance(first, tuple) else (first, first, first)
        check("A signed in, wrote the page's storage and marked its store",
              signed.get("status") == 200 and written.get("local") and marked_a.get("status") == 200, [signed, written, marked_a])
        check("B marked its store at the same time", marked_b.get("status") == 200, marked_b)
        state = {label: page_value(helper, SESSION_STATE_SCRIPT) for label, helper in sessions.items()}
        facts["first"] = state
        check("A is signed in", signed_in(state["A"]), state["A"])
        check("A sees its own script cookie, localStorage and IndexedDB values, tag and cookie",
              page_storage(state["A"]) == {"scriptCookie": True, "local": written.get("local"), "indexedDB": written.get("local")}
              and state["A"].get("tag") == marks["A"] and state["A"].get("runCookie") == marks["A"], state["A"])
        check("B is signed out: A's login cookies never reached B's store", signed_out(state["B"]), state["B"])
        check("B sees none of A's page storage",
              page_storage(state["B"]) == {"scriptCookie": False, "local": None, "indexedDB": None}, state["B"])
        check("B keeps its own value under the same localStorage key and cookie name",
              state["B"].get("tag") == marks["B"] and state["B"].get("runCookie") == marks["B"], state["B"])

        signed_b, signed_out_a = run_together(lambda: page_value(b, SIGN_IN_ONLY_SCRIPT), lambda: page_value(a, SIGN_OUT_SCRIPT))
        check("B signed in while A signed out", signed_b.get("status") == 200 and signed_out_a.get("status") == 200,
              [signed_b, signed_out_a])
        state = {label: page_value(helper, SESSION_STATE_SCRIPT) for label, helper in sessions.items()}
        facts["second"] = state
        check("A is signed out", signed_out(state["A"]), state["A"])
        check("B is signed in: A's sign-out did not reach it", signed_in(state["B"]), state["B"])
        check("each still has only its own tag and cookie",
              all(state[label].get("tag") == mark and state[label].get("runCookie") == mark for label, mark in marks.items()), state)

        for label, helper in sessions.items():
            entry = session_status(scenarios, helper.session)
            facts[f"status_{label}"] = {key: entry.get(key) for key in ("profile", "saved_logins", "profile_peers")}
            check(f"{label}: status shows its own profile, saved logins and no other session on it",
                  entry.get("profile") == profiles[0 if label == "A" else 1] and entry.get("saved_logins") is True
                  and not entry.get("profile_peers"), facts[f"status_{label}"])
    finally:
        remove_run_state(ctx, stores, profiles, failed, facts)
        ctx.record(**facts)
    ctx.expect(not failed, f"{len(failed)} stores-isolated check(s) failed: " + "; ".join(failed))


def same_store_shared(ctx):
    """ofs-5mq.4: spike 7's same-profile cases under the sharing model (every session on a profile uses the profile's one
    store, so they share one live cookie jar and site storage, and each is told who else is on it). A1 and A2 are on one
    profile made for the run and one dev store; B1 is on another profile and store. A1 and A2 are each named in the
    other's first reply and in `tabs` list; B1 is told of no one. A1 signs in: A2 is signed in at once, B1 is not. A1
    writes the page's script cookie, localStorage and IndexedDB values: A2 sees them without a reload, B1 sees none. A1 and
    A2 each write 100 script cookies and 25 server cookies at the same moment: both see all 250, B1 none. A1 signs out:
    A2 is signed out at once. A1 and B1 sign in and A1 rotates its session id: A2 follows to generation 2, B1 keeps its
    own login at generation 1. A1 signs out again: A2 is signed out, B1 stays signed in. Fails listing every failed check;
    leaves no store behind."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from skeleton import ORIGIN, Reply, ensure_fixture_server

    ensure_fixture_server()
    scenarios = ctx.scenarios
    tag = uuid.uuid4().hex[:10]
    shared, other = f"e2e-shared-{tag}", f"e2e-shared-other-{tag}"
    stores = [new_store(), new_store()]
    failed, facts = [], {}
    check = checker(failed)

    a1 = start_on_dev_store(ctx, shared, stores[0])  # skips here, before any browser, when the app is not dev-signed
    try:
        a2 = start_on_dev_store(ctx, shared, stores[0])
        b1 = start_on_dev_store(ctx, other, stores[1])
        sessions = {"A1": a1, "A2": a2, "B1": b1}

        def read(helper):
            return page_value(helper, SESSION_STATE_SCRIPT)

        opened = {label: Reply(helper.call("navigate", {"url": login_page(ORIGIN)}, timeout=60)) for label, helper in sessions.items()}
        for label, reply in opened.items():
            check(f"{label}: the cookie login page loaded", not reply.is_error, reply.text[:200])
        notices = {label: sharing_notice(reply.text) for label, reply in opened.items()}
        facts["notices"] = {label: notice is not None for label, notice in notices.items()}
        check("A1's first reply says A2 shares its profile's saved logins",
              notices["A1"] is not None and "Another session shares" in notices["A1"] and a2.session in notices["A1"], notices["A1"])
        check("A2's first reply says A1 shares them", notices["A2"] is not None and a1.session in notices["A2"], notices["A2"])
        check("B1, alone on its profile, is told of no one", notices["B1"] is None, notices["B1"])
        listing = Reply(a1.call("tabs", {"action": "list"}, timeout=60))
        check("A1's tabs list names A2 as on its profile", f"Other sessions on this profile: {a2.session}." in listing.outcome,
              listing.outcome)
        expected_peers = {"A1": [a2.session], "A2": [a1.session], "B1": None}
        for label, helper in sessions.items():
            entry = session_status(scenarios, helper.session)
            check(f"{label}: status shows its profile, saved logins and the sessions sharing them",
                  entry.get("profile") == (other if label == "B1" else shared) and entry.get("saved_logins") is True
                  and entry.get("profile_peers") == expected_peers[label],
                  {key: entry.get(key) for key in ("profile", "saved_logins", "profile_peers")})
        start = {label: read(helper) for label, helper in sessions.items()}
        check("every session starts signed out with no page storage (fresh stores)",
              all(signed_out(state) and sees_no_storage(state) for state in start.values()), start)

        # A1 signs in.
        signed = page_value(a1, SIGN_IN_ONLY_SCRIPT)
        check("A1 signed in", signed.get("status") == 200, signed)
        state, seconds = wait_for(lambda: read(a2), signed_in)
        facts["a2_signed_in_after_s"] = seconds
        check("A2, on the same store, is signed in at once with both of A1's login cookies", seconds is not None, state)
        check("B1, on another store, is still signed out", signed_out(read(b1)), read(b1))

        # A1 writes the page's script storage and the run's marks.
        written = page_value(a1, WRITE_STORAGE_SCRIPT)
        marked = page_value(a1, MARK_SCRIPT, arguments={"tag": tag})
        check("A1 wrote the page's storage and the run's marks", written.get("local") and marked.get("status") == 200, [written, marked])
        expected = {"scriptCookie": True, "local": written.get("local"), "indexedDB": written.get("local")}
        state, seconds = wait_for(lambda: read(a2), lambda value: page_storage(value) == expected and value.get("tag") == tag
                                  and value.get("runCookie") == tag)
        facts["a2_storage_after_s"] = seconds
        check("A2 sees A1's script cookie, localStorage and IndexedDB values and marks without a reload", seconds is not None, state)
        check("B1 sees none of them", sees_no_storage(read(b1)), read(b1))

        # A1 and A2 write at the same moment.
        tags = {"A1": f"c{tag}x", "A2": f"c{tag}y"}
        writes = run_together(lambda: page_value(a1, CONCURRENT_WRITES_SCRIPT, arguments={"tag": tags["A1"]}),
                              lambda: page_value(a2, CONCURRENT_WRITES_SCRIPT, arguments={"tag": tags["A2"]}))
        check("A1 and A2 each wrote 125 cookies at the same moment", all(write.get("failed") == 0 for write in writes), writes)
        complete = {value: WRITES_PER_TAG for value in tags.values()}
        counts = {}
        for label, helper in sessions.items():
            counts[label], seconds = wait_for(
                lambda helper=helper: page_value(helper, COUNT_TAGGED_SCRIPT, arguments={"tags": list(tags.values())}),
                lambda value, label=label: label == "B1" or value == complete)
            facts[f"{label.lower()}_all_cookies_after_s"] = seconds
        facts["concurrent_writes"] = counts
        check("A1 and A2 each see all 250 cookies, both writers' (nothing lost)",
              all(counts[label] == complete for label in ("A1", "A2")), counts)
        check("B1 sees none of them", counts["B1"] == {value: {"script": 0, "server": 0} for value in tags.values()}, counts["B1"])

        # A1 signs out while A2 is active.
        check("A1 signed out", page_value(a1, SIGN_OUT_SCRIPT).get("status") == 200)
        check("A1 is signed out", signed_out(read(a1)), read(a1))
        state, seconds = wait_for(lambda: read(a2), signed_out)
        facts["a2_signed_out_after_s"] = seconds
        check("A2 is signed out at once: neither login cookie is sent any more", seconds is not None, state)
        check("B1 is unaffected (still signed out, never signed in)", signed_out(read(b1)), read(b1))

        # A1 and B1 sign in, then A1 rotates its session id.
        again = [page_value(a1, SIGN_IN_ONLY_SCRIPT), page_value(b1, SIGN_IN_ONLY_SCRIPT)]
        check("A1 and B1 signed in", all(answer.get("status") == 200 for answer in again), again)
        rotated = page_value(a1, ROTATE_SCRIPT)
        check("A1 rotated its session id to generation 2", rotated.get("status") == 200 and rotated.get("generation") == 2, rotated)
        check("A1 is signed in at generation 2", signed_in(read(a1), 2), read(a1))
        state, seconds = wait_for(lambda: read(a2), lambda value: signed_in(value, 2))
        facts["a2_rotated_after_s"] = seconds
        check("A2 follows the rotation: signed in at generation 2 with the new id", seconds is not None, state)
        check("B1 keeps its own login at generation 1", signed_in(read(b1), 1), read(b1))

        # A1 signs out again.
        check("A1 signed out again", page_value(a1, SIGN_OUT_SCRIPT).get("status") == 200)
        state, seconds = wait_for(lambda: read(a2), signed_out)
        check("A2 is signed out again", seconds is not None, state)
        check("B1 stays signed in at generation 1", signed_in(read(b1), 1), read(b1))
    finally:
        remove_run_state(ctx, stores, [shared, other], failed, facts)
        ctx.record(**facts)
    ctx.expect(not failed, f"{len(failed)} same-store-shared check(s) failed: " + "; ".join(failed))


def reconnect_same_session(ctx):
    """ofs-5mq.4: after a reconnect (Claude Code's /mcp reconnect: the helper's stdin closes, and a new helper starts with
    the same session id and arguments), `tabs` list gives the same tab ids, URLs, titles and current tab, the session keeps
    its engine session and name, and the page is still signed in to the fixture login, session-only cookie included, before
    and after a reload. The session is on a profile made for the run, on a dev store, with two tabs: the login page (made
    current again) and a second page. Fails listing every failed check; leaves no store behind."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from skeleton import ORIGIN, Reply, ensure_fixture_server, tab_ids

    ensure_fixture_server()
    scenarios = ctx.scenarios
    tag = uuid.uuid4().hex[:10]
    profile, store, name = f"e2e-reconnect-{tag}", new_store(), f"e2e reconnect {tag}"
    failed, facts = [], {}
    check = checker(failed)

    first = start_on_dev_store(ctx, profile, store)  # skips here, before any browser, when the app is not dev-signed
    try:
        opened = Reply(first.call("navigate", {"url": login_page(ORIGIN), "session_name": name}, timeout=60))
        check("the cookie login page loaded and the session was named", not opened.is_error and name in opened.outcome,
              opened.text[:300])
        login_tab = next((entry["id"] for entry in tab_listing(Reply(first.call("tabs", {"action": "list"}, timeout=60)).text)), None)
        ctx.expect(login_tab is not None, "tabs list shows no tab after the first navigate")
        signed = page_value(first, SIGN_IN_ONLY_SCRIPT)
        written = page_value(first, WRITE_STORAGE_SCRIPT)
        marked = page_value(first, MARK_SCRIPT, arguments={"tag": tag})
        check("the session signed in, wrote the page's storage and marked its store",
              signed.get("status") == 200 and written.get("local") and marked.get("status") == 200, [signed, written, marked])
        second_page = f"{ORIGIN}/nav-target.html?reconnect={tag}"
        added = Reply(first.call("tabs", {"action": "new", "url": second_page}, timeout=60))
        match = OPENED_TAB.match(added.outcome)
        check("a second tab opened on another page", not added.is_error and match is not None and added.url == second_page,
              added.text[:300])
        selected = Reply(first.call("tabs", {"action": "select", "tab": login_tab}, timeout=60))
        check("the login tab is current again", not selected.is_error, selected.text[:200])
        before = tab_listing(Reply(first.call("tabs", {"action": "list"}, timeout=60)).text)
        check("tabs list shows the two tabs, the login tab current",
              [entry["id"] for entry in before] == [login_tab, match.group("id") if match else None]
              and [entry["current"] for entry in before] == [True, False], before)
        state = page_value(first, SESSION_STATE_SCRIPT, tab=login_tab)
        check("the login tab is signed in before the reconnect", signed_in(state), state)
        record = scenarios.session_record(scenarios.app_status(), first.session) or {}

        exited = end_like_reconnect(first)
        check("the helper exited when its stdin closed", exited)
        detached, seconds = wait_for(lambda: (scenarios.session_record(scenarios.app_status(), first.session) or {}).get("state"),
                                     lambda value: value == "detached", timeout=10, interval=0.2)
        facts["detached_after_s"] = seconds
        check("the app recorded a detach and kept the session", detached == "detached", detached)

        second = ctx.helper(session=first.session, persistent=True, arguments=("--profile", profile))
        listing = Reply(second.call("tabs", {"action": "list"}, timeout=60))
        after = tab_listing(listing.text)
        facts["tabs"] = len(after)
        check("the reconnected session's first reply closes no browser", not listing.is_error and "closed this session's browser" not in listing.text,
              listing.text[:300])
        check("tabs list gives the same tab ids, URLs, titles and current tab after the reconnect",
              after == before and len(after) == 2, {"before": before, "after": after})
        check("tabs list still gives the session's name", f'Session name: "{name}".' in listing.outcome, listing.outcome)
        check("the second tab is on its page", (after[1]["url"] if len(after) > 1 else None) == second_page, after)
        again = scenarios.session_record(scenarios.app_status(), first.session) or {}
        check("the app reattached the same session: same engine session and tab ids, attached twice",
              again.get("state") == "attached" and again.get("attachCount") == 2 and again.get("engineSessionID")
              and again.get("engineSessionID") == record.get("engineSessionID") and tab_ids(again) == tab_ids(record),
              {key: again.get(key) for key in ("state", "attachCount")})
        state = page_value(second, SESSION_STATE_SCRIPT, tab=login_tab)
        facts["after_reconnect"] = state
        check("still signed in after the reconnect, session-only cookie included", signed_in(state), state)
        check("the page's storage and the run's marks are still there",
              page_storage(state) == {"scriptCookie": True, "local": written.get("local"), "indexedDB": written.get("local")}
              and state.get("tag") == tag and state.get("runCookie") == tag, state)
        reloaded = Reply(second.call("navigate", {"action": "reload", "tab": login_tab}, timeout=60))
        check("the login tab reloaded", not reloaded.is_error and reloaded.url == login_page(ORIGIN), reloaded.text[:200])
        state = page_value(second, SESSION_STATE_SCRIPT, tab=login_tab)
        check("still signed in after a reload", signed_in(state), state)
        entry = session_status(scenarios, second.session)
        check("status shows the same profile, with saved logins",
              entry.get("profile") == profile and entry.get("saved_logins") is True,
              {key: entry.get(key) for key in ("profile", "saved_logins")})
    finally:
        remove_run_state(ctx, [store], [profile], failed, facts)
        ctx.record(**facts)
    ctx.expect(not failed, f"{len(failed)} reconnect-same-session check(s) failed: " + "; ".join(failed))


def web_content_pids(scenarios, session):
    """The process ids of the session's web content processes in `status --json`, and the browser section itself (None when
    the session has no browser)."""
    browser = session_status(scenarios, session).get("browser") or None
    processes = (browser or {}).get("processes", [])
    return [p.get("pid") for p in processes if p.get("role") == "web-content" and p.get("pid")], browser


def close_keeps_login(ctx):
    """ofs-3jg.12: the close tool releases every page of the session: after it the session's web content processes have
    exited (their ids are gone from `status --json`, and none is a WebContent process any more), the session stays attached with no browser and no
    tabs, and the reply says what was released. The session's next navigate opens a new browser on the same store, and the
    fixture login page is still signed in by its 30-day cookie (the session-only one is not carried past a close that ends
    the network process, as at tier 3 or a quit). The session is on a profile made for the run, on a
    dev store, with two tabs. Fails listing every failed check; leaves no store behind."""
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from skeleton import ORIGIN, Reply, ensure_fixture_server, tab_ids

    ensure_fixture_server()
    scenarios = ctx.scenarios
    tag = uuid.uuid4().hex[:10]
    profile, store = f"e2e-close-{tag}", new_store()
    failed, facts = [], {}
    check = checker(failed)

    helper = start_on_dev_store(ctx, profile, store)  # skips here, before any browser, when the app is not dev-signed
    try:
        opened = Reply(helper.call("navigate", {"url": login_page(ORIGIN)}, timeout=60))
        check("the cookie login page loaded", not opened.is_error, opened.text[:300])
        signed = page_value(helper, SIGN_IN_ONLY_SCRIPT)
        check("the session signed in", signed.get("status") == 200, signed)
        added = Reply(helper.call("tabs", {"action": "new", "url": f"{ORIGIN}/nav-target.html?close={tag}"}, timeout=60))
        check("a second tab opened", not added.is_error, added.text[:300])
        pids, browser = web_content_pids(scenarios, helper.session)
        facts["web_content_before"] = len(pids)
        check("the session has web content processes before the close", bool(pids) and browser is not None, browser)

        closed = Reply(helper.call("close", {}, timeout=60))
        check("close answered, naming the two tabs it released",
              not closed.is_error and closed.outcome.startswith("closed: released 2 tabs"), closed.text[:300])
        check("the reply is one or two lines", len([line for line in closed.text.splitlines() if line.strip()]) <= 2, closed.text[:300])
        # `is_web_content` checks the process is still a WebContent one, so a reused pid does not read as alive.
        gone, seconds = wait_for(lambda: [pid for pid in pids if scenarios.is_web_content(pid)], lambda left: not left,
                                 timeout=10, interval=0.1)
        facts["processes_gone_after_s"] = seconds
        check("the session's web content processes exited", not gone, gone)
        after_pids, after_browser = web_content_pids(scenarios, helper.session)
        check("status shows no web content process for the session", not after_pids, after_pids)
        record = scenarios.session_record(scenarios.app_status(), helper.session) or {}
        check("the session stays attached, with no browser and no tabs",
              record.get("state") == "attached" and not record.get("engineSessionID") and not tab_ids(record),
              {key: record.get(key) for key in ("state", "engineSessionID")})
        check("tabs list shows no tab",
              tab_listing(Reply(helper.call("tabs", {"action": "list"}, timeout=60)).text) == [], None)

        again = Reply(helper.call("navigate", {"url": login_page(ORIGIN)}, timeout=60))
        check("a later navigate starts a fresh session", not again.is_error and again.url == login_page(ORIGIN), again.text[:300])
        state = page_value(helper, SESSION_STATE_SCRIPT)
        facts["after_close"] = state
        # The close is a hard unload: with no other page loaded the network process ends, and the session-only cookie with
        # it, as at tier 3 or a quit (session-only cookies are not carried in v1). The 30-day login is what must survive.
        facts["session_cookie_after_close"] = (state.get("present") or {}).get("fx_session")
        check("still signed in after the close by its 30-day login cookie",
              state.get("signedIn") is True and (state.get("valid") or {}).get("fx_persist") is True, state)
        new_pids, _ = web_content_pids(scenarios, helper.session)
        check("the new browser has its own web content process", bool(new_pids) and not set(new_pids) & set(pids), new_pids)
    finally:
        remove_run_state(ctx, [store], [profile], failed, facts)
        ctx.record(**facts)
    ctx.expect(not failed, f"{len(failed)} close-keeps-login check(s) failed: " + "; ".join(failed))


# Offstage's line in a reply when an offer of a moved folder's saved logins waits in its Settings (ofs-bkw, ofs-507), and
# the one after the person's answer closed the session's browser; both say nothing of where a folder is.
OFFER_NOTICE = "an offer about this profile's saved logins is waiting for the person using this Mac in Offstage's Settings"
CARRIED_NOTICE = "changed which saved logins this session's profile uses, in Offstage's Settings"
# The offer's notification (ofs-507): its Options, and its title for an old folder's last component.
OFFER_ACTIONS = ["Carry Over", "Not Now", "Open Settings"]
OFFER_REASON = "A moved folder's saved logins can be used in its new place"


def offer_title(folder_name):
    return f"\u201c{folder_name}\u201d moved"


def moved_folder_carry_over(ctx):
    """ofs-bkw, ofs-507: a project folder moved on disk gets, at its first session, the offer to carry the old folder's
    saved logins over, in Offstage's own UI only: one notification (withheld during the run) and Settings, never the status
    menu (status names the folder by its last component, the agent's reply says only that an offer waits in Offstage's
    Settings); Carry Over (the dev hook answering as Settings and the notification do) keeps the sign-in, withdraws the
    notification and reopens the session's browser on the carried store; Not Now leaves the moved folder's profile signed out and is never offered again; a folder
    whose old path still exists is offered nothing. Every folder is made for the run under the e2e scratch folder, with a
    last component no other folder has, so none of the person's profiles can be a candidate. Fails listing every failed
    check; forgets every store the run made and deletes them after a quit. A digest of one declined pair of run folders
    stays in carry-over-declines.json (it names no path)."""
    scenarios = ctx.scenarios
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from skeleton import ORIGIN, Reply, ensure_fixture_server

    ensure_fixture_server()
    tag = uuid.uuid4().hex[:10]
    base = scenarios.SCRATCH / f"moved-{tag}"
    carried_name, declined_name, kept_name = f"carry-{tag}", f"keep-{tag}", f"same-{tag}"
    old_carry, new_carry = base / "old" / carried_name, base / "new" / carried_name
    old_keep, new_keep = base / "a" / declined_name, base / "b" / declined_name
    stays, elsewhere = base / "x" / kept_name, base / "y" / kept_name
    page = login_page(ORIGIN)
    helpers, failed, facts = [], [], {}
    # The folders whose profiles may have a store by the end, for the cleanup, which makes a moved folder's old path again.
    made = [old_carry, new_carry, old_keep, new_keep, stays]
    check = checker(failed)

    def start(folder):
        helper = scenarios.Helper(persistent=True, project=folder)
        helpers.append(helper)
        ctx.expect(helper.handshake() is not None, "initialize was not answered")
        return helper

    def sign_in(folder, label):
        writer = start(folder)
        reply = Reply(writer.call("navigate", {"url": page}, timeout=60))
        check(f"{label}: the cookie login page loaded", not reply.is_error, reply.text[:200])
        signed = page_value(writer, SIGN_IN_SCRIPT, arguments={"tag": tag})
        check(f"{label}: the writer signed in", signed.get("login") == 200 and signed.get("local"), signed)
        time.sleep(STORAGE_SETTLE_SECONDS)
        # A hard unload flushes the store, so its folder holds the sign-in before the folder moves.
        ended = scenarios.dev_session_hook(writer.session, "--dev-end-session")
        check(f"{label}: the writer's session ended", ended.get("ended") is True, ended)
        writer.stop()
        return signed

    def offers_of(session):
        return session_status(scenarios, session).get("saved_logins_offers") or []

    def offer_notification(folder_name, present=True, timeout=5):
        # The offer's notification, by its title (the old folder's last component, unique to the run); polled, since the
        # app follows its waits once a second.
        deadline = time.monotonic() + timeout
        while True:
            report = scenarios.status_report(windows=False) or {}
            notifications = (report.get("app") or {}).get("notifications") or {}
            wait = next((w for w in notifications.get("waits") or []
                         if w.get("kind") == "login_offer" and w.get("title") == offer_title(folder_name)), None)
            if (wait is not None) == present or time.monotonic() >= deadline:
                return wait
            time.sleep(0.1)

    def menu_row(session, folder_name):
        # The row names its Claude session (ofs-l9d). Its tooltip is the project folder's name, the session id's first six
        # characters and the profile as a person reads it: a folder profile's name without its id suffix (ofs-4jv).
        report = scenarios.status_report(windows=False) or {}
        profile = next((entry.get("profile") for entry in report.get("sessions", []) if entry.get("claude_session_id") == session), None)
        cut = str(profile).find("~")
        label = f"{folder_name} · {session[:6]} · {profile[:cut] if profile and cut > 0 else profile}"
        rows = report.get("app", {}).get("menu_sessions") or []
        row = next((row for row in rows if row.get("claude_session_id") == session), None)
        if row is not None:
            check(f"the row of {folder_name} reads its folder and its tooltip names no profile id",
                  str(row.get("title") or "").startswith(folder_name) and row.get("tool_tip") == label
                  and "~" not in f"{row.get('title')}{row.get('tool_tip')}", row)
            return row
        return next((row for row in rows if label in (row.get("title"), row.get("tool_tip"))), {})

    def no_path(text, label):
        lowered = str(text).lower()
        check(f"{label} names no run folder's path", str(base).lower() not in lowered and f"moved-{tag}" not in lowered,
              str(text)[:300])

    for folder in (old_carry, old_keep, stays, elsewhere, new_carry.parent, new_keep.parent):
        folder.mkdir(parents=True, exist_ok=True)

    # A dev-signed app, whose hook answers.
    probe = start(elsewhere)
    first = scenarios.dev_login_offer(probe.session, "list")
    probe.stop()
    if "dev hooks are disabled" in first.get("error", ""):
        ctx.skip("the app is not signed for development, so the offer and store hooks are off")
    ctx.expect(first.get("offers") == [], f"--dev-login-offer list failed or found an offer for a new folder: {first}")

    try:
        # Carry Over.
        signed = sign_in(old_carry, "carry")
        old_carry.rename(new_carry)
        reader = start(new_carry)
        offers = offers_of(reader.session)
        check("status lists one offer for the moved folder, by its last component", len(offers) == 1
              and offers[0].get("folder") == carried_name and "~" in (offers[0].get("profile") or ""), offers)
        no_path(offers, "status's offer")
        wait = offer_notification(carried_name)
        facts["offer_notification"] = {key: (wait or {}).get(key) for key in ("kind", "state", "actions")}
        check("the offer has one notification, withheld during the run, with Carry Over, Not Now and Open Settings",
              wait is not None and wait.get("state") == "withheld_for_tests" and wait.get("actions") == OFFER_ACTIONS
              and wait.get("body") == OFFER_REASON, wait)
        no_path(wait, "the offer's notification in status")
        row = menu_row(reader.session, carried_name)
        check("the menu row carries no offer (the offer left the menu)", row != {} and "login_offers" not in row, row)
        check("the offer leaves the row's badge alone (nothing waits on it)", row.get("badge") in ("idle", "driving"), row.get("badge"))
        no_path(row, "the menu row in status")
        opened = Reply(reader.call("navigate", {"url": page}, timeout=60))
        check("the reader's first reply says an offer waits in Offstage's Settings", OFFER_NOTICE in opened.text, opened.text[:400])
        no_path(opened.text, "the reply")
        fresh = page_value(reader, LOGIN_STATE_SCRIPT)
        check("before the answer the moved folder's profile is signed out", fresh.get("signedIn") is False, fresh)
        again = Reply(reader.call("navigate", {"url": page}, timeout=60))
        check("the offer's line is said once", OFFER_NOTICE not in again.text, again.text[:400])

        answer = scenarios.dev_login_offer(reader.session, "carry", offers[0].get("profile") if offers else None)
        facts["carry_answer"] = {key: answer.get(key) for key in ("answered", "outcome", "closed_browsers", "reason")}
        check("Carry Over carried the logins and closed the reader's browser on the empty store",
              answer.get("answered") is True and answer.get("outcome") == "carried" and answer.get("closed_browsers") == 1, answer)
        no_path(answer, "the hook's answer")
        check("the answered offer's notification is withdrawn", offer_notification(carried_name, present=False) is None,
              "still listed")
        reopened = Reply(reader.call("navigate", {"url": page}, timeout=60))
        check("the next reply says the browser was closed", CARRIED_NOTICE in reopened.text, reopened.text[:400])
        after = page_value(reader, LOGIN_STATE_SCRIPT)
        facts["carried_reader"] = {key: after.get(key) for key in ("signedIn", "valid", "scriptCookie")}
        check("after Carry Over the moved folder's session is signed in through the 30-day cookie",
              after.get("signedIn") is True and (after.get("valid") or {}).get("fx_persist") is True, after)
        check("and has the page's localStorage", after.get("local") == signed.get("local") and after.get("tag") == tag, after)
        entry = session_status(scenarios, reader.session)
        check("status shows no offer any more and saved logins on", not entry.get("saved_logins_offers")
              and entry.get("saved_logins") is True, {key: entry.get(key) for key in ("saved_logins_offers", "saved_logins")})
        reader.stop()

        # Not Now.
        sign_in(old_keep, "decline")
        old_keep.rename(new_keep)
        second = start(new_keep)
        offers = offers_of(second.session)
        check("the second moved folder is offered its old logins", len(offers) == 1 and offers[0].get("folder") == declined_name, offers)
        answer = scenarios.dev_login_offer(second.session, "decline")
        check("Not Now declined the pair", answer.get("answered") is True and answer.get("outcome") == "declined"
              and answer.get("offers") == [], answer)
        check("the declined offer's notification is withdrawn", offer_notification(declined_name, present=False) is None,
              "still listed")
        # Before any browser in the folder makes a store of its own, so only the declined pair keeps the offer away.
        third = start(new_keep)
        check("a later session in that folder is not offered the pair again", offers_of(third.session) == [],
              offers_of(third.session))
        third.stop()
        Reply(second.call("navigate", {"url": page}, timeout=60))
        declined = page_value(second, LOGIN_STATE_SCRIPT)
        check("after Not Now the moved folder's profile is signed out with none of the page's storage",
              declined.get("signedIn") is False and not declined.get("local") and not declined.get("tag"), declined)
        second.stop()

        # The old path still exists: no offer.
        sign_in(stays, "exists")
        fourth = start(elsewhere)
        check("no offer while the same-named folder's path still exists", offers_of(fourth.session) == [], offers_of(fourth.session))
        fourth.stop()
    finally:
        for helper in helpers:
            helper.stop()
        stores = []
        for folder in made:
            # A moved folder's old path is made again, so its session is on that folder's own profile.
            folder.mkdir(parents=True, exist_ok=True)
            try:
                cleaner = start(folder)
            except AssertionError as error:  # the context's failure: the quit and the deletion must still run
                failed.append(f"the cleanup could not start a session in a run folder ({str(error)[:200]})")
                continue
            store = scenarios.dev_forget_profile_store(cleaner.session)
            cleaner.stop()
            if isinstance(store, dict):
                failed.append(f"the cleanup could not forget a run folder's store ({str(store.get('error', ''))[:200]})")
            elif store:
                stores.append(store)
        ctx.app_will_quit()
        _, exited = scenarios.dev_quit_and_wait()
        if exited:
            for store in stores:
                scenarios.delete_store(store)
        facts["stores_made"] = len(stores)
        facts["stores_deleted"] = exited and not any(scenarios.store_folders(store) for store in stores)
        ctx.record(**facts)
        check("the run's stores were deleted after the cleanup's quit", facts["stores_deleted"], f"{len(stores)} store(s)")
        shutil.rmtree(base, ignore_errors=True)
    ctx.expect(not failed, f"{len(failed)} moved-folder-carry-over check(s) failed: " + "; ".join(failed))


CASES = {"login-survives-relaunch": login_survives_relaunch, "optout-leaves-no-trace": optout_leaves_no_trace,
         "cookie-quit": cookie_quit, "stores-isolated": stores_isolated, "same-store-shared": same_store_shared,
         "reconnect-same-session": reconnect_same_session, "moved-folder-carry-over": moved_folder_carry_over,
         "close-keeps-login": close_keeps_login}

# How each case may run under harness/e2e.zsh --parallel (harness/e2e/scopes.py): "session-local" when it touches only
# the pages of the sessions it starts, "app-global: <why>" when it must run alone.
SCOPES = {
    "login-survives-relaunch": "app-global: quits the app and lets launchd start it again",
    "optout-leaves-no-trace": "app-global: quits the app and lets launchd start it again",
    "cookie-quit": "app-global: quits the app and lets launchd start it again",
    "stores-isolated": "app-global: quits the app to delete its dev stores, and reads every session's status",
    "same-store-shared": "app-global: quits the app to delete its dev stores, and reads every session's status",
    "reconnect-same-session": "app-global: quits the app to delete its dev store, and reads every session's listing",
    "close-keeps-login": "app-global: quits the app to delete its dev store, and reads the session's processes in the app's status",
    "moved-folder-carry-over": "app-global: quits the app to delete the run's stores, and reads the status menu's rows and the app's notifications",
}
