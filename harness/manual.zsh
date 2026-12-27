#!/bin/zsh
# Records a manual check result for harness/exit.zsh.
#
#   harness/manual.zsh <check-id>                               show steps, prompt for pass/fail and a note
#   harness/manual.zsh <check-id> --result pass|fail --note "." record without prompting
#   harness/manual.zsh <check-id> --show                        only show the steps
#
# Steps live in harness/exit/manual/<check-id>.txt. The result is written to
# harness/results/manual/<check-id>.json with git_sha, macos_build, timestamp and
# epoch. exit.zsh treats a result as STALE when its epoch is not newer than the
# build under test, so re-record after every rebuild.
zmodload zsh/datetime
set -uo pipefail

harness_dir=${0:A:h}
root=${harness_dir:h}
source $harness_dir/lib/common.zsh

usage_error() { print -u2 -r -- "manual.zsh: $1"; exit 2 }

prompt_for() {
  local question=$1 answer
  read -r "answer?$question " || usage_error "no input; pass --result and --note"
  print -r -- $answer
}

write_result() {
  local check_id=$1 result=$2 note=$3 out=$root/harness/results/manual/$1.json
  mkdir -p ${out:h}
  jq -n --arg id $check_id --arg result $result --arg note $note \
    --arg sha "$(harness_git_sha $root harness docs)" \
    --arg macos "$(harness_macos_build)" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson epoch ${EPOCHSECONDS} \
    '{check_id:$id,result:$result,note:$note,git_sha:$sha,macos_build:$macos,timestamp:$ts,epoch:$epoch}' > $out
  print -r -- "recorded $result for $check_id: $out"
}

main() {
  local check_id="" result="" note="" show_only=0
  while (( $# )); do
    case $1 in
      --result) result=${2:-}; shift 2 || usage_error "--result needs a value" ;;
      --note) note=${2:-}; shift 2 || usage_error "--note needs a value" ;;
      --show) show_only=1; shift ;;
      -*) usage_error "unknown option $1" ;;
      *) [[ -z $check_id ]] && check_id=$1 || usage_error "unexpected argument $1"; shift ;;
    esac
  done
  [[ -n $check_id ]] || usage_error "usage: manual.zsh <check-id> [--result pass|fail --note text | --show]"
  [[ $check_id =~ '^[A-Za-z0-9._-]+$' ]] || usage_error "check-id may contain only letters, digits . _ -"
  local steps=$harness_dir/exit/manual/$check_id.txt
  [[ -f $steps ]] || usage_error "no steps file $steps"

  print -r -- "== $check_id =="
  cat $steps
  (( show_only )) && return 0

  [[ -n $result ]] || result=$(prompt_for "Result (pass/fail)?")
  [[ $result == (pass|fail) ]] || usage_error "result must be pass or fail"
  [[ -n $note ]] || note=$(prompt_for "Note?")
  write_result $check_id $result $note
}

main $@
