#!/bin/zsh
# Single entry point for Offstage benchmarks. See harness/bench.md.
set -euo pipefail
zmodload zsh/datetime

# Python bytecode files inside harness/bench-app would change the content hash that dates a result.
export PYTHONDONTWRITEBYTECODE=1

# bench.js shells out to sysctl (/usr/sbin); a minimal PATH would lose it.
path=(/usr/bin /bin /usr/sbin /sbin /opt/homebrew/bin $path)

original_arguments=("$@")
harness_dir=${0:A:h}
root=${harness_dir:h}
source $harness_dir/lib/common.zsh
source $root/scripts/lib/app-lock.zsh
native_dir=$harness_dir/bench-native
corpus_dir=$harness_dir/corpus
bench_bin=$root/build/bench-native/memory-bench
disclaim_bin=$root/build/bench-native/disclaim
app_bench_dir=$harness_dir/bench-app
window_probe=$root/build/harness/e2e-probe
window_probe_source=$harness_dir/lib/swift/E2EProbe.swift
pw_dir=$harness_dir/playwright
browsers=${OFFSTAGE_PLAYWRIGHT_BROWSERS:-$HOME/Library/Caches/offstage/ms-playwright}

engines_arg=playwright,native-suspend,native-none,native-active
reps=3
scenarios_arg=""
idle_ms=120000
out_dir=""
corpus=live
corpus_given=0
target=spike
trials=20
routes=spi,script
dwell_s=90

usage() {
  print -u2 "usage: bench.zsh [--engines list] [--reps N] [--scenario list] [--idle-ms N]"
  print -u2 "                 [--out dir] [--corpus live|local] [--target spike|app]"
  print -u2 "                 [--trials N] [--routes list] [--dwell-s N]"
  print -u2 "  --target app: the real host (build/Offstage.app) on --corpus local (the default for it); ignores --engines;"
  print -u2 "                with --reps 5 or more it writes median and spread into harness/thresholds.json"
  print -u2 "  --trials, --routes, --dwell-s: the app's wake and restore scenarios (harness/bench.md, ofs-3jg.1);"
  print -u2 "                they run in the first rep only, since --trials repeats them"
  exit 2
}

while (( $# )); do
  case $1 in
    --engines)  engines_arg=${2:?}; shift 2 ;;
    --reps)     reps=${2:?}; shift 2 ;;
    --scenario) scenarios_arg=${2:?}; shift 2 ;;
    --idle-ms)  idle_ms=${2:?}; shift 2 ;;
    --out)      out_dir=${2:?}; shift 2 ;;
    --corpus)   corpus=${2:?}; corpus_given=1; shift 2 ;;
    --target)   target=${2:?}; shift 2 ;;
    --trials)   trials=${2:?}; shift 2 ;;
    --routes)   routes=${2:?}; shift 2 ;;
    --dwell-s)  dwell_s=${2:?}; shift 2 ;;
    -h|--help)  usage ;;
    *) print -u2 "unknown option $1"; usage ;;
  esac
done

[[ $corpus == live || $corpus == local ]] || { print -u2 "unknown corpus $corpus"; exit 2 }
# The real host runs on the local corpus only, so --target app takes it when no --corpus is given.
[[ $target == app ]] && (( ! corpus_given )) && corpus=local
[[ $target == app || $target == spike ]] || { print -u2 "unknown target $target"; exit 2 }
[[ $target == app && $corpus != local ]] && { print -u2 -- "--target app needs --corpus local"; exit 2 }
[[ $reps == <-> && $reps -ge 1 ]] || { print -u2 -- "--reps must be a positive integer"; exit 2 }
[[ $trials == <-> && $trials -ge 1 ]] || { print -u2 -- "--trials must be a positive integer"; exit 2 }
[[ $dwell_s == <-> && $dwell_s -ge 1 ]] || { print -u2 -- "--dwell-s must be a positive integer"; exit 2 }
for route in ${(s:,:)routes}; do
  [[ $route == (spi|script|nsevent) ]] || { print -u2 -- "--routes takes spi, script and nsevent"; exit 2 }
