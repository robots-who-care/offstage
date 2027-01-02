#!/bin/zsh
# End-to-end runner: plays Claude Code's side of MCP against the real, signed app and checks that
# Offstage stayed invisible while it did (ofs-faf.15).
#
#   harness/e2e.zsh --suite <name[,name...]|all> [--parallel N] [--durations <report.json>] [--route spi|nsevent|js]
#                   [--provider fixture|1password] [--json] [--only <case-id>[,<case-id>]] [--suites-dir <dir>] [--record <dir>]
#
# A suite is harness/suites/<name>.required (one case id per line; '#' starts a comment) plus an
# optional harness/suites/<name>.py defining CASES = {id: function(ctx)} and SCOPES = {id: scope} (below). The runner starts the
# real helper (build/Offstage.app/Contents/MacOS/offstage-mcp) through the client code in
# scripts/e2e/mcp_relay_scenarios.py; launchd starts the app on demand. Suites: smoke skeleton
# act credentials tools-power invisibility persistence handoff idle release.
#
# --suite takes one suite, several separated by commas (run in that order in one run, so they share the app, its credential
# provider switch, the pause reset and the fixture server, and give one report), or all.
#
# --parallel N (ofs-2vk; default 1, at most 8) runs up to N session-local cases at once, each on its own thread in its own
# sessions. Each case's SCOPES entry says how it may run (harness/e2e/scopes.py): "session-local" when it touches only the
# pages of the sessions it starts, "app-global: <why>" when it restarts or quits the app, pauses, switches the provider, ends
# sessions, or reads the app's counters or other app-wide state; harness/e2e/test_scopes.py fails for a case with no entry,
# and a case without one runs alone. App-global cases run alone, as every case does without --parallel; the session-local
# cases between two of them (which must not depend on their order) run in groups of up to N, in their order, or slowest first with --durations <report> (an
# earlier run's --json report), so a group's cases take about the same time. The invariants below are judged once for a
# group's window (its counters, its window samples, and after the run the sound server's log). When one is violated there,
# every case of the group runs again alone, so the violation is named by case; when no case violates it alone, every case
# of the group fails with it, named. A sound request in a group's window runs that group again alone before the run ends,
# for the same reason. A case that fails in a group runs again alone, and its result is that run's; the group's run stays
# in its result (parallel_attempt) and the text output names each case that failed in its group and passed alone.
#
# Timing: each case's line gives its seconds; after the cases, one line per suite gives its wall time, its cases' seconds
# summed, its parallel groups and its five slowest cases (--json: each result's seconds, and timing).
#
# --route pins each case's sessions to one input route, right after each helper's handshake, through the app's dev
# hook (`offstage-mcp --dev-input-route`, dev-signed apps only; ofs-5uz.3): actions take that route alone, with no
# fallthrough, and nsevent also treats the interaction SPI as missing. js is the app's script route. Each case's
# results carry the app's answers (route_pins). The act suite's click cases (ofs-vhe.18) send input, and expect the
# pinned route's input line and isTrusted (js: script events, untrusted); its fill cases (ofs-vhe.19) expect the SPI
# route's lines or, with js, the script route's (per key and the submit's Enter refused); the press-chord case
# (ofs-vhe.20) expects the SPI route and, with js, the script route's refusal. With nsevent (ofs-5uz.25) the act suite
# makes each page live after it loads (the hosting dev hook, the window parked at alpha 0 off every display) and expects
# the NSEvent route's lines: per-key text, the chord sent, a select refused as the route's gap. So does the credentials
# suite (ofs-781), whose sign_in and fill_totp then type per key by the NSEvent route; the sessions its leak-gate fault
# cases pin to the SPI route stay hidden.
#
# Sessions (ofs-8d4): a helper that stops only detaches its session, which the app would keep in the person's menu until
# its keep time runs out, so when each case ends (passed, failed, skipped or crashed) the runner stops its helpers and then
# ends every session the case started, its context's helpers' and any a suite started itself (each helper tells the runner
# its session as it starts), through `offstage-mcp --dev-end-session` (dev-signed apps only, as every run needs). A case
# that tests detaching or reconnecting checks that first; its sessions end after its checks. A session that will not end
# is in the case's result (sessions) and does not fail the case. After the last case, `status --json` must list no session
# the run started: one still listed fails the run, named by count only (the person's own sessions are never named), and
# the runner ends it then (sessions_check, sessions_problem). Nothing is asked of an app that is not running: it keeps
# sessions in memory only, and asking would start it.
#
# --provider picks the app's credential provider for the run (ofs-57v.3; harness/e2e/provider.py). fixture, the default,
# switches the app to the fixture provider (harness/fixtures/creds.json: fake, deterministic items for loopback pages,
# nothing to approve) at the start through the dev hook `offstage-mcp --dev-credential-provider fixture`, again before
# a case when the app restarted (the selection lives in the app's memory), and puts 1password back at the end. Only a
# dev-signed build from scripts/swiftpm.zsh carries the fixture provider: against any other build the start fails with
# the app's reason (exit 2), so the run never reaches 1Password by mistake. 1password sends nothing, except to put back
# an app that an earlier, killed run left on fixture. The switches and the app's answers are in the report
# (provider_switches); failing to put 1password back fails the run. The attended weekly run is
#   harness/e2e.zsh --suite credentials --provider 1password --json > harness/results/e2e/credentials-1password-<date>.json
# which harness/check.zsh requires to be at most 7 days old from M4 (metric credentials_1password_run).
#
# The pause of every session (ofs-ml8.13) is stored in the app's settings.json, so at the start of every run the runner
# turns it off through the dev hook `offstage-mcp --dev-pause off` and puts the app's answer in the report (pause_reset).
# A build without dev hooks that is paused stops the run (exit 2) until the person chooses Resume Agents. The act
# suite's pause-all-sessions case pauses every session of the app under test for a few seconds and turns the pause off
# however it ends.
#
# The app posts a system notification for every wait on the person (ofs-ml8.5: a login's first fill, a passkey's
# question, a handoff), and the first one asks the person for the permission. No run posts one or asks: at the start the
# runner turns them off through the dev hook `offstage-mcp --dev-notifications off`, again before a case when the app
# restarted (the opt-out lives in the app's memory), and on again at the end (harness/e2e/notifications.py). It fails
# safe: unless the app answers "posting":"off_for_tests", the run stops before its first case (exit 2), and a case the
# runner cannot confirm it for does not run and fails. So every run needs a dev-signed build. The sends and the app's
# answers are in the report (notification_opt_out); failing to turn them back on fails the run.
#
# --record <dir> keeps, in <dir> (a new or empty folder), what the run could have leaked a secret into, for the leak gate
# (harness/leaks.zsh, ofs-57v.10; harness/e2e/record.py): every line each helper sent (the replies, unredacted), each
# helper's trace and event log, copies of the sessions' spill folders (taken as each case ends, before its helpers stop)
# and of the downloads folders the replies named, the app's and its WebKit processes' pids, each case's window, and
# run.json and report.json. The gate's run is
#   harness/e2e.zsh --suite credentials --provider fixture --record build/harness/leaks/<stamp>
#   harness/leaks.zsh build/harness/leaks/<stamp>
# The record holds whatever leaked, so keep it under build/ (ignored by git). An existing folder that is not empty is a
# usage error (exit 2). With --parallel the windows of a group's cases overlap, and the gate names every case whose window
# holds a log line.
#
# --only runs just the named required cases; the rest of the suite is not run or reported. An id
# that no selected suite requires is a usage error (exit 2), so a typo cannot pass vacuously.
#
# Output: per-case lines, the timing lines, then   cases=N required=M skipped=S passed=.. failed=.. unimplemented=..
#   missing=.. invariants_unattributed=.. invariants_attributed=.. invariants_logged=..   (--json prints one document
#   with the same fields and every case's invariant findings, for harness/check.zsh).
#   cases     cases that ran          required   ids in the .required files
#   skipped   cases that skipped themselves; a required one fails the run
#   unimplemented   required ids of a suite with no scenario file yet: reported, never passing
#   missing   required ids absent from an existing scenario file: fails the run
#
# Exit 0 only if every required case passed, no invariant was violated without attribution and no session of the run
# was left.
# Exit 1 otherwise. Exit 2: usage (an unknown suite, --parallel outside 1 to 8, an unreadable --durations report), the
# bundle or probe could not be set up, the running app is
# older than the bundle's executable (ofs-ueh), the app would not switch to the --provider asked for, or the app stays
# paused (ofs-ml8.13).
#
# Invariants, checked around every case, or every parallel group (harness/e2e/invariants.py): Offstage never becomes
# active, no Offstage window is on a display, and Offstage does not take the front. They are
# read from the app's own counters (offstage-mcp --counters, as deltas, so earlier runs never
# leak into this one) and from the window server (build/harness/e2e-probe, 50 ms samples). A
# frontmost change to Offstage fails the case; one to a 1Password or permission prompt is
# reported as attributed, and one to any other app as logged (you switching apps while it runs;
# Offstage opens no other app), and neither fails it (ofs-jx1).
#
# OFFSTAGE_TEST_ACTIVATE=1 proves the activation invariant can fail without taking your focus:
# before each case the runner sends `offstage-mcp --dev-force-activation`, which makes the app
# post the did-become-active notification once, the counting path of
# `Offstage --shell-report --force-activation`. The app is never activated. The flag lives only
# in this process's environment and the command is one XPC message, so nothing sticks in the
# launchd job or the app: the next run reads fresh counters and sees only its own deltas. A build
# signed for release refuses the command (Sources/Offstage/DevHooks.swift).
#
# The sound invariant (ofs-285.15): after the run the runner reads the system sound server's log since the run started
# (harness/lib/python/sound_requests.py) and fails the case in whose window an Offstage process (the app, offstage-mcp,
# any offstage-* tool, by name or by the app's launchd pid) asked for any sound, naming the time, pid, name and actionID;
# a request between cases fails the run. The summary prints the count ("sound-server requests from Offstage processes
# over the run: 0"). launchd starts the app, so no sound interposer can guard it; the server's log is the evidence.
#
# OFFSTAGE_TEST_SILENT_SOUND=1 proves that invariant can fail without a sound: before each case the runner sends
# `offstage-mcp --dev-silent-sound`, and the app plays a system sound made from a WAV of all-zero samples (never an
# alert), one sound-server request nobody hears. A build signed for release refuses it, which fails the case. A case
# whose window then holds no request from an Offstage process fails too (`silent-sound-logged`): it showed nothing.
#
# A case that quits the app (persistence/cookie-quit) announces each quit with ctx.app_will_quit, and the counters are
# summed over the app's processes (harness/e2e/invariants.py, CounterSegments, ofs-5mq.15): the app restarting inside a case
# that announced no quit fails the case.
#
# OFFSTAGE_SPI_DISABLE=<entry>[,<entry>] is read by persistence/cookie-quit alone: it sends the entries to the app that writes
# each variant's cookie (`offstage-mcp --dev-spi-disable`, dev-signed apps only), never through the app's environment, so
#   OFFSTAGE_SPI_DISABLE='-[WKHTTPCookieStore _flushCookiesToDiskWithCompletionHandler:]' harness/e2e.zsh --suite persistence --only cookie-quit
# must FAIL (the summary prints spi_disable=). OFFSTAGE_COOKIE_QUIT_VARIANTS=<variant>[,...] picks cookie-quit's variants
# (default: all but the by-name-only sigterm).
#
# Environment: OFFSTAGE_BUNDLE (default build/Offstage.app), OFFSTAGE_SPI_DISABLE and OFFSTAGE_COOKIE_QUIT_VARIANTS (above).
#
# The app is shared with other work on this Mac: the script takes build/offstage-app.lock itself
# (scripts/lib/app-lock.zsh), waiting for another run to finish; wrapping it in lockf is harmless.
set -uo pipefail

