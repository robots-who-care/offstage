#!/bin/zsh
# Self-test for the reliability metrics in harness/thresholds.json (ofs-285.3).
#
#   harness/test/check-reliability.zsh
#
# Writes synthetic reliability results into a scratch results folder and asserts each metric's status, value and file
# and check.zsh's exit code, using the real thresholds file. It also checks that the reliability source's sha_paths, the
# one list of what a run exercises, is the list harness/reliability.zsh records git_sha over, names only paths that exist
# and covers the run's known inputs. Exit 0 when every case passes, 1 otherwise.
zmodload zsh/datetime
set -uo pipefail

harness_dir=${0:A:h:h}
root=${harness_dir:h}
source $harness_dir/lib/common.zsh

scratch=$(mktemp -d ${TMPDIR:-/tmp}/check-reliability.XXXXXX) || exit 2
trap 'rm -rf $scratch' EXIT
results=$scratch/results
typeset -i failures=0

pass() { print -r -- "ok    $1" }
fail() { print -r -- "FAIL  $1"; failures+=1 }

# The sources the run exercises, as harness/reliability.zsh reads them.
sha_paths=("${(@f)$(jq -r '.sources.reliability.sha_paths[]' $root/harness/thresholds.json)}")
sha_paths=(${sha_paths:#})
current_sha=$(harness_git_sha $root $sha_paths)

if grep -qF -- "jq -r '.sources.reliability.sha_paths[]' \$root/harness/thresholds.json" $root/harness/reliability.zsh; then
  pass "reliability.zsh records git_sha over the thresholds file's sha_paths"
else
  fail "reliability.zsh no longer reads its git_sha paths from the reliability source's sha_paths"
fi
for entry in $sha_paths; do
  [[ -e $root/$entry ]] || fail "sha_paths names $entry, which does not exist"
done
# What a run imports, loads or judges with (harness/reliability/run.py and auto.py): a change to any of these must mark an
# earlier result stale. An entry covers a path when it is the path or a folder holding it.
inputs=(harness/reliability/run.py harness/reliability.zsh harness/e2e/invariants.py harness/e2e/sessions.py
  harness/e2e/runner.py harness/e2e/notifications.py harness/suites/skeleton.py scripts/e2e/mcp_relay_scenarios.py
  harness/lib/python/sound_requests.py harness/lib/swift/E2EProbe.swift harness/corpus/serve.zsh harness/fixtures/serve.zsh
  Sources/OffstageIdentity Package.swift)
uncovered=()
for input in $inputs; do
  covered=0
  for entry in $sha_paths; do [[ $input == $entry || $input == $entry/* ]] && covered=1; done
  (( covered )) || uncovered+=($input)
done
(( ${#uncovered} == 0 )) && pass "sha_paths covers the run's inputs" || fail "sha_paths misses ${(j:, :)uncovered}"

# stamp_ago <seconds>: the UTC stamp, in the runner's format, of that many seconds ago.
stamp_ago() { date -u -r $(( EPOCHSECONDS - $1 )) +%Y%m%dT%H%M%SZ }

# write_result <file name> <git_sha> <auto: 1|0> <attended: 1|0> <failing check: none|contention|sigkill|attended-lock>
#              <loaded p95> <solo p95> [--cases "<names>"] [--stamp <stamp>|none] [--no-p95]
# The cases besides "run" default to contention and sigkill for auto, attended-lock and attended-sleep for attended.
# The stamp defaults to now; none leaves it out. --no-p95 gives the contention case no loaded or solo facts.
write_result() {
  local name=$1 sha=$2 auto=$3 attended=$4 failing=$5 loaded=$6 solo=$7; shift 7
  local stamp=$(stamp_ago 0) p95=1 names=()
  (( auto )) && names+=(contention sigkill)
  (( attended )) && names+=(attended-lock attended-sleep)
  while (( $# )); do
    case $1 in
      --cases) names=(${=2}); shift 2 ;;
      --stamp) stamp=$2; shift 2 ;;
      --no-p95) p95=0; shift ;;
      *) print -u2 "write_result: unknown option $1"; exit 2 ;;
    esac
  done
  mkdir -p $results/reliability
  jq -n --arg sha $sha --argjson auto $auto --argjson attended $attended --arg failing $failing \
    --argjson loaded $loaded --argjson solo $solo --arg stamp $stamp --argjson p95 $p95 --args '
    def case($n): {name:$n, facts:{}, checks:[{name:"c1", pass:true, detail:""}, {name:"c2", pass:($failing != $n), detail:""}]};
    {version:1, git_sha:$sha, covers_exit:{auto:($auto==1), attended:($attended==1)},
     cases:([$ARGS.positional[] | case(.)
             | if .name == "contention" and $p95 == 1 then .facts = {solo:{p95_ms:$solo}, loaded:{p95_ms:$loaded}} else . end]
            + [case("run")])}
    + (if $stamp == "none" then {} else {stamp:$stamp} end)' $names > $results/reliability/$name
}

# expect <label> <metric id> <status> <exit code for the whole milestone check, or any> [<value>] [<result file name>]
#        [<text the detail must hold>]
expect() {
  local label=$1 id=$2 want_status=$3 want_exit=$4 want_value=${5:-} want_file=${6:-} want_detail=${7:-} output exit_code got
  output=$($root/harness/check.zsh --milestone M9 --results $results --json 2>&1); exit_code=$?
  got=$(jq -r --arg id $id '.metrics[] | select(.id==$id) | "\(.status)\t\(.value)\t\(.file | split("/") | last)\t\(.detail)"' <<<$output 2>/dev/null)
  local got_status=${got%%$'\t'*} rest=${got#*$'\t'} got_value got_file got_detail
  got_value=${rest%%$'\t'*}; rest=${rest#*$'\t'}; got_file=${rest%%$'\t'*}; got_detail=${rest#*$'\t'}
  if [[ $got_status == $want_status ]] && { [[ $want_exit == any ]] || (( exit_code == want_exit )); } \
      && { [[ -z $want_value ]] || [[ $got_value == $want_value ]]; } && { [[ -z $want_file ]] || [[ $got_file == $want_file ]]; } \
      && [[ $got_detail == *"$want_detail"* ]]; then
    pass "$label: $id $got_status${want_value:+ $got_value}${want_detail:+ ($got_detail)}"
  else
    fail "$label: $id want $want_status${want_value:+ $want_value}${want_file:+ from $want_file}${want_detail:+ saying \"$want_detail\"}, got ${got_status:-?} $got_value from $got_file (exit $exit_code): $got_detail"
  fi
}

ids=(reliability_auto_failures reliability_b_loaded_p95_ms reliability_b_loaded_solo_ratio reliability_attended_failures)
day=86400

rm -rf $results; mkdir -p $results
for id in $ids; do expect "no result" $id MISSING any; done

rm -rf $results
write_result 20270102T000000Z.json $current_sha 1 0 none 180 120
expect "auto passes" reliability_auto_failures PASS any 0
expect "auto p95 within 250 ms" reliability_b_loaded_p95_ms PASS any 180
expect "auto ratio 1.5 within 2x" reliability_b_loaded_solo_ratio PASS any 1.5
expect "no attended result" reliability_attended_failures MISSING any

rm -rf $results
write_result 20270102T000000Z.json $current_sha 1 0 sigkill 300 100
expect "a failed check" reliability_auto_failures FAIL any 1
expect "p95 300 ms over the ceiling" reliability_b_loaded_p95_ms FAIL any 300
expect "ratio 3 over 2x" reliability_b_loaded_solo_ratio FAIL any 3

rm -rf $results
write_result 20270102T000000Z.json $current_sha 1 0 none 180 120 --cases contention
expect "a full-run result that lacks the sigkill case" reliability_auto_failures FAIL any 1

rm -rf $results
write_result 20270102T000000Z.json $current_sha 1 0 none 0 0 --no-p95
expect "a contention case with no loaded or solo p95" reliability_b_loaded_p95_ms MISSING any
expect "a contention case with no loaded or solo p95" reliability_b_loaded_solo_ratio MISSING any
expect "a contention case with no loaded or solo p95 (checks)" reliability_auto_failures PASS any 0

rm -rf $results
write_result 20270102T000000Z.json $current_sha 1 0 none 180 120
touch -t 202001010000 $results/reliability/20270102T000000Z.json
write_result 20270102T000100Z.json $current_sha 0 0 contention 900 100 --cases contention
expect "a newer partial run beside an older full run" reliability_auto_failures PASS any 0 20270102T000000Z.json
expect "a newer partial run beside an older full run" reliability_b_loaded_p95_ms PASS any 180 20270102T000000Z.json

rm -rf $results
write_result 20270102T000000Z.json 0000000000000000000000000000000000000000 1 0 none 180 120
expect "product changed since the run" reliability_auto_failures STALE 1 "" "" "differs from the sources under test"

rm -rf $results
write_result 20270102T000000Z.json $current_sha 1 0 none 180 120 --stamp $(stamp_ago $(( 8 * day )))
expect "auto result stamped 8 days ago, file just written" reliability_auto_failures STALE 1 "" "" "8.0 days old (limit 7)"

rm -rf $results
write_result 20270102T000000Z.json $current_sha 1 0 none 180 120 --stamp none
expect "auto result with no stamp" reliability_auto_failures STALE 1 "" "" "result records no time"

rm -rf $results
write_result 20270102T000000Z-attended.json none 0 1 none 0 0
expect "attended passes" reliability_attended_failures PASS any 0
expect "an attended-only result is no auto result" reliability_auto_failures MISSING any
touch -t 202001010000 $results/reliability/20270102T000000Z-attended.json
write_result 20270102T000100Z-attended.json none 0 1 attended-lock 0 0
expect "attended check failed" reliability_attended_failures FAIL any 1 20270102T000100Z-attended.json

rm -rf $results
write_result 20270102T000000Z-attended.json none 0 1 none 0 0 --cases attended-lock
expect "an attended result that lacks the sleep" reliability_attended_failures FAIL any 1

rm -rf $results
write_result 20270102T000000Z-attended.json none 0 1 none 0 0 --stamp $(stamp_ago $(( 8 * day )))
expect "attended result stamped 8 days ago, file just written" reliability_attended_failures STALE 1 "" "" "8.0 days old (limit 7)"

rm -rf $results
write_result 20270102T000000Z-attended.json none 0 1 none 0 0 --stamp $(stamp_ago $(( 7 * day + day / 2 )))
expect "attended result 7.5 days old (no rounding down to 7)" reliability_attended_failures STALE 1 "" "" "7.5 days old (limit 7)"

rm -rf $results
write_result 20270102T000000Z-attended.json none 0 1 none 0 0 --stamp $(stamp_ago $(( 7 * day - 3600 )))
touch -t 202001010000 $results/reliability/20270102T000000Z-attended.json
expect "attended result stamped under 7 days ago, file years old" reliability_attended_failures PASS any 0

rm -rf $results
write_result 20270102T000000Z-attended.json none 0 1 none 0 0 --stamp none
expect "attended result with no stamp" reliability_attended_failures STALE 1 "" "" "result records no time"

rm -rf $results
write_result 20270102T000000Z.json $current_sha 1 1 none 180 120
expect "a combined run stands for both" reliability_attended_failures PASS any 0
expect "a combined run stands for both (auto)" reliability_auto_failures PASS any 0

rm -rf $results
write_result 20270102T000000Z.json $current_sha 1 1 none 180 120 --cases "contention sigkill attended-lock"
expect "a combined run that lacks the sleep" reliability_attended_failures FAIL any 1
expect "a combined run that lacks the sleep (auto)" reliability_auto_failures PASS any 0

# An older milestone lists them as tracked.
output=$($root/harness/check.zsh --milestone M8 --results $scratch/none 2>&1)
if [[ $(grep -c '^TRACK .*reliability_' <<<$output) == 4 ]]; then pass "M8 tracks all four"; else fail "M8 tracking"; fi
output=$($root/harness/check.zsh --milestone M9 --results $scratch/none 2>&1)
if [[ $(grep -c '^MISSING .*reliability_' <<<$output) == 4 ]]; then pass "M9 lists all four"; else fail "M9 listing"; fi

(( failures == 0 )) && print "all cases passed" || print "$failures case(s) failed"
exit $(( failures > 0 ))
