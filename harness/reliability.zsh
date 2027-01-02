#!/bin/zsh
# Reliability suite (ofs-285.3): the SIGKILL and contention criteria, and the person's lock and sleep checks.
#
#   harness/reliability.zsh --auto [--only sigkill|contention] [--calls N] [--reconnect-bound SECONDS] [--json]
#   harness/reliability.zsh --attended lock,sleep [--recorder COMMAND]
#   harness/reliability.zsh --auto --attended lock,sleep      (both; the attended steps come after the automatic cases)
#
# --auto plays Claude Code's side of MCP against the real, dev-signed app (build/Offstage.app) and writes
# harness/results/reliability/<stamp>.json with each case's checks, timings and facts:
#
#   contention  Sessions A and B. B reads text on a loopback fixture 50 times alone (its solo p95), then 50 times while A
#               loops read snapshot on the corpus Wikipedia page (harness/corpus). Passes when every call answers, none
#               times out, B's p95 is at most 250 ms and at most 2x its solo p95, and no invariant below is violated.
#   sigkill     Three helpers, each with a session on a fixture page (one on a named profile, with a saved login). The app's
#               own pid, read from this run's launchd job, checked against the app's own answer and checked again just
#               before the signal, is SIGKILLed after it has run 11 s. Then the profile's helper is replaced by a new
#               offstage-mcp on the same session, with a fresh initialize, as Claude Code's /mcp does; the other two keep
#               their helpers, whose relays reconnect on their own. Passes when no WebContent process that the app had is
#               left 5 s later, launchd starts the app again on the helpers' calls, each session's next call is answered
#               with no tool error within --reconnect-bound (default 20 s) on its own page or on none (the app writes its
#               sessions' records only when it quits), a navigate then works, and the persistent cookie set before the
#               kill is sent, through the new offstage-mcp, after the relaunch.
#
# Both cases also hold the invisibility invariants of harness/e2e.zsh (never active, no window on a display, frontmost
# unchanged; the sigkill case sums the app's counters over its two processes), and the run fails on any sound-server request
# from an Offstage process or a session left behind: each case's sessions end when it ends, and those left while the app
# was down end after the last case, starting the app if it must. The run stops at once if a window of the app appears on a
# display. Loopback only. The cookie's profile and store are removed at the end; the sigkill case quits the app for that
# (launchd starts it again on the next call). A run with --only, --calls other than 50 or a looser bound is marked partial,
# and so is one whose bundle is older than a file in Sources or Package.swift: the result's git_sha names the sources, and
# the app would lack that change. Run scripts/bundle.zsh dev again first.
#
# --attended lock,sleep: scaffolding for the person. The script never locks, sleeps or logs out the Mac, and posts no events.
# It starts two sessions and prints the steps. While the person has the screen locked it reads
# `notifyutil -g com.apple.sessionagent.shieldWindowIsShowing` every second (the lock's length is the span of locked
# readings), reads the sessions every 15 s (only the reads made while it reads locked count), and at the first locked
# reading loads a loopback page in a new session (a page made while locked is what WebKit bug 44801 needs). After the unlock
# or wake it checks that every session answers and that the key reads 0. Each result goes to
# harness/results/reliability/<stamp>-attended.json; with --recorder COMMAND it is also handed to COMMAND as
# `COMMAND reliability-lock|reliability-sleep --result pass|fail --note <observations>`. A result counts for 7 days.
#
# Exit 0 when every case passed, 1 when one failed, 2 for usage or a setup it cannot start from. Like harness/e2e.zsh,
# it takes build/offstage-app.lock (waiting for another run) and bundles nothing: run scripts/bundle.zsh dev first.
set -uo pipefail

root=${0:A:h:h}
source $root/scripts/lib/app-lock.zsh
source $root/scripts/lib/app-process.zsh
hold_app_lock ${0:A} "$@"
export OFFSTAGE_BUNDLE=${OFFSTAGE_BUNDLE:-$root/build/Offstage.app}
probe=$root/build/harness/e2e-probe
probe_source=$root/harness/lib/swift/E2EProbe.swift

[[ -x $OFFSTAGE_BUNDLE/Contents/MacOS/offstage-mcp ]] || { print -u2 "reliability.zsh: missing $OFFSTAGE_BUNDLE; run scripts/bundle.zsh dev"; exit 2 }

agent_label=$($OFFSTAGE_BUNDLE/Contents/MacOS/offstage-mcp --identifiers | jq -r .launchAgentLabel)
if stale_detail=$(running_app_is_stale $agent_label $OFFSTAGE_BUNDLE/Contents/MacOS/Offstage); then
  print -u2 "reliability.zsh: the running app is older than the bundle ($stale_detail); stop it with: launchctl kill SIGTERM gui/$(id -u)/$agent_label"
  exit 2
fi

if [[ ! -x $probe || $probe_source -nt $probe ]]; then
  mkdir -p ${probe:h}
  nice -n 15 swiftc -O $probe_source -o $probe || { print -u2 "reliability.zsh: could not build the window probe"; exit 2 }
fi

# The result records which sources it ran against: git_sha over harness/thresholds.json's reliability sha_paths, the one
# list of what the run exercises and judges, which harness/check.zsh compares it with.
source $root/harness/lib/common.zsh
sha_paths=("${(@f)$(jq -r '.sources.reliability.sha_paths[]' $root/harness/thresholds.json 2>/dev/null)}")
sha_paths=(${sha_paths:#})
(( ${#sha_paths} )) || { print -u2 "reliability.zsh: harness/thresholds.json lists no sha_paths for the reliability source"; exit 2 }
export OFFSTAGE_RELIABILITY_GIT_SHA=$(harness_git_sha $root $sha_paths)
# The run drives the bundle, not the sources, so a bundle older than a product source cannot stand for the git_sha above:
# run.py then marks the automatic half partial (covers_exit.auto false) and names the newer file.
app_binary=$OFFSTAGE_BUNDLE/Contents/MacOS/Offstage
bundle_behind="the bundle has no Contents/MacOS/Offstage"
[[ -e $app_binary ]] && bundle_behind=$(cd $root && find Sources Package.swift -type f ! -name .DS_Store -newer $app_binary -print -quit 2>/dev/null)
export OFFSTAGE_RELIABILITY_BUNDLE_BEHIND=$bundle_behind

exec python3 -B -I $root/harness/reliability/run.py "$@"