root=${0:A:h:h}
source $root/scripts/lib/app-lock.zsh
source $root/scripts/lib/app-process.zsh
hold_app_lock ${0:A} "$@"
export OFFSTAGE_BUNDLE=${OFFSTAGE_BUNDLE:-$root/build/Offstage.app}
probe=$root/build/harness/e2e-probe
probe_source=$root/harness/lib/swift/E2EProbe.swift

[[ -x $OFFSTAGE_BUNDLE/Contents/MacOS/offstage-mcp ]] || { print -u2 "e2e.zsh: missing $OFFSTAGE_BUNDLE; run scripts/bundle.zsh dev"; exit 2 }

# A running app that started before the bundle was last written would answer the suite with old code
# (ofs-ueh). scripts/bundle.zsh stops the app; this catches any other way the two got out of step.
agent_label=$($OFFSTAGE_BUNDLE/Contents/MacOS/offstage-mcp --identifiers | jq -r .launchAgentLabel)
if stale_detail=$(running_app_is_stale $agent_label $OFFSTAGE_BUNDLE/Contents/MacOS/Offstage); then
  print -u2 "e2e.zsh: the running app is older than the bundle ($stale_detail); stop it with: launchctl kill SIGTERM gui/$(id -u)/$agent_label"
  exit 2
fi

# The probe is a tiny AppKit-free Swift tool; rebuild it when its source is newer.
if [[ ! -x $probe || $probe_source -nt $probe ]]; then
  mkdir -p ${probe:h}
  nice -n 15 swiftc -O $probe_source -o $probe || { print -u2 "e2e.zsh: could not build the window probe"; exit 2 }
fi

exec python3 -B -I $root/harness/e2e/runner.py "$@"
