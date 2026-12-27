#!/bin/zsh
# Runs every fixture case in a hidden WKWebView and compares each observed
# report with cases.json. Prints reports=N/N and a PASS/FAIL table, writes
# harness/results/fixtures/<timestamp>.json, exits 0 only if every case matches.
#
# Environment: FIXTURE_CASES (alternate manifest), FIXTURE_MODE (hosting mode,
# default offscreen-noocclusion; windowless also works but changes liveness),
# FIXTURE_PORT1 / FIXTURE_PORT2 (see serve.zsh), FIXTURE_BATCH (cases per driver
# process; default 0 = all in one process). Exits 5 if any case would have opened native UI.
set -uo pipefail
zmodload zsh/datetime

fixtures_dir=${0:A:h}
harness_dir=${fixtures_dir:h}
root=${harness_dir:h}
source $harness_dir/lib/common.zsh

cases=${FIXTURE_CASES:-$fixtures_dir/cases.json}
mode=${FIXTURE_MODE:-offscreen-noocclusion}
port1=${FIXTURE_PORT1:-18461}
port2=${FIXTURE_PORT2:-18462}
origins=http://127.0.0.1:$port1,http://localhost:$port2
work_dir=$root/build/harness/fixtures
results_dir=$harness_dir/results/fixtures
timestamp=$(strftime '%Y%m%dT%H%M%S' $EPOCHSECONDS)
driver_out=$work_dir/driver-out-$timestamp.json
mkdir -p $work_dir $results_dir

started_server=0
if [[ ! -f $work_dir/server.pid ]] || ! kill -0 "$(<$work_dir/server.pid)" 2>/dev/null; then
  $fixtures_dir/serve.zsh --start || { print -u2 "selftest: server failed to start"; exit 1 }
  started_server=1
fi
cleanup() { (( started_server )) && $fixtures_dir/serve.zsh --stop >/dev/null }
trap cleanup EXIT

$fixtures_dir/build-driver.zsh >$work_dir/build.log 2>&1 || { tail -20 $work_dir/build.log; print -u2 "selftest: driver build failed"; exit 1 }

# One process runs every case. It once hung after 63 page loads because each closed host
# window stayed listed by the window server (the close animation kept it; ofs-bls), so the
# driver now sets animationBehavior = .none and audits for leftover host windows after every
# case (exit 6 on a leak). FIXTURE_BATCH=N still splits the run into processes of N cases.
case_ids=(${(f)"$(python3 -I -c 'import json,sys; print("\n".join(c["id"] for c in json.load(open(sys.argv[1]))["cases"]))' $cases)"})
batch_size=${FIXTURE_BATCH:-0}
(( batch_size > 0 )) || batch_size=${#case_ids}
: >$work_dir/driver.log
batch_outputs=()
for (( first = 1; first <= ${#case_ids}; first += batch_size )); do
  batch=(${case_ids[$first,$((first + batch_size - 1))]})
  batch_out=$work_dir/driver-out-$timestamp-$first.json
  $work_dir/fixture-driver --cases $cases --origins $origins --mode $mode --only ${(j:,:)batch} \
    --out $batch_out 2>>$work_dir/driver.log
  driver_exit=$?
  if (( driver_exit == 5 )); then
    # Something would have opened UI (a visible window, a menu, a popover): the run stopped there.
    tail -5 $work_dir/driver.log; print -u2 "selftest: aborted, native UI would have opened (exit 5)"; exit 5
  elif (( driver_exit != 0 )); then
    tail -20 $work_dir/driver.log; print -u2 "selftest: driver failed (exit $driver_exit; 6 = a host window leaked)"; exit 1
  fi
  batch_outputs+=($batch_out)
done
python3 -I -c '
import json, sys
parts = [json.load(open(path)) for path in sys.argv[2:]]
merged = dict(parts[0], cases=[case for part in parts for case in part["cases"]])
json.dump(merged, open(sys.argv[1], "w"), indent=1, sort_keys=True)
' $driver_out $batch_outputs

git_sha=$(harness_git_sha $root harness/fixtures harness/lib/hidden-input harness/lib/spi \
  Sources/WebKitEngine/NativePopupSuppression.swift Sources/SPIGuard/PopupMenuGate.swift Sources/SPIGuard/PopoverGate.swift)
python3 -I $fixtures_dir/compare.py $cases $driver_out $results_dir/$timestamp.json \
  $git_sha $(harness_macos_build) $(strftime '%Y-%m-%dT%H:%M:%S%z' $EPOCHSECONDS) $mode
exit_code=$?
print "results: $results_dir/$timestamp.json"
exit $exit_code
