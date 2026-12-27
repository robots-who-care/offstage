#!/bin/zsh
# Proves harness/exit.zsh against harness/exit/test-basic.json using trivial commands
# (nothing launches WebKit). Expected statuses: PASS FAIL PASS MISSING STALE PASS, exit 1.
# test-combined.json covers criteria with both commands and a manual check:
# PASS FAIL MISSING STALE MISSING FAIL MISSING, exit 1.
#   harness/exit/selftest.zsh
set -uo pipefail
root=${0:A:h:h:h}
cd $root

harness/manual.zsh test-stale --result pass --note "recorded before the build" >/dev/null
sleep 2
touch harness/exit/test-build.stamp
sleep 2
harness/manual.zsh test-fresh --result pass --note "recorded after the build" >/dev/null

harness/exit.zsh test-basic > /dev/null; rc=$?
actual=$(jq -r '[.criteria[].status]|join(" ")' harness/results/exit-test-basic.json)
expected="PASS FAIL PASS MISSING STALE PASS"
print -r -- "exit=$rc statuses=$actual"
if [[ $rc != 1 || $actual != $expected ]]; then print "selftest: FAILED (want exit=1 $expected)"; exit 1; fi

harness/exit.zsh test-combined > /dev/null; rc=$?
actual=$(jq -r '[.criteria[].status]|join(" ")' harness/results/exit-test-combined.json)
expected="PASS FAIL MISSING STALE MISSING FAIL MISSING"
print -r -- "combined: exit=$rc statuses=$actual"
if [[ $rc != 1 || $actual != $expected ]]; then print "selftest: FAILED (combined: want exit=1 $expected)"; exit 1; fi
print "selftest: ok"
