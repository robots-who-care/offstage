#!/bin/zsh
# The input-and-invisibility gate: does an unseen WKWebView still take trusted
# input without stealing focus or showing a window? See gate/README.md.
#
#   harness/gate.zsh --quick           1 rep, must finish in <= 300 s (post-macOS-update check)
#   harness/gate.zsh --repeat N        N reps of the same matrix, no time limit; flaky cells fail
#   harness/gate.zsh --target app --quick  (or --bundle; or --repeat N) the cases inside the signed, launchd-started
#                                      build/Offstage.app, every step through the product's own engine and input
#                                      router (ofs-vhe.21); hold the app lock around it (see gate/bundle-host.zsh):
#                                      lockf -t 1800 build/offstage-app.lock harness/gate.zsh --target app --quick
#   ... --target app --with-nsevent    adds the product's NSEvent route cells (ofs-5uz.3)
#   OFFSTAGE_SPI_DISABLE=sel[,sel] ... stub selectors/classes to prove the gate goes red (with --target app: the run's
#                                      own engine in the app only, sent in the request; never the app's environment)
#   OFFSTAGE_TEST_SILENT_SOUND=1 ... --target app   proves the sound invariant can fail, silently: before the first
#                                      pass the app plays a system sound of all-zero samples (offstage-mcp
#                                      --dev-silent-sound, dev-signed apps only), one request nobody hears; if the
#                                      server's log then holds no request from an Offstage process, the run is red
#                                      and says it showed nothing
#
# The sound invariant (ofs-285.15): after the run, any request the system sound server logged from an Offstage process
# since the run started (the app, offstage-gate, any offstage-* tool, by name or by the pids the script knows) turns the
# gate red, naming its time, pid, name and actionID (harness/lib/python/sound_requests.py). The app is started by
# launchd, so no sound interposer can guard it; the server's log is the evidence.
#
# With --target app the app's system notifications of the waits on the person (ofs-ml8.5) are turned off for the run
# through `offstage-mcp --dev-notifications off` before the first pass and again before any pass in a new app process;
# a run that cannot confirm it stops (exit 2). See gate/bundle-host.zsh.
#
# Exit codes: 0 green, 1 red (failing/flaky cells, steals, visible windows, sound requests), 2 usage or unimplemented.
zmodload zsh/datetime
set -uo pipefail

harness_dir=${0:A:h}
root=${harness_dir:h}
gate_dir=$harness_dir/gate
binary=$root/build/harness/gate/offstage-gate
fixture=$gate_dir/fixture/input.html
source $harness_dir/lib/common.zsh

readonly quick_budget_seconds=300
readonly dwell_cap_seconds=120

usage() {
  print -u2 "usage: gate.zsh --quick | --repeat N
  --quick       1 rep of the quick matrix; fails if it runs past ${quick_budget_seconds}s
  --repeat N    N reps of the same matrix, no time limit; exits 1 if any cell is flaky
  --bundle, --target app   run the product cells inside build/Offstage.app (dev-signed bundle, see gate/README.md):
                           the product's hosting modes (hidden, live) x the production SPI driver
                           (route production-spi), every step through WebKitEngine.perform
  --with-nsevent           with --target app: also run the product's NSEvent route cells (route production-nsevent,
                           ofs-5uz.3): live hosting, the session pinned to the production NSEventInputDriver with the
                           interaction SPI treated as missing, and a dwell variant (hidden until suspended, then live)
environment:
  OFFSTAGE_SPI_DISABLE=<selector>[,<selector>...]   treat these SPI as unavailable"
}

mode=""
target=binary
with_nsevent=0
reps=1
while (( $# )); do
  case $1 in
    --quick) mode=quick ;;
    --repeat) shift; [[ ${1:-} == <1-> ]] || { usage; exit 2 }; mode=repeat; reps=$1 ;;
    --bundle) target=bundle ;;
    --with-nsevent) with_nsevent=1 ;;
    --target) shift; [[ ${1:-} == app ]] || { usage; exit 2 }; target=bundle ;;
    -h|--help) usage; exit 0 ;;
    *) print -u2 "gate.zsh: unknown argument $1"; usage; exit 2 ;;
  esac
  shift
done
[[ -n $mode ]] || { usage; exit 2 }
silent_sound=${OFFSTAGE_TEST_SILENT_SOUND:-0}
if [[ $silent_sound == 1 && $target != bundle ]]; then
  print -u2 "gate.zsh: OFFSTAGE_TEST_SILENT_SOUND=1 needs --target app (the hook is the app's)"
  exit 2
fi

# The matrix. Fields: label|modes|routes|policy|dwell(0/1)|extra flags.
# nsevent-key needs a window, so windowless appears only with the spi route.
# Offscreen with occlusion detection off never suspends, so it has no dwell cell.
matrix=(
  "spi|windowless,offscreen,offscreen-noocclusion|spi|none|0|"
  "nsevent|offscreen,offscreen-noocclusion|nsevent-key|none|0|--force-active-app"
  "dwell-spi|windowless,offscreen|spi|suspend|1|"
  "dwell-nsevent|offscreen|nsevent-key|suspend|1|--force-active-app"
)

