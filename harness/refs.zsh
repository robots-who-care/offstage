#!/bin/zsh
# The ref-click oracle (ofs-vhe.5): does a click on a ref land on the element the ref names?
#
#   harness/refs.zsh --route js|spi|nsevent [--corpus local] [--sample N] [--seed N] [--out <file>] [--json]
#
# For each of the 5 corpus pages (harness/corpus, replayed on loopback) the dev-only driver
# offstage-refs opens a tab of the real WebKitEngine (hidden; hosted live on nsevent, below), reads
# it through the engine's snapshot read (read(.snapshot), the production reader bridge: the refs the
# read tool's snapshot mode hands out; a page whose snapshot refs are not the held read's, in order,
# fails), draws --sample refs (default 20) with a seeded SplitMix64 (--seed, default 1; same seed and
# same page bytes give the same sample), clicks each and judges where the click landed. A recorder in Offstage's private content world, in every frame,
# cancels each click before the page sees it and records its innermost target (composedPath, which
# reaches into open and closed shadow roots there). Hit: the target is the ref's element or inside it.
#
# Routes:
#   js       resolve the ref through the bridge and click the resolved node by script: a resolution check.
#   spi      the production trusted click at a ref, engine perform(.click(.ref(ref))): the point route
#            (ofs-vhe.8, docs/architecture.md "Point route"). WebKit's identity check on the ref's
#            element, a point from Offstage's private world (scrolled in when needed), that world's hit
#            test at it in the element's frame and in every frame above, then _performInteraction at
#            the point. Orphans (script refs with no uid) are clicked the same way.
#   nsevent  the same production click at a ref, perform(.click(.ref(ref))), on the NSEvent route
#            (ofs-5uz.3): the session pinned to that route alone with _performInteraction: treated as
#            missing (pinInputRoute(_:treatingAsMissing:for:), the pin the e2e runner's --route nsevent
#            sets), so the point route's checked point gets a mouse-down and a mouse-up sent to the tab's
#            own host window (-[NSWindow sendEvent:], never the system event stream). It measures whether
#            those NSEvents land on the ref's element. The route needs a tab hosted live, so after every
#            load (and every reload after a navigation, before the preparation steps and the read) the
#            driver moves the tab live with the engine's hosting switch (switchHosting(.live, ofTab:),
#            what the app's dev-hosting hook runs), into the session's host window, which stays parked
#            off every display at alpha 0, click-through and never key or front; a tab that is not
#            live there afterwards fails the page (exit 2). Closing the tab takes the window down. Each
#            row carries live_hosting (switches by method, longest, lowest probe fps, the window).
#            Without the native menu gate nothing is clicked in a live tab (the page fails, exit 2).
#
# Refused (spi, nsevent): the point route sends nothing when something covers the element at every
# point it found (a consent dialog, a banner, a sticky header that scrolling did not clear) and names
# the cover (role, short name, tag). It never clicks through. Such a sample is its own outcome, `refused`, with
# the cover in the record (refusal, cover) and per page in refused_by; it is not a hit and not a miss.
# Other refusals (no box, out of view, identity mismatch, frame unmapped) are unresolved.
#
# Route gap (nsevent): the route does not take a click whose point is in a menu-style <select> (its
# native menu would open) and sends nothing. Such a sample is its own outcome, `route-gap`, with the
# route's reason in the record (route_gap) and per page in route_gaps and route_gaps_by. Like a
# refusal it counts against the rate and is left out of rate_excluding_refusals. With the same seed
# the nsevent sample is the spi sample (the population does not depend on the route).
#
# Preparation steps (decision 2026-12-24, ofs-vhe.31): a page of harness/corpus/pages.json may list
# steps under "prepare" (those naming "refs" in "harnesses" apply here). BBC's removes the Sourcepoint
# cookie-consent overlay and its scroll lock (Sources/CorpusPreparation, the code harness/reader-bar.zsh
# shares for the same step). The driver applies them after every load of the page,
# before the read whose refs are sampled, from Offstage's private world, and checks the effect (the
# overlay's elements gone, its scroll lock off, the viewport's centre not inside it); a target that
# never shows up or an overlay that remains fails the page as an error (exit 2). That prepared run is
# the page's gated row. The page is measured once more without the steps, in a session of its own (the
# as-is run, overlay left up), and reported for information under "as_is" in the JSON and below the
# table, never gated. Covered elements stay tested by the fixture pages (RefOracleTests' covered
# button; PointRouteTests' parent overlay over a frame and dispatch guards).
#
# Per page: refs available, excluded (with reasons), sampled, hits, misses, unresolved, navigated
# (a click the recorder could not stop changed the page; it is reloaded, and prepared again), popups,
# refused, route gaps, and two rates: rate = hits/sampled (refusals and route gaps count against it)
# and rate_excluding_refusals = hits/(sampled - refused - route gaps). The gate (pass,
# pages_below_threshold, the exit status and thresholds.json's ref_hit_pages_below_95) is the first
# rate over the gated rows (pages, overall); the second is reported beside it, in the table and the
# JSON (pass_excluding_refusals, overall.pages_passing_excluding_refusals), and never gated.
# Non-hits keep a short record (ref, role, name, cause, where the click landed, the cover).
# The spi (or nsevent) line under the table counts samples that started out of view or covered at
# their first point before any scroll, and how many of those still hit (out_of_view, covered_before,
# ... per page).
# The cost line gives, per page, the median and max milliseconds of WebKit's identity check alone (run
# and timed just before each uid sample's click: identity_ms, identity_passed per record;
# identity_samples_ms, identity_ms_median, identity_ms_max per page) and of the whole click at the ref
# (click_ms; click_samples_ms, click_ms_median, click_ms_max).
#
# Not measured here: the point route's dispatch guard. The recorder stops every event before the guard
# sees it; a click the guard would have stopped lands outside the element, so it shows up as a miss.
#
# Output: JSON (schema 2: git_sha, seed, sample, route, route_ran, corpus, safety counts, the gated
# per-page rows with run plain or prepared and their preparation evidence, overall, and as_is with
# its own rows and overall) in harness/results/refs/<UTC timestamp>.json (or --out), and a table on
# stdout. Exit 0 when every gated page's hit rate is at least 95%; 1 when any is below; 2 on usage or
# setup failure (unknown corpus or route, build, corpus server, a page that would not load, prepare
# or read, on nsevent a tab that would not go live in its parked host window or no native menu
# gate); 3 when a window of the driver could be seen on screen (it stops at once). The as-is runs
# never change the exit status. thresholds.json reads only --route spi results, so an nsevent run
# changes no gate.
#
# Silent and invisible: windowless views (on nsevent, the session's host window parked off every
# display at alpha 0) with the product's native popup suppression, beep suppression, activation
# policy prohibited, a loopback-only content rule list. The driver's guard (RunGuard, every 100 ms
# and at every sample) exits 3 on any window of the driver the window server lists on screen,
# below the status bar level and not transparent, wherever it is: the parked live window (alpha 0)
# never counts, as in the app's own_windows_on_display and the gate. Needs no app and no app lock.
# Starts the corpus server if it is not running and stops it again at exit.
#
# Interrupting: SIGINT, SIGTERM or SIGHUP stop the driver at once (SIGTERM, SIGKILL after 5 s) and then
# the corpus server, and write nothing (exit 130, 143, 129). Killed outright (SIGKILL), the script
# cannot clean up: the driver notices within 100 ms that its parent is gone and exits, and the next
# run of this script stops the corpus server the killed run started.
zmodload zsh/datetime
set -uo pipefail

