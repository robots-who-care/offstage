"""The persistence suite: what survives a quit and a relaunch (M6).

Implemented: cookie-quit (ofs-5mq.15). login-survives-relaunch and optout-leaves-no-trace are listed without a function
(None) and report as unimplemented until their tasks add one.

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

import os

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


# None: listed, not written yet (the runner reports it as unimplemented).
CASES = {"login-survives-relaunch": None, "optout-leaves-no-trace": None, "cookie-quit": cookie_quit}