# The app target (ofs-vhe.21): every cell drives the product. Rows are the product's hosting modes for hidden sessions
# (hidden: no window; live: a parked window with occlusion off); the route is the production SPI driver. The product
# keeps WebKit's .suspend policy, so the policy field only says so. Live pages report themselves visible and never
# suspend, so only hidden has a dwell cell. The spike's offscreen (occlusion on) mode has no product equivalent and
# runs only in the binary target. --with-nsevent adds the product's NSEvent route (ofs-5uz.3), which needs the live host
# window, so its rows are live only; its dwell cell dwells hidden until the page suspends, then goes live for the input.
# The gate's own nsevent-key cells (spike 1's driver, an app-global override) run only in the binary target.
if [[ $target == bundle ]]; then
  product_matrix=(
    "production-spi|hidden,live|production-spi|product|0|--product"
    "dwell-production-spi|hidden|production-spi|product|1|--product"
  )
  (( with_nsevent )) && product_matrix+=(
    "production-nsevent|live|production-nsevent|product|0|--product"
    "dwell-production-nsevent|live|production-nsevent|product|1|--product"
  )
  matrix=($product_matrix)
fi

start=$EPOCHREALTIME
# The pids of this run's Offstage processes, for the sound invariant: the gate binary's passes, the app's launchd pid
# (bundle-host.zsh adds each one it checks). The invariant also matches them by name.
sound_pids=()
timestamp=$(date -u +%Y%m%dT%H%M%SZ)
suffix=""
[[ $target == bundle ]] && suffix="-bundle"
raw_dir=$root/build/harness/gate/raw/$timestamp-$mode$suffix
results_dir=$harness_dir/results/gate
mkdir -p $raw_dir $results_dir

if [[ $target == bundle ]]; then
  source $gate_dir/bundle-host.zsh
  bundle_prepare
  trap bundle_stop_app EXIT
  if [[ $silent_sound == 1 ]]; then
    # One inaudible request from the app, so the sound invariant below must turn the gate red.
    silent_reply=$($bundle_helper --dev-silent-sound 2>>$raw_dir/stderr.log)
    [[ $silent_reply == *'"played":true'* ]] || { print -u2 "gate.zsh: the silent sound hook refused: $silent_reply"; exit 2 }
    print "OFFSTAGE_TEST_SILENT_SOUND=1: the app played a silent system sound: $silent_reply"
    # summarize.py requires this request in the sound server's reading, or says the run showed nothing.
    print -r -- "$silent_reply" >$raw_dir/silent-sound.json
  fi
else
  $gate_dir/build.zsh || { print -u2 "gate.zsh: build failed"; exit 2 }
fi

# run_pass <outfile> <timeout seconds> <binary args...>: runs one process and kills it at the timeout.
run_pass() {
  local out=$1 limit=$2; shift 2
  $binary --fixture $fixture --out $out "$@" 2>>$raw_dir/stderr.log &
  local pid=$! deadline=$(( EPOCHREALTIME + limit ))
  sound_pids+=($pid)
  while kill -0 $pid 2>/dev/null; do
    if (( EPOCHREALTIME > deadline )); then
      print -u2 "gate.zsh: pass timed out after ${limit}s; killing $pid"
      kill -9 $pid 2>/dev/null
      break
    fi
    sleep 0.5
  done
  wait $pid 2>/dev/null
}

pass_specs=()
for (( rep = 1; rep <= reps; rep++ )); do
  for line in $matrix; do
    fields=("${(@s:|:)line}")
    label=$fields[1] modes=$fields[2] routes=$fields[3] policy=$fields[4] dwell=$fields[5]
    extra=(${=fields[6]:-})
    out=$raw_dir/rep$rep-$label.json
    args=(--extended --policy $policy --modes $modes --routes $routes $extra)
    (( dwell )) && args+=(--dwell-cap-seconds $dwell_cap_seconds)
    # Inside the app the gate's own SPI calls take the disable list as a flag: launchd started the app without it.
    [[ $target == bundle && -n ${OFFSTAGE_SPI_DISABLE:-} ]] && args+=(--spi-disable $OFFSTAGE_SPI_DISABLE)
    limit=$(( dwell ? dwell_cap_seconds * 3 + 60 : 120 ))
    if [[ $mode == quick ]]; then
      remaining=$(( quick_budget_seconds - (EPOCHREALTIME - start) ))
      (( remaining < limit )) && limit=$(( remaining > 5 ? remaining : 5 ))
    fi
    print "== rep $rep/$reps pass $label"
    if [[ $target == bundle ]]; then bundle_run_pass $out $limit $args; else run_pass $out $limit $args; fi
    pass_specs+=(--pass "$rep|$label|$out|$modes|$routes|$dwell")
  done
done