done

typeset -A native_flags=(
  native-suspend "--policy suspend"
  native-none    "--policy none"
  native-active  "--policy none --no-occlusion --no-timer-throttling --no-visibility-suppression"
)
native_scenarios=(cold cold_blank one three_ctx three_ctx_shared five_idle)
playwright_scenarios=(cold one three_ctx five_idle)
app_scenarios=(cold cold_blank one five_idle three_ctx five_sessions)
# The idle scenarios (ofs-3jg.1) run only when named: wake alone takes about 35 minutes.
app_named_scenarios=(unload_floor restore wake idle_windowless idle_offscreen five_idle_persistent three_ctx_persistent)
all_playwright=(pw-webkit pw-chromium-shell)

engines=()
[[ $target == app ]] && engines_arg=app
for e in ${(s:,:)engines_arg}; do
  case $e in
    playwright) engines+=($all_playwright) ;;
    pw-webkit|pw-chromium-shell|native-suspend|native-none|native-active|app) engines+=($e) ;;
    *) print -u2 "unknown engine $e"; exit 2 ;;
  esac
done
requested_scenarios=(${(s:,:)scenarios_arg})

# scenarios_for <engine>: requested scenarios the engine implements (all if none requested).
scenarios_for() {
  local -a supported
  if [[ $1 == pw-* ]]; then supported=($playwright_scenarios)
  elif [[ $1 == app ]]; then
    supported=($app_scenarios)
    (( ${#requested_scenarios} )) && supported+=($app_named_scenarios)
  else supported=($native_scenarios); fi
  (( ${#requested_scenarios} )) && print -l ${supported:*requested_scenarios} || print -l $supported
}

# The app bench starts, quits and registers the real app, so it takes the app lock first.
[[ $target == app ]] && hold_app_lock ${0:A} "${original_arguments[@]}"

[[ -n $out_dir ]] || out_dir=$harness_dir/results/bench/$(strftime %Y%m%d-%H%M%S $EPOCHSECONDS)
mkdir -p $out_dir/playwright
out_dir=${out_dir:A}

# Preconditions, checked before any benchmark time is spent.
if (( ${engines[(I)native-*]} )); then
  # Rebuild when a source is newer than the binary.
  native_sources=($native_dir/Sources/*.swift $native_dir/disclaim.c $native_dir/build.zsh
                  $harness_dir/lib/swift/AlertBeepSuppression.swift)
  needs_build=0
  [[ -x $bench_bin && -x $disclaim_bin ]] || needs_build=1
  for source_file in $native_sources; do [[ $source_file -nt $bench_bin ]] && needs_build=1; done
  if (( needs_build )); then
    print "building native bench binaries"
    $native_dir/build.zsh
  fi
fi
if [[ $target == app ]]; then
  [[ -x $root/build/Offstage.app/Contents/MacOS/offstage-mcp ]] || {
    print -u2 "missing build/Offstage.app; run scripts/bundle.zsh dev"; exit 1 }
  if [[ ! -x $window_probe || $window_probe_source -nt $window_probe ]]; then
    mkdir -p ${window_probe:h}
    nice -n 15 swiftc -O $window_probe_source -o $window_probe || { print -u2 "could not build the window probe"; exit 1 }
  fi
fi
if (( ${engines[(I)pw-*]} )); then
  [[ -d $pw_dir/node_modules/playwright ]] || { print -u2 "run $pw_dir/install.zsh first"; exit 1 }
  [[ -d $browsers/webkit-2405 && -d $browsers/chromium_headless_shell-1259 ]] || {
    print -u2 "browsers missing in $browsers; run $pw_dir/install.zsh"; exit 1 }
  # bench.js (unchanged) loads $S/webkit-benchmark/node_modules/playwright and
  # reads PLAYWRIGHT_BROWSERS_PATH; point both at the pinned install.
  shim=$root/build/bench-shim
  mkdir -p $shim
  ln -sfn $pw_dir $shim/webkit-benchmark
  export S=$shim
  export PLAYWRIGHT_BROWSERS_PATH=$browsers
fi
export IDLE_MS=$idle_ms
export OFFSTAGE_RUSAGE_TOOL=$harness_dir/lib/rusage_footprint.py

# The local corpus: a replay server for the recorded pages, started for this run only
# (an already-running one is reused and left running). Every engine gets the same URLs.
native_corpus_flags=()
corpus_started=0
corpus_port=${OFFSTAGE_CORPUS_PORT:-18770}
stop_app() {
  [[ $target == app ]] || return 0
  python3 -I $app_bench_dir/host_probe.py quit || print -u2 "warning: the app did not quit"
}
stop_corpus() {
  (( corpus_started )) || return 0
  $corpus_dir/serve.zsh --stats >$out_dir/corpus-stats.json 2>/dev/null || true
  python3 -I -c 'import json,sys; s=json.load(open(sys.argv[1])); print("corpus: %d requests, %d served, %d misses, %d unknown-host" % (s["requests"], s["served"], s["missCount"], s["unknownHostRequests"]))' \
    $out_dir/corpus-stats.json 2>/dev/null || true
  $corpus_dir/serve.zsh --stop || true
}
if [[ $corpus == local ]]; then
  [[ -f $corpus_dir/data/manifest.json ]] || { print -u2 "no recording; run $corpus_dir/record.zsh"; exit 1 }
  if ! curl -s -m 1 -o /dev/null http://127.0.0.1:$corpus_port/__corpus/pages; then corpus_started=1; fi
  trap 'stop_app; stop_corpus' EXIT
  $corpus_dir/serve.zsh --start --port $corpus_port
  $corpus_dir/serve.zsh --port $corpus_port --pages-file $out_dir/corpus-pages.json
  export OFFSTAGE_PAGES_FILE=$out_dir/corpus-pages.json
  native_corpus_flags=(--pages-file $OFFSTAGE_PAGES_FILE --audit-network)
fi

# corpus_meta: JSON describing the corpus in use (recording date, content hash), or {}.
corpus_meta() {
  [[ $corpus == local ]] || { print -r -- '{}'; return }
  python3 -I - $corpus_dir/data/manifest.json $corpus_port <<'PY'
import hashlib, json, sys
path, port = sys.argv[1:3]
manifest = json.load(open(path))
digest = hashlib.sha256(open(path, "rb").read()).hexdigest()[:16]
print(json.dumps({"manifest_sha256_16": digest, "recorded_at": manifest["recordedAt"], "recorder": manifest["recorder"],
                  "responses": len(manifest["entries"]), "hosts": len(manifest["hosts"]), "port": int(port),
                  "pages": [p["id"] for p in manifest["pages"]]}))
PY
}

write_meta() {
  local sha product_sha pw_version=none
  # The HEAD commit only when the benchmark sources are clean; otherwise a content hash.
  sha=$(harness_git_sha $root harness/bench.zsh harness/playwright harness/bench-native harness/bench-app harness/corpus)
  # What was measured: check.zsh warns when the product changed since (ofs-4cg).
  product_sha=$(harness_git_sha $root Sources Package.swift)
  [[ -f $pw_dir/node_modules/playwright/package.json ]] &&
    pw_version=$(node -p 'require(process.argv[1]).version' $pw_dir/node_modules/playwright/package.json)
  python3 -I - $out_dir/meta.json "$sha" "$product_sha" "$(sw_vers -buildVersion)" "$(strftime %Y-%m-%dT%H:%M:%S%z $EPOCHSECONDS)" \
    "$pw_version" "$(ls $browsers 2>/dev/null | paste -sd, -)" $reps $idle_ms "${(j:,:)engines}" \
    "${(j:,:)requested_scenarios}" $corpus $target "$(harness_webkit_version)" "$(corpus_meta)" \
    $trials $routes $dwell_s <<'PY'
import json, sys
a = sys.argv[1:]
keys = ["git_sha", "product_sha", "macos_build", "timestamp", "playwright_version", "playwright_browsers",
        "reps", "idle_ms", "engines", "scenarios", "corpus", "target", "webkit_version", "corpus_info",
        "trials", "routes", "dwell_s"]
vals = a[1:]
meta = dict(zip(keys, vals))
meta["reps"] = int(meta["reps"]); meta["idle_ms"] = int(meta["idle_ms"])
meta["trials"] = int(meta["trials"]); meta["dwell_s"] = int(meta["dwell_s"]); meta["routes"] = meta["routes"].split(",")
meta["engines"] = meta["engines"].split(","); meta["scenarios"] = [s for s in meta["scenarios"].split(",") if s] or "all"
meta["corpus_info"] = json.loads(meta["corpus_info"])
meta["playwright_browsers"] = [b for b in meta["playwright_browsers"].split(",") if b]
json.dump(meta, open(a[0], "w"), indent=2); print()
PY
}

run_native() {
  local engine=$1 rep=$2 scenario
  for scenario in $(scenarios_for $engine); do
    $disclaim_bin $bench_bin --engine $engine --scenario $scenario --rep $rep \
      --idle-ms $idle_ms --out $out_dir/native.jsonl \
      ${=native_flags[$engine]} $native_corpus_flags --launch-epoch $EPOCHREALTIME
    print "$engine $scenario $rep done"
  done
}

run_app() {
  local rep=$1 scenario status_code
  for scenario in $(scenarios_for app); do
    # --trials is the repetition of wake and restore, so they run in the first rep only.
    if [[ $scenario == (wake|restore) ]] && (( rep > 1 )); then continue; fi
    status_code=0
    python3 -I $app_bench_dir/bench_app.py --scenario $scenario --rep $rep --idle-ms $idle_ms \
      --out $out_dir/native.jsonl --pages-file $OFFSTAGE_PAGES_FILE --audit-network \
      --blank-url http://blank.localhost:$corpus_port/__corpus/blank \
      --trials $trials --routes $routes --dwell-s $dwell_s || status_code=$?
    (( status_code == 0 )) || { print -u2 "app $scenario $rep FAILED (exit $status_code)"; exit $status_code }
    print "app $scenario $rep done"
  done
}

run_playwright() {
  local engine=${1#pw-} rep=$2 scenario
  for scenario in $(scenarios_for $1); do
    (cd $out_dir/playwright && node $pw_dir/bench.js $engine $scenario $rep) | tee -a $out_dir/run.log
  done
}

load_start=$(sysctl -n vm.loadavg)
# What the wake and restore results are dated by: the product's sources at the start of the run (the idle source's
# sha_paths in harness/thresholds.json).
sources_sha=$(harness_git_sha $root Sources)
write_meta
print "bench: engines=${engines} reps=$reps idle_ms=$idle_ms out=$out_dir"
caffeinate -i -w $$ &

count=${#engines}
for rep in {1..$reps}; do
  for offset in {0..$(( count - 1 ))}; do
    engine=${engines[$(( (offset + rep - 1) % count + 1 ))]}
    if [[ $engine == pw-* ]]; then run_playwright $engine $rep
    elif [[ $engine == app ]]; then run_app $rep
    else run_native $engine $rep; fi
  done
done
if grep -q " FAIL " $out_dir/run.log 2>/dev/null; then
  print -u2 "BENCH FAILED: scenarios reported FAIL, see $out_dir/run.log"
  exit 1
fi
if [[ $target == app ]]; then
  python3 -I $app_bench_dir/summarize_app.py $out_dir --load-start "$load_start" || exit $?
  # Wake, restore, the unload floor and the paired rows (ofs-3jg.1); the wake and restore results check.zsh judges are
  # dated by the product's sources, as the idle source's sha_paths say.
  python3 -I $app_bench_dir/summarize_latency.py $out_dir --idle-dir ${OFFSTAGE_IDLE_RESULTS:-$harness_dir/results/idle} \
    --git-sha "$sources_sha" || exit $?
  if (( reps >= 5 )); then
    python3 -I $app_bench_dir/update_thresholds.py $out_dir $harness_dir/thresholds.json || exit $?
  else
    print "thresholds.json untouched: --reps $reps is below the 5 that set a baseline"
  fi
fi
print "BENCH DONE $out_dir"