root=${0:A:h:h}
source $root/harness/lib/common.zsh

corpus=local
route=""
sample=20
seed=1
out=""
print_json=0
while (( $# )); do
  case $1 in
    --corpus) corpus=${2:-}; shift 2 ;;
    --route) route=${2:-}; shift 2 ;;
    --sample) sample=${2:-}; [[ $sample == <1-> ]] || { print -u2 "refs.zsh: --sample needs a positive integer"; exit 2 }; shift 2 ;;
    --seed) seed=${2:-}; [[ $seed == <0-> ]] || { print -u2 "refs.zsh: --seed needs a non-negative integer"; exit 2 }; shift 2 ;;
    --out) out=${2:?}; shift 2 ;;
    --json) print_json=1; shift ;;
    -h|--help) sed -n '2,/^zmodload/p' ${0:A} | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) print -u2 "refs.zsh: unknown argument $1"; exit 2 ;;
  esac
done

[[ $corpus == local ]] || { print -u2 "refs.zsh: unknown corpus '$corpus' (only 'local', the replayed pages of harness/corpus)"; exit 2 }
case $route in
  js|spi|nsevent) ;;
  "") print -u2 "refs.zsh: --route js|spi|nsevent is required"; exit 2 ;;
  *) print -u2 "refs.zsh: unknown route '$route' (js, spi or nsevent)"; exit 2 ;;
