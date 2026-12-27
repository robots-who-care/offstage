#!/bin/zsh
# Stubs every private symbol the header declares, one run each, and checks that the app still
# launches (`Offstage --capabilities` runs the real launch sequence, probe included) and that
# the report marks the symbol disabled and each feature that needs it unavailable. Then
# forces each probe step to fail and checks that only its route goes unavailable, and runs
# the agent app itself once with a stub to show it stays up.
#
# Needs a release build first: scripts/swiftpm.zsh build
# Takes about a minute; every run is windowless and nothing appears on screen.
set -uo pipefail

root=${0:A:h:h}
app=$root/build/swiftpm/release/Offstage
failures=0
[[ -x $app ]] || { print -u2 "missing $app; run scripts/swiftpm.zsh build first"; exit 2; }

fail() { print -u2 "FAIL: $1"; failures=$((failures + 1)); }

baseline=$(nice -n 15 $app --capabilities --no-probe) || { print -u2 "baseline run failed"; exit 1; }
identifiers=(${(f)"$(print -r -- $baseline | jq -r '.symbols[].identifier')"})

# The bare runtime name, as a person would write it: selector, class or function name.
runtime_name() {
  case $1 in
    "@class "*) print -r -- ${1#@class } ;;
    *"()")      print -r -- ${1%"()"} ;;
    *)          print -r -- ${${1##* }%]} ;;
  esac
}

for identifier in $identifiers; do
  report=$(OFFSTAGE_SPI_DISABLE=$(runtime_name $identifier) nice -n 15 $app --capabilities)
  run_status=$?
  if (( run_status != 0 )); then fail "$identifier: exit $run_status"; continue; fi
  state=$(print -r -- $report | jq -r --arg id $identifier '.symbols[] | select(.identifier == $id) | .state')
  [[ $state == disabled ]] || fail "$identifier: state $state, expected disabled"
  still_usable=$(print -r -- $report | jq -r --arg id $identifier \
    '[.symbols[] | select(.identifier == $id) | .features[]] as $needed
     | .features[] | select(.identifier as $f | $needed | index($f)) | select(.state != "unavailable") | .identifier')
  [[ -z $still_usable ]] || fail "$identifier: features still usable: $still_usable"
done
print "stubbed ${#identifiers} symbols one at a time"

for step in click key-press; do
  report=$(OFFSTAGE_SPI_PROBE_FAIL=$step nice -n 15 $app --capabilities) || fail "forced $step: nonzero exit"
  states=$(print -r -- $report | jq -r '[.features[] | select(.probe != null) | "\(.probe.step)=\(.state)"] | join(" ")')
  expected=$([[ $step == click ]] && print "click=unavailable key-press=available" || print "click=available key-press=unavailable")
  [[ $states == "$expected" ]] || fail "forced $step: got '$states', expected '$expected'"
  print "forced probe failure $step: $states"
done

# The agent app itself, with the first symbol stubbed: it must still be running after 3 s.
OFFSTAGE_SPI_DISABLE=$(runtime_name ${identifiers[1]}) nice -n 15 $app &
app_pid=$!
sleep 3
if kill -0 $app_pid 2>/dev/null; then
  print "agent app stayed up with ${identifiers[1]} stubbed (pid $app_pid)"
  kill $app_pid
  wait $app_pid 2>/dev/null
else
  wait $app_pid
  fail "agent app exited with status $? while ${identifiers[1]} was stubbed"
fi

(( failures == 0 )) && { print "sweep ok"; exit 0; }
print -u2 "$failures failures"
exit 1
