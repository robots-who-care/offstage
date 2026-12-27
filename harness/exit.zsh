#!/bin/zsh
# Milestone exit-criteria runner.
#
#   harness/exit.zsh M<n> [--dry-run]    run harness/exit/M<n>.json
#   harness/exit.zsh <name> [--dry-run]  run harness/exit/<name>.json (test files: test-*.json)
#
# A criteria file maps each roadmap exit criterion (docs/roadmap.json,
# milestones[].exit_criteria, in order) to either shell commands or a manual check:
#
#   { "build_paths": ["build"],                    # the build under test (files or dirs)
#     "criteria": [
#       { "criterion": "<roadmap text, verbatim>",
#         "commands": [ { "run": "<zsh>", "expect_exit": 0, "max_seconds": 300 } ] },
#       { "criterion": "...", "manual": "<check-id>" },
#       { "criterion": "...", "commands": [ ... ], "manual": "<check-id>" } ] }
#
# "expect_exit" defaults to 0 and "max_seconds" is optional. Commands run with zsh -c
# from the repo root. A criterion may carry both "commands" and "manual": it passes only when
# every command passes AND the manual check is PASS. The two parts combine with the precedence
# FAIL > MISSING > STALE > PASS, so a failing command is reported even while the manual result
# is missing. The criterion's entry in the report then has both "commands" and "manual".
# Statuses:
#   PASS     every command met its expectation / manual check passed after the build
#   FAIL     a command missed its exit code or time limit / manual check recorded fail
#   MISSING  the command or script does not exist (exit 126/127) / no manual result
#   STALE    the manual result is not newer than the newest file in build_paths
# For M<n> files the criteria list must match the roadmap's list in count and text.
# Writes harness/results/exit-<name>.json. Exit 0 only if every criterion is PASS,
# 1 if any is not, 2 on usage or a malformed criteria file.
zmodload zsh/datetime
zmodload zsh/stat
set -uo pipefail

harness_dir=${0:A:h}
root=${harness_dir:h}
source $harness_dir/lib/common.zsh

usage_error() { print -u2 -r -- "exit.zsh: $1"; exit 2 }

# Newest mtime (epoch seconds) of any file under the given paths; 0 if none exist.
newest_mtime() {
  local newest=0 path file mtime
  for path in $@; do
    [[ -e $root/$path ]] || continue
    for file in $root/$path(.N) $root/$path/**/*(.N); do
      zstat -A mtime +mtime -- $file 2>/dev/null || continue
      (( mtime > newest )) && newest=$mtime
    done
  done
  print -r -- $newest
}

# Fails (exit 2) unless a milestone file lists exactly the roadmap's criteria.
verify_against_roadmap() {
  local name=$1 spec=$2
  [[ $name =~ '^M[0-9]+$' ]] || return 0
  local expected actual
  expected=$(jq -c --arg m $name '.milestones[]|select(.id==$m)|.exit_criteria' $root/docs/roadmap.json)
  [[ -n $expected ]] || usage_error "milestone $name is not in docs/roadmap.json"
  actual=$(jq -c '[.criteria[].criterion]' $spec)
  [[ $expected == $actual ]] || usage_error "$name.json criteria differ from docs/roadmap.json (count or text)"
}