[[ $target == bundle ]] && bundle_read_status $raw_dir/status-after.json
# The sound invariant: the sound server's requests from Offstage processes since the run started.
sound_file=$raw_dir/sound-requests.json
sound_pid_args=()
for sound_pid in ${(u)sound_pids}; do sound_pid_args+=(--pid $sound_pid); done
python3 -B -I $harness_dir/lib/python/sound_requests.py --since $start --json $sound_pid_args >$sound_file 2>>$raw_dir/stderr.log
[[ -s $sound_file ]] || print '{"error": "sound_requests.py wrote nothing (see stderr.log)"}' >$sound_file
elapsed=$(( EPOCHREALTIME - start ))
out_file=$results_dir/$timestamp-$mode$suffix.json
meta_file=$raw_dir/meta.json
nsevent_cells_run=True
[[ $target == bundle ]] && (( ! with_nsevent )) && nsevent_cells_run=False
bundle_json=None same_process=None   # Python literals: the heredoc below is Python
# Which code sends the input: the product's own engine (--target app) or the gate's copies of spike 1's drivers.
input_driver=gate
sha_paths=(harness/gate.zsh harness/gate harness/lib)
gate_own_steps='["every step: the binary target runs spike 1\u0027s drivers (SPIGate, InputRoutes), not the product"]'
if [[ $target == bundle ]]; then
  bundle_json=$(<$bundle_meta_file)
  bundle_still_same_process && same_process=True || same_process=False
  input_driver=production
  sha_paths+=(Sources Package.swift)
  gate_own_steps='[]'
fi
# Who sends the nsevent cells' input: the product's NSEventInputDriver (--target app --with-nsevent) or spike 1's.
nsevent_driver='"gate: spike 1\u0027s NSEventDriver with the binary\u0027s app-global active-app override"'
[[ $target == bundle ]] && nsevent_driver='"production: NSEventInputDriver through the product link (route production-nsevent, ofs-5uz.3)"'
[[ $target == bundle ]] && (( ! with_nsevent )) && nsevent_driver=None
python3 -I - $meta_file $raw_dir <<PY
import json, os, sys

def app_counters(raw_dir):
    """The app's counters before the first pass and after the last (offstage-mcp status --json, app.counters)."""
    readings = {}
    for name in ("before", "after"):
        path = os.path.join(raw_dir, f"status-{name}.json")
        try:
            app = json.load(open(path))["app"]
            readings[name] = app["counters"]
            readings[f"pid_{name}"] = app["pid"]
        except (OSError, ValueError, KeyError, TypeError) as error:
            return {"error": f"status-{name}.json: {error}"}
    readings["same_process"] = readings["pid_before"] == readings["pid_after"] and "$same_process" != "False"
    readings["source"] = "offstage-mcp status --json, app.counters, before the first pass and after the last"
    return readings

def silent_sound(raw_dir):
    """The app's answer to OFFSTAGE_TEST_SILENT_SOUND=1's dev-silent-sound, {"played": true, "sound_id": N}."""
    text = open(os.path.join(raw_dir, "silent-sound.json")).read()
    try:
        return json.loads(text)
    except ValueError:
        return {"played": True, "raw": text.strip()}

json.dump({
    "git_sha": "$(harness_git_sha $root $sha_paths)",
    "macos_build": "$(harness_macos_build)",
    "webkit_version": "$(harness_webkit_version)",
    "timestamp": "$timestamp",
    "mode": "$mode",
    "target": "$target",
    "input_driver": "$input_driver",
    "gate_own_spi_steps": json.loads('$gate_own_steps'),
    "nsevent_cells_run": $nsevent_cells_run,
    "nsevent_driver": $nsevent_driver,
    "bundle": $bundle_json,
    "bundle_same_process_at_end": $same_process,
    "reps": $reps,
    "elapsed_seconds": round($elapsed, 1),
    "spi_disable": "${OFFSTAGE_SPI_DISABLE:-}",
    "raw_dir": "${raw_dir#$root/}",
    **({"app_counters": app_counters(sys.argv[2])} if "$target" == "bundle" else {}),
    "sound_requests": json.load(open(os.path.join(sys.argv[2], "sound-requests.json"))),
    "silent_sound_hook_fired": "$silent_sound" == "1",
    **({"silent_sound": silent_sound(sys.argv[2])} if "$silent_sound" == "1" else {}),
}, open(sys.argv[1], "w"))
PY

python3 -I $gate_dir/summarize.py --meta $meta_file --out $out_file $pass_specs
gate_status=$?
cp $out_file $results_dir/latest$suffix.json

elapsed=$(( EPOCHREALTIME - start ))
printf "elapsed: %.1fs  results: %s\n" $elapsed ${out_file#$root/}
if [[ $mode == quick ]] && (( elapsed > quick_budget_seconds )); then
  print -u2 "gate.zsh: quick gate exceeded ${quick_budget_seconds}s budget"
  gate_status=1
fi
exit $gate_status
