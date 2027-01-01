#!/bin/zsh
# Functions for `harness/gate.zsh --bundle`: run the gate's cases inside the signed, launchd-started
# Offstage app (ofs-faf.21). Source it; do not run it.
#
# The app and its launchd label are shared with every other check on this Mac, so the caller holds
# the lock for the whole run:
#   lockf -t 1800 build/offstage-app.lock harness/gate.zsh --bundle --quick
#
# Needs: $root, $gate_dir, $fixture, $raw_dir (set by gate.zsh). Sets: $bundle_meta_file.
#
# How it works: gate/build.zsh --dylib builds the gate's own sources (everything but its main.swift)
# into a dylib; it is signed with the app's identity; offstage-mcp --dev-gate sends the app a
# `dev-gate-run=` command over the Mach service; the app (Apple Development builds only, see
# Sources/Offstage/DevGateHook.swift) loads the dylib, hands it a product link to the app's own engine
# (Sources/Offstage/DevGateProduct.swift, ofs-vhe.21) and runs the matrix on its own main thread.
# Results land in the same raw JSON files the standalone binary writes.

readonly bundle_app=$root/build/Offstage.app
readonly bundle_helper=$bundle_app/Contents/MacOS/offstage-mcp
readonly bundle_dylib=$root/build/harness/gate/offstage-gate.dylib
bundle_label=""
bundle_pid=""
bundle_meta_file=""
bundle_notifications_pid=""

bundle_fail() { print -u2 "gate.zsh --bundle: $1"; exit 2 }

# The app's signing facts, from codesign, as "key=value" lines.
bundle_signing_facts() {
  codesign -dvv $1 2>&1 | rg '^(Identifier|TeamIdentifier|Authority)='
}

bundle_job_pid() {
  launchctl print gui/$(id -u)/$bundle_label 2>/dev/null | awk '$1 == "pid" && $2 == "=" {print $3; exit}'
}

# Stops the app if it is running, so the next connection starts the build on disk. Waits for exit.
bundle_stop_app() {
  [[ -n $bundle_label ]] || return 0
  launchctl kill SIGTERM gui/$(id -u)/$bundle_label 2>/dev/null
  local waited=0
  while [[ -n $(bundle_job_pid) ]] && (( waited < 40 )); do sleep 0.25; (( waited++ )); done
}

# bundle_notifications_off <why>: turns the app's system notifications off for the run (ofs-ml8.5) through the dev hook
# `offstage-mcp --dev-notifications off`, so no wait on the person posts a notification and the permission is never asked.
# The opt-out lives in the app's memory: a new app process posts again, so every pass checks the pid first. It fails safe:
# unless the app answers "posting":"off_for_tests" from the same process before and after, the run stops (exit 2) before
# another pass. At the end the trap stops the app, and the next process posts again. A failure stops the app too (the
# first check runs before gate.zsh sets that trap): an `off` that took without a confirmation, or in a process that took
# launchd's place meanwhile, would otherwise leave the person's app silent until it quits.
bundle_notifications_off() {
  local attempt before after reply
  for attempt in 1 2; do
    before=$(bundle_job_pid)
    reply=$($bundle_helper --dev-notifications off 2>>$raw_dir/stderr.log)
    after=$(bundle_job_pid)
    if [[ $reply != *'"posting":"off_for_tests"'* ]]; then
      bundle_stop_app
      bundle_fail "the app did not confirm that its notifications are off for the run ($1): ${reply:-no answer} (see $raw_dir/stderr.log); no pass runs without it, and the app was stopped"
    fi
    if [[ -n $after && $before == $after ]]; then
      bundle_notifications_pid=$after
      return 0
    fi
  done
  bundle_stop_app
  bundle_fail "the app restarted while its notifications were turned off ($1); no pass runs without the opt-out, and the app was stopped"
}

