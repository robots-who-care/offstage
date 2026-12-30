"""The persistence suite: what survives a quit and a relaunch (M6).

Implemented: cookie-quit (ofs-5mq.15) and login-survives-relaunch (ofs-5mq.2). optout-leaves-no-trace is listed without
a function (None) and reports as unimplemented until its task adds one.

login-survives-relaunch signs in on the fixture's cookie login page in a session on a profile made for the run
(`--profile e2e-login-<tag>`, with saved logins: the helper is started without OFFSTAGE_TEST_EPHEMERAL), quits the app with
`--dev-quit`, and checks that a new session on the same profile, in the relaunched app, is still signed in through the
30-day cookie and has the page's localStorage, that a session on another profile is signed out, and that a test session
on the same profile (OFFSTAGE_TEST_EPHEMERAL=1, as every other e2e helper is started) keeps nothing. Its cleanup removes
both profiles' entries from the app's profile-stores.json with `--dev-forget-profile-store`, quits the app, and deletes the
two stores, so the run leaves nothing behind; the store identifiers are never printed. It needs a dev-signed app and skips
when the app is not:

    harness/e2e.zsh --suite persistence --only login-survives-relaunch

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
import sys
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


# None: listed, not written yet (the runner reports it as unimplemented).
CASES = {"login-survives-relaunch": login_survives_relaunch, "optout-leaves-no-trace": None, "cookie-quit": cookie_quit}
