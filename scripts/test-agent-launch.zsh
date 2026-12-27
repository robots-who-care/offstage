#!/bin/zsh
# Acceptance check for the launch agent (ofs-faf.3). With the app stopped, a client connection to
# its Mach service must start it within 2 s; SMAppService must report the agent enabled and
# `launchctl print` must show it.
#
# Usage: scripts/test-agent-launch.zsh [path/to/Offstage.app]    (default build/Offstage.app)
#
# It registers the agent if needed (`Offstage --register`), stops the running app with
# `launchctl kill` (the registration stays), then runs `Offstage --check-launch` as the client.
# Nothing appears on screen: the app is an LSUIElement agent with no windows yet. Exits 1 when any
# check fails.
set -uo pipefail

root=${0:A:h:h}
source $root/scripts/lib/app-lock.zsh
hold_app_lock ${0:A} "$@"
app=${1:-$root/build/Offstage.app}
binary=$app/Contents/MacOS/Offstage
launch_limit_ms=2000
throttle_seconds=10   # launchd's "minimum runtime"; an app that ran less than this is relaunched late
failures=0

check() {
  # check <description> <command...>: runs the command, records PASS or FAIL.
  local description=$1; shift
  if "$@"; then print "PASS $description"; else print "FAIL $description"; failures=$((failures + 1)); fi
}

[[ -x $binary ]] || { print -u2 "missing $binary; run scripts/bundle.zsh"; exit 2 }
label=$($app/Contents/MacOS/offstage-mcp --identifiers | jq -r .launchAgentLabel)
job=gui/$(id -u)/$label
job_field() { launchctl print $job 2>/dev/null | rg -m1 "^\s$1 = (.*)$" --replace '$1' }

# Seconds since a process started, from ps's [[dd-]hh:]mm:ss.
elapsed_seconds() {
  local etime=$(ps -o etime= -p $1 | tr -d ' ') days=0
  [[ $etime == *-* ]] && { days=${etime%%-*}; etime=${etime#*-} }
  local seconds=0 part
  for part in ${(s/:/)etime}; do seconds=$((seconds * 60 + 10#$part)); done
  print $((days * 86400 + seconds))
}

# launchd starts the app with a relative argv[0], so ps cannot say where it runs from; the first
# mapped text file is the executable.
running_executable() { lsof -p $1 -a -d txt -Fn 2>/dev/null | sed -n 's/^n//p' | head -1 }

print "app: $app"
print "registering: $($binary --register | jq -c '{statusAfter, reregistrations, launch: .launch.outcome}')"

# Stop the app once it has run long enough to avoid launchd's throttle, then wait until it is gone.
running_pid=$(job_field pid)
if [[ -n $running_pid ]]; then
  seconds_up=$(elapsed_seconds $running_pid)
  (( seconds_up < throttle_seconds )) && sleep $((throttle_seconds - seconds_up + 1))
  launchctl kill SIGTERM $job
fi
for _ in {1..100}; do [[ -z $(job_field pid) ]] && break; sleep 0.1; done
check "app is not running before the client connects" test -z "$(job_field pid)"

result=$($binary --check-launch)
print "client: $(jq -c . <<< $result)"
check "client connection started the app" test "$(jq -r .outcome <<< $result)" = started
check "launch took under ${launch_limit_ms} ms" test "$(jq -r '.elapsedMilliseconds // 99999' <<< $result)" -lt $launch_limit_ms

agent_status=$($binary --status)
print "status: $(jq -c . <<< $agent_status)"
check "SMAppService reports enabled" test "$(jq -r .registration <<< $agent_status)" = enabled
check "launchctl print shows the agent running" test "$(job_field state)" = running -a -n "$(job_field pid)"
check "the running process is this bundle's app" test "$(running_executable $(job_field pid))" = "$binary"
print "launchctl: $(launchctl print $job | rg '^\s(state|pid|runs|last exit code|program identifier) =' | tr -s '\t\n' ' ')"

(( failures == 0 )) && print "all checks passed" || { print -u2 "$failures check(s) failed"; exit 1 }