# Builds and signs the dylib, restarts the app from the bundle on disk and proves it is the
# launchd-started process of that bundle.
bundle_prepare() {
  [[ -x $bundle_helper ]] || bundle_fail "missing $bundle_app; run scripts/bundle.zsh dev"
  bundle_label=$($bundle_helper --identifiers | jq -r .launchAgentLabel)
  local app_facts; app_facts=$(bundle_signing_facts $bundle_app)
  [[ $app_facts == *"Authority=Apple Development"* ]] \
    || bundle_fail "$bundle_app is not Apple Development signed (dev hooks fail closed); run scripts/bundle.zsh dev"

  $gate_dir/build.zsh --dylib || bundle_fail "dylib build failed"
  local identity; identity=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
  [[ -n $identity ]] || bundle_fail "no Apple Development identity to sign the dylib"
  codesign --force --sign $identity --timestamp=none $bundle_dylib 2>/dev/null || bundle_fail "cannot sign the dylib"
  local dylib_facts; dylib_facts=$(bundle_signing_facts $bundle_dylib)
  [[ ${(M)${(f)app_facts}:#TeamIdentifier=*} == ${(M)${(f)dylib_facts}:#TeamIdentifier=*} ]] \
    || bundle_fail "the dylib's team differs from the app's"

  bundle_stop_app
  $bundle_app/Contents/MacOS/Offstage --register >$raw_dir/register.json 2>>$raw_dir/stderr.log \
    || bundle_fail "Offstage --register failed (see $raw_dir/stderr.log)"
  # Any connection starts the app through launchd; the first one may wait out launchd's 10 s throttle.
  $bundle_helper --dev-gate dev-gate-status >$raw_dir/first-status.json 2>>$raw_dir/stderr.log \
    || bundle_fail "the app did not answer (see $raw_dir/stderr.log)"
  bundle_check_launchd_started
  bundle_notifications_off "start of the run"
  bundle_record_meta "$app_facts" "$dylib_facts"
  bundle_read_status $raw_dir/status-before.json
}

# bundle_read_status <outfile>: the app's status as `offstage-mcp status --json` prints it. gate.zsh reads it before the
# first pass and after the last, and judges the invisibility counters over the run (app.counters, ofs-5uz.1). Raw only:
# the results file keeps the counters and the pid, nothing else from it.
bundle_read_status() {
  $bundle_helper status --json >$1 2>>$raw_dir/stderr.log || print -u2 "gate.zsh: offstage-mcp status --json failed (see $raw_dir/stderr.log)"
}

# The job's pid must be a process whose executable is the bundle's.
bundle_check_launchd_started() {
  bundle_pid=$(bundle_job_pid)
  [[ -n $bundle_pid ]] || bundle_fail "launchd shows no running job $bundle_label"
  sound_pids+=($bundle_pid)   # gate.zsh's sound invariant also matches the app by pid
  # ps shows only the relative path launchd started; proc_pidpath gives the real one.
  local executable; executable=$(python3 -I -c 'import ctypes, sys
buffer = ctypes.create_string_buffer(4096)
ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidpath(int(sys.argv[1]), buffer, 4096)
print(buffer.value.decode())' $bundle_pid)
  [[ $executable == $bundle_app/Contents/MacOS/Offstage ]] \
    || bundle_fail "launchd job pid $bundle_pid runs $executable, not the bundle"
}

bundle_record_meta() {
  bundle_meta_file=$raw_dir/bundle-meta.json
  python3 -I - $bundle_meta_file "$1" "$2" <<PY
import json, sys
def facts(text):
    result = {}
    for line in text.splitlines():
        key, _, value = line.partition("=")
        value = value.split(":")[0] if value.startswith("Apple Development:") else value  # no personal name or email in results
        result.setdefault(key, []).append(value)
    return {key: values[0] if len(values) == 1 else values for key, values in result.items()}
json.dump({
    "app": "${bundle_app#$root/}",
    "launchd_label": "$bundle_label",
    "launchd_started_pid": int("$bundle_pid"),
    "app_signing": facts(sys.argv[2]),
    "dylib_signing": facts(sys.argv[3]),
}, open(sys.argv[1], "w"))
PY
}

# bundle_run_pass <outfile> <timeout seconds> <gate flags...>: one pass inside the app. On a
# timeout the app is killed (the only way to end a run in progress); the next pass restarts it.
bundle_run_pass() {
  local out=$1 limit=$2; shift 2
  # A new app process (a crash, or launchd's restart) posts again: the opt-out is sent again before the pass.
  [[ -n $bundle_notifications_pid && $(bundle_job_pid) == $bundle_notifications_pid ]] \
    || bundle_notifications_off "the app restarted before a pass"
  # OFFSTAGE_SPI_DISABLE reaches the product as the request's spiDisable: the run's own engine treats those symbols as
  # missing (DevGateProduct); the app's environment and the process-wide registry are never changed.
  local request; request=$(python3 -I -c 'import json,os,sys
disable = [e.strip() for e in os.environ.get("OFFSTAGE_SPI_DISABLE", "").split(",") if e.strip()]
print(json.dumps({"dylib": sys.argv[1], "arguments": ["--fixture", sys.argv[2], "--out", sys.argv[3]] + sys.argv[4:], "spiDisable": disable}))' \
    $bundle_dylib $fixture $out "$@")
  local reply; reply=$($bundle_helper --dev-gate "dev-gate-run=$request" 2>>$raw_dir/stderr.log)
  if [[ $reply != *'"started":true'* ]]; then
    print -u2 "gate.zsh: the app refused the run: $reply"
    return 1
  fi
  local deadline=$(( EPOCHREALTIME + limit )) app_state
  while (( EPOCHREALTIME < deadline )); do
    app_state=$($bundle_helper --dev-gate dev-gate-status 2>>$raw_dir/stderr.log)
    case $app_state in
      *'"state":"finished"'*)
        [[ $app_state == *'"failure":null'* ]] || print -u2 "gate.zsh: in-app run failed: $app_state"
        return 0 ;;
      *'"state":"running"'*|"") ;;
      *) print -u2 "gate.zsh: unexpected app state: $app_state"; return 1 ;;
    esac
    sleep 1
  done
  print -u2 "gate.zsh: in-app pass timed out after ${limit}s; stopping the app"
  bundle_stop_app
  $bundle_helper --dev-gate dev-gate-status >/dev/null 2>&1   # starts the app again for the next pass
  bundle_check_launchd_started
  bundle_notifications_off "the app restarted after a timed-out pass"
}

# True when the app is still the process the run began with (it did not crash or restart).
bundle_still_same_process() {
  [[ $(bundle_job_pid) == $bundle_pid ]]
}