# Runs one command spec (JSON) and prints a result object. Sets nothing global.
run_command() {
  local spec=$1 run expect max started rc elapsed out verdict=PASS
  run=$(jq -r .run <<<$spec)
  expect=$(jq -r '.expect_exit // 0' <<<$spec)
  max=$(jq -r '.max_seconds // 0' <<<$spec)
  started=$EPOCHREALTIME
  out=$(cd $root && zsh -c $run 2>&1); rc=$?
  elapsed=$(( EPOCHREALTIME - started ))
  # Results are committed: keep the checkout's location (and with it the home folder) out of them.
  out=${out//$root\//}
  out=${out//$HOME/\~}
  if (( rc != expect )); then
    verdict=FAIL
    (( rc == 126 || rc == 127 )) && verdict=MISSING
  elif (( max > 0 && elapsed > max )); then
    verdict=FAIL
  fi
  jq -n --arg run $run --arg status $verdict --argjson exit $rc --argjson expect $expect \
    --argjson elapsed ${elapsed%.*} --argjson max $max --arg out "${out: -1500}" \
    '{run:$run,status:$status,exit:$exit,expect_exit:$expect,elapsed_s:$elapsed,max_seconds:$max,output_tail:$out}'
}

# Collapses statuses (a JSON array): any FAIL wins, then MISSING, then STALE, else PASS.
combine_statuses() {
  local statuses=$1
  jq -r 'if index("FAIL") then "FAIL" elif index("MISSING") then "MISSING"
         elif index("STALE") then "STALE" else "PASS" end' <<<$statuses
}

evaluate_commands() {
  local criterion=$1 results='[]' one
  local specs; specs=("${(@f)$(jq -c '.commands[]' <<<$criterion)}")
  for one in $specs; do
    results=$(jq -c --argjson r "$(run_command $one)" '. + [$r]' <<<$results)
  done
  local verdict; verdict=$(combine_statuses "$(jq -c '[.[].status]' <<<$results)")
  jq -n --arg status $verdict --argjson commands $results '{status:$status,commands:$commands}'
}

# Maps a manual check's recorded result to a status against the build stamp.
evaluate_manual() {
  local check_id=$1 build_stamp=$2 file=$root/harness/results/manual/$1.json
  if [[ ! -f $file ]]; then
    jq -n --arg id $check_id '{status:"MISSING",manual:{check_id:$id,detail:"no result recorded; run harness/manual.zsh"}}'
    return
  fi
  jq --argjson stamp $build_stamp '
    (if .epoch <= $stamp then "STALE" elif .result == "pass" then "PASS" else "FAIL" end) as $s
    | {status:$s, manual:{check_id,result,note,timestamp,git_sha,macos_build,
        detail:(if $s=="STALE" then "result is not newer than the build under test" else "" end)}}' $file
}

# Evaluates the criterion's commands and/or its manual check and merges them into one body.
evaluate_criterion() {
  local criterion=$1 build_stamp=$2 body='{}' part
  if jq -e 'has("commands")' <<<$criterion >/dev/null; then
    part=$(evaluate_commands $criterion)
    body=$(jq -c --argjson p "$part" '. + $p' <<<$body)
  fi
  if jq -e 'has("manual")' <<<$criterion >/dev/null; then
    part=$(evaluate_manual "$(jq -r .manual <<<$criterion)" $build_stamp)
    body=$(jq -c --argjson p "$part" '. + {manual:$p.manual, manual_status:$p.status}' <<<$body)
  fi
  local statuses; statuses=$(jq -c '[.status, .manual_status] | map(select(. != null))' <<<$body)
  jq -c --arg status "$(combine_statuses $statuses)" --argjson c $criterion \
    '{criterion:$c.criterion} + (del(.manual_status) | .status = $status)' <<<$body
}

print_dry_run() {
  local spec=$1 index=0 criterion
  for criterion in "${(@f)$(jq -c '.criteria[]' $spec)}"; do
    index=$(( index + 1 ))
    print -r -- "[$index] $(jq -r .criterion <<<$criterion)"
    jq -r '(.commands[]? | "    run: \(.run)  [expect exit \(.expect_exit // 0)\(if .max_seconds then ", max \(.max_seconds)s" else "" end)]"),
           (if has("manual") then "    manual: \(.manual)  (harness/manual.zsh \(.manual))" else empty end)' <<<$criterion
  done
}

print_summary() {
  jq -r '.criteria | to_entries[] | "[\(.key+1)] \(.value.status)  \(.value.criterion[0:90])"' $1
}

write_report() {
  local name=$1 spec=$2 build_stamp=$3 evaluated=$4 out=$root/harness/results/exit-$1.json
  mkdir -p ${out:h}
  jq -n --arg name $name --arg sha "$(harness_git_sha $root harness docs)" \
    --arg macos "$(harness_macos_build)" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson stamp $build_stamp --argjson criteria "$evaluated" \
    '{name:$name,git_sha:$sha,macos_build:$macos,timestamp:$ts,build_stamp_epoch:$stamp,
      passed:($criteria|all(.status=="PASS")),criteria:$criteria}' > $out
  print -r -- $out
}

main() {
  local name="" dry_run=0 arg
  for arg in $@; do
    case $arg in
      --dry-run) dry_run=1 ;;
      -*) usage_error "unknown option $arg" ;;
      *) [[ -z $name ]] && name=$arg || usage_error "unexpected argument $arg" ;;
    esac
  done
  [[ -n $name ]] || usage_error "usage: exit.zsh M<n>|<name> [--dry-run]"
  local spec=$harness_dir/exit/$name.json
  [[ -f $spec ]] || usage_error "no criteria file $spec"
  jq -e '.criteria|type=="array" and length>0 and all(.[]; (.commands|type=="array" and length>0) or (.manual|type=="string"))' \
    $spec >/dev/null 2>&1 || usage_error "$spec is malformed (each criterion needs commands, manual, or both)"
  verify_against_roadmap $name $spec
  if (( dry_run )); then print_dry_run $spec; return 0; fi

  local build_paths; build_paths=("${(@f)$(jq -r '.build_paths // ["build"] | .[]' $spec)}")
  local build_stamp; build_stamp=$(newest_mtime $build_paths)
  local evaluated='[]' criterion
  for criterion in "${(@f)$(jq -c '.criteria[]' $spec)}"; do
    evaluated=$(jq -c --argjson e "$(evaluate_criterion $criterion $build_stamp)" '. + [$e]' <<<$evaluated)
  done
  local report; report=$(write_report $name $spec $build_stamp $evaluated)
  print_summary $report
  print -r -- "report: $report"
  jq -e .passed $report >/dev/null
}

main $@