esac

stamp=$(date -u +%Y%m%dT%H%M%SZ)
[[ -n $out ]] || out=$root/harness/results/refs/$stamp.json
mkdir -p ${out:h} $root/build/harness/refs
work=$root/build/harness/refs/run.$$
# Scratch files of earlier runs that were killed outright.
for stale in $root/build/harness/refs/run.<->.*(N); do
  stale_pid=${${stale:t}#run.}; stale_pid=${stale_pid%%.*}
  kill -0 $stale_pid 2>/dev/null || rm -f $stale
done

corpus_started=0
child=0
caffeinated=0
owner_file=$root/build/harness/refs/corpus-owner
server_pid_file=$root/build/harness/corpus/server.pid

# Stops the running child (the build or the driver): SIGTERM, then SIGKILL after 5 s.
stop_child() {
  (( child )) || return 0
  kill -TERM $child 2>/dev/null
  local tries=0
  while kill -0 $child 2>/dev/null && (( tries++ < 50 )); do sleep 0.1; done
  kill -KILL $child 2>/dev/null
  wait $child 2>/dev/null
  child=0
}
cleanup() {
  stop_child
  (( caffeinated )) && kill $caffeinated 2>/dev/null
  caffeinated=0
  if (( corpus_started )); then
    $root/harness/corpus/serve.zsh --stop >/dev/null 2>&1
    rm -f $owner_file
  fi
  corpus_started=0
  rm -f $work.*(N)
}
trap cleanup EXIT
trap 'print -u2 "refs.zsh: interrupted; stopping the driver and the corpus server. Nothing was written."; exit 130' INT
trap 'print -u2 "refs.zsh: terminated; stopping the driver and the corpus server. Nothing was written."; exit 143' TERM
trap 'exit 129' HUP

# Runs a command in the background and waits for it. zsh runs a trap only once a foreground child has exited, so a
# signal sent during a foreground run would wait for the whole run; `wait` returns at once instead, and the trap stops
# the child (cleanup, stop_child) before it stops the server.
run_child() {
  "$@" &
  child=$!
  wait $child
  local child_status=$?
  child=0
  return $child_status
}

if ! run_child $root/scripts/swiftpm.zsh build --product offstage-refs >$work.build 2>&1; then
  cp $work.build $root/build/harness/refs/last-build.log
  grep -E 'error' $work.build | head -20 >&2
  print -u2 "refs.zsh: the driver did not build (log: build/harness/refs/last-build.log)"
  exit 2
fi
driver=$root/build/swiftpm/release/offstage-refs
[[ -x $driver ]] || { print -u2 "refs.zsh: missing $driver after the build"; exit 2 }

# A run killed outright (SIGKILL) cannot stop the corpus server it started. Its owner file names its pid and the
# server's; when that run is gone and the same server is still up, this run adopts it and stops it at exit.
adopt=0
if [[ -f $owner_file && -f $server_pid_file ]]; then
  read -r owner owned_server <$owner_file
  [[ -n ${owner:-} ]] && ! kill -0 $owner 2>/dev/null && [[ ${owned_server:-} == "$(<$server_pid_file)" ]] && adopt=1
fi
if ! $root/harness/corpus/serve.zsh --start >$work.serve 2>&1; then
  cat $work.serve >&2; exit 2
fi
if ! grep -q 'already running' $work.serve || (( adopt )); then
  corpus_started=1
  print -r -- "$$ $(<$server_pid_file)" >$owner_file
fi
$root/harness/corpus/serve.zsh --urls >$work.pages || { print -u2 "refs.zsh: could not list the corpus pages"; exit 2 }

git_sha=$(harness_git_sha $root harness/refs.zsh harness/corpus/pages.json Sources)
# The driver is this shell's own child, so it can see this shell go away (it exits if killed outright, RunGuard), and
# caffeinate only holds an idle-sleep assertion until it exits (-w).
$driver --pages $work.pages --prepare $root/harness/corpus/pages.json --route $route --sample $sample --seed $seed --corpus $corpus \
  --git-sha $git_sha --timestamp $stamp --out $out &
child=$!
caffeinate -i -w $child &
caffeinated=$!
wait $child
measure_status=$?
child=0
cleanup
(( print_json )) && [[ -f $out ]] && cat $out
[[ -f $out ]] && print "refs: wrote ${out#$root/}"
exit $measure_status
