#!/bin/zsh
# Threshold check: judges the newest result of each metric in harness/thresholds.json.
#
#   harness/check.zsh --milestone M<n> [--thresholds <file>] [--results <dir>] [--json] [--strict]
#
# Per metric it prints one status:
#   PASS     the newest eligible result is fresh and value <= ceiling
#   FAIL     value > ceiling, or the thresholds file loosens a tighten-only ceiling
#   MISSING  no result file, no result with enough reps (min_reps), or the value is absent
#   STALE    the result's git_sha differs from the sources under test (by content, so a commit
#            that changes nothing in those paths is not stale), the result is older than
#            max_age_days (default 7, counted in seconds, not whole days), it predates a file in
#            newer_than, or its source reads the result's time from a stamp and it records none.
#            The result's time is the file's mtime, or the jq expression in the source's "time"
#            (epoch seconds) when it has one; a committed result's file gets a fresh mtime in
#            every clone or worktree, so a source judged by age alone should read a stamp.
#   WARN    the result passes every check above, but its product identity (a source's
#            product_sha, compared by content against product_sha_paths) does not match the
#            current product, or the result records none. Never fails the run. A value over the
#            ceiling is still FAIL. With --strict the same condition is STALE.
#   TRACK    the metric's enforce_from is after <n>, or its ceiling is null: shown, never judged
#            (the line says what the verdict would have been)
# Exit 0 unless a metric with enforce_from <= <n> is FAIL, MISSING or STALE (then 1); WARN
# alone exits 0. Milestone exits run with --strict (the M1 exit gate), so they need a result
# of the build under test; day-to-day runs only warn (harness/bench.md, "Product identity").
# Exit 2: usage, or a malformed thresholds file (a median_plus_spread ceiling must equal
# baseline * (1 + max(2 * spread_rel, memory_margin_floor)); see harness/bench.md).
#
# Result files are read under --results (default harness/results): gate/, bench/<run>/native.jsonl
# with its meta.json, e2e/ (harness/e2e.zsh --json output saved by the caller; the attended
# `--provider 1password` credentials run is judged by age alone, at most 7 days, from M4), tokens/,
# idle/, release/ (scripts/check-no-fixture-provider.zsh --record: the Homebrew formula's build carries
# no fixture credential provider, from M4), reliability/ (harness/reliability.zsh results, from M9: the
# automatic half judged by git_sha, the attended lock and sleep half by age alone, at most 7 days, both
# ages from the result's stamp) and exit-M<n>.json. A results folder that does not exist yet
# reads as no result file (MISSING). A metric's optional "hint", the command that produces its result,
# is added to a MISSING or STALE line. A thresholds file may "extends" another and change entries by
# id in "overrides" (harness/test/violate.json does).
zmodload zsh/datetime
zmodload zsh/stat
set -uo pipefail

harness_dir=${0:A:h}
root=${harness_dir:h}
source $harness_dir/lib/common.zsh

usage_error() { print -u2 -r -- "check.zsh: $1"; exit 2 }

# Prints the thresholds document with "extends" and "overrides" applied.
load_thresholds() {
  local file=$1 base
  [[ -f $file ]] || usage_error "no thresholds file $file"
  jq -e . $file >/dev/null 2>&1 || usage_error "$file is not valid JSON"
  base=$(jq -r '.extends // empty' $file)
  if [[ -z $base ]]; then jq -c . $file; return; fi
  [[ -f $root/$base ]] || usage_error "$file extends missing $base"
  jq -c --slurpfile over $file '
    . as $doc | ($over[0].overrides // {}) as $o
    | .metrics |= map(. + ($o[.id] // {}))' $root/$base
}

# Exits 2 when a median_plus_spread ceiling does not follow from its baseline and spread.
validate_thresholds() {
  local doc=$1 problems
  problems=$(jq -r '.memory_margin_floor as $floor | .metrics[]
    | select(.rule=="median_plus_spread")
    | (.baseline * (1 + ([2 * .spread_rel, $floor] | max))) as $want
    | select(((.ceiling - $want) | fabs) > ($want * 0.005))
    | "\(.id): ceiling \(.ceiling) but baseline \(.baseline) and spread \(.spread_rel) give \($want)"' <<<$doc)
  [[ -z $problems ]] || usage_error "thresholds break the repeatability rule:"$'\n'$problems
}

# Ids whose ceiling in the committed default thresholds is lower than in this file, for
# tighten_only metrics. Empty when the file is not tracked yet.
loosened_metrics() {
  local doc=$1 committed
  committed=$(git -C $root show HEAD:harness/thresholds.json 2>/dev/null) || return 0
  jq -r --argjson old "$committed" '.metrics[] | select(.tighten_only == true) as $m
    | ($old.metrics[] | select(.id == $m.id)) as $was
    | select($was.ceiling != null and ($m.ceiling == null or $m.ceiling > $was.ceiling))
    | $m.id' <<<$doc
}

milestone_number() {
  [[ $1 =~ '^M([0-9]+)$' ]] || usage_error "bad milestone '$1' (want M<n>)"
  print -r -- $match[1]
}

# Content digest of the source paths, the formula harness_git_sha uses for a dirty tree.
content_digest() {
  (cd $root && harness_content_digest $@)
}

typeset -gA identity_cache

# Sets REPLY to 1 when result_sha identifies the current contents of the paths.
sha_is_current() {
  local result_sha=$1; shift
  local key="$*" now_head now_digest
  if [[ -z ${identity_cache[$key]:-} ]]; then
    now_head=$(harness_git_sha $root $@)
    now_digest=uncommitted-$(content_digest $@)
    identity_cache[$key]="$now_head $now_digest"
  fi
  REPLY=0
  [[ " ${identity_cache[$key]} " == *" $result_sha "* ]] && { REPLY=1; return }
  if [[ $result_sha =~ '^[0-9a-f]{40}$' ]] && git -C $root cat-file -e $result_sha 2>/dev/null; then
    git -C $root diff --quiet $result_sha -- $@ 2>/dev/null \
      && [[ -z $(git -C $root ls-files --others --exclude-standard -- $@) ]] && REPLY=1
  fi
  return 0
}

file_mtime() { local mtime; zstat -A mtime +mtime -- $1; print -r -- $mtime }

# Runs a jq program over a slurped result file with $meta bound; prints the result.
run_jq() {
  local file=$1 meta=$2 program=$3
  jq -s -c --argjson meta $meta "$jq_defs $program" $file 2>/dev/null
}

# Sets REPLY to the newest result file of a metric that passes the source and metric filters
# and has min_reps. Sets reason when none does.
select_result() {
  local source_json=$1 metric_json=$2 results=$3
  local glob prelude src_where met_where reps_expr min_reps meta_name file meta ok reps candidates=0 short=0
  glob=$(jq -r .glob <<<$source_json); prelude=$(jq -r '.prelude' <<<$source_json)
  src_where=$(jq -r '.where // "true"' <<<$source_json)
  met_where=$(jq -r '.where // "true"' <<<$metric_json)
  reps_expr=$(jq -r '.reps // $x' --arg x "$(jq -r '.reps // "null"' <<<$source_json)" <<<$metric_json)
  min_reps=$(jq -r '.min_reps // 0' <<<$metric_json)
  meta_name=$(jq -r '.meta_file // empty' <<<$source_json)
  REPLY=""; reason="no result file matches $glob"
  local files; files=(${results}/${~glob}(N.om))
  for file in $files; do
    candidates=$(( candidates + 1 ))
    meta='{}'
    if [[ -n $meta_name ]]; then
      [[ -f ${file:h}/$meta_name ]] && meta=$(jq -c . ${file:h}/$meta_name 2>/dev/null || print '{}')
    fi
    ok=$(run_jq $file $meta "$prelude | ($src_where) and ($met_where)") || continue
    [[ $ok == true ]] || continue
    if (( min_reps > 0 )); then
      reps=$(run_jq $file $meta "$prelude | ($reps_expr)") || reps=0
      [[ $reps == <-> ]] || reps=0
      (( reps >= min_reps )) || { short=$(( short + 1 )); reason="newest matching result has $reps reps, need $min_reps"; continue }
    fi
    REPLY=$file; selected_meta=$meta; return
  done
  (( candidates > 0 && short == 0 )) && reason="$candidates file(s) match $glob but none passes the filters"
  return 0
}

# Sets reply to the non-empty entries of a source's path list (sha_paths, product_sha_paths).
source_paths() {
  local source_json=$1 key=$2
  reply=("${(@f)$(jq -r --arg k $key '.[$k] // [] | .[]' <<<$source_json)}")
  reply=(${reply:#})
}

# Sets REPLY to a staleness reason, empty when fresh.
staleness() {
  local source_json=$1 file=$2 meta=$3 prelude result_sha max_days age_s rel_path time_expr result_time
  local paths; source_paths $source_json sha_paths; paths=($reply)
  prelude=$(jq -r .prelude <<<$source_json)
  REPLY=""
  # The result's time: its own stamp when the source says how to read one (a committed file's mtime is its checkout's
  # time), else the file's mtime.
  time_expr=$(jq -r '.time // empty' <<<$source_json)
  if [[ -n $time_expr ]]; then
    result_time=$(run_jq $file $meta "$prelude | ($time_expr) | floor")
    [[ $result_time == <-> ]] || { REPLY="result records no time ($time_expr)"; return }
  else
    result_time=$(file_mtime $file)
  fi
  max_days=$(jq -r 'if has("max_age_days") then .max_age_days else $d end' --argjson d $default_max_age <<<$source_json)
  if [[ $max_days != null ]]; then
    age_s=$(( EPOCHSECONDS - result_time ))
    (( age_s > max_days * 86400 )) && { REPLY="result is $(printf '%.1f' $(( age_s / 86400.0 ))) days old (limit $max_days)"; return }
  fi
  for rel_path in "${(@f)$(jq -r '.newer_than // [] | .[]' <<<$source_json)}"; do
    [[ -z $rel_path ]] && continue
    [[ -e $root/$rel_path ]] || continue
    (( result_time < $(file_mtime $root/$rel_path) )) && { REPLY="result is older than $rel_path"; return }
  done
  (( ${#paths} > 0 )) || return 0
  result_sha=$(run_jq $file $meta "$prelude | ($(jq -r .sha <<<$source_json))" | jq -r '. // empty')
  [[ -n $result_sha ]] || { REPLY="result records no git_sha"; return }
  sha_is_current $result_sha $paths
  (( REPLY )) && { REPLY=""; return }
  REPLY="git_sha $result_sha differs from the sources under test (${(j: :)paths})"
}

# Sets REPLY to a reason when the result's product identity does not match the current product
# paths, empty when it matches or the source declares no product_sha_paths.
product_mismatch() {
  local source_json=$1 file=$2 meta=$3 prelude result_sha
  local paths; source_paths $source_json product_sha_paths; paths=($reply)
  REPLY=""
  (( ${#paths} > 0 )) || return 0
  prelude=$(jq -r .prelude <<<$source_json)
  result_sha=$(run_jq $file $meta "$prelude | ($(jq -r '.product_sha // "null"' <<<$source_json))" | jq -r '. // empty')
  [[ -n $result_sha ]] || { REPLY="result records no product_sha"; return }
  sha_is_current $result_sha $paths
  (( REPLY )) && { REPLY=""; return }
  REPLY="product changed since this result: product_sha $result_sha differs from (${(j: :)paths})"
}

# Evaluates one metric. Sets m_status (raw verdict), m_value, m_detail, m_file.
evaluate_metric() {
  local doc=$1 metric_json=$2 results=$3
  local source_name source_json ceiling prelude value_expr stale
  source_name=$(jq -r .source <<<$metric_json)
  source_json=$(jq -c --arg s $source_name '.sources[$s]' <<<$doc)
  m_status="" m_value=null m_detail="" m_file=""
  selected_meta='{}' reason=""
  select_result $source_json $metric_json $results
  if [[ -z $REPLY ]]; then m_status=MISSING m_detail=$reason; return; fi
  local result_file=$REPLY
  m_file=${REPLY#$root/}
  staleness $source_json $REPLY $selected_meta
  if [[ -n $REPLY ]]; then m_status=STALE m_detail=$REPLY; return; fi
  prelude=$(jq -r .prelude <<<$source_json)
  value_expr=$(jq -r .value <<<$metric_json)
  m_value=$(run_jq $result_file $selected_meta "$prelude | ($value_expr)") || m_value=null
  if [[ -z $m_value || $m_value == null ]]; then
    m_status=MISSING m_value=null m_detail="the result has no value for this metric"; return
  fi
  ceiling=$(jq -r '.ceiling' <<<$metric_json)
  if [[ $ceiling == null ]]; then m_status=TRACK m_detail="no ceiling set"; return; fi
  if (( m_value > ceiling )); then m_status=FAIL m_detail="$m_value above ceiling $ceiling"; return; fi
  m_status=PASS
  product_mismatch $source_json $result_file $selected_meta
  [[ -z $REPLY ]] && return
  m_detail=$REPLY
  if (( strict )); then m_status=STALE; else m_status=WARN; fi
}

# Prints one status line.
print_line() {
  local verdict=$1 id=$2 value=$3 unit=$4 ceiling=$5 detail=$6 file=$7
  local shown=$value; [[ $value == <->.<-> ]] && shown=$(printf '%.4g' $value)
  printf '%-8s %-26s' $verdict $id
  [[ $value != null ]] && printf ' %s %s (ceiling %s)' $shown $unit $ceiling
  [[ -n $detail ]] && printf '  %s' $detail
  [[ -n $file ]] && printf '  [%s]' $file
  printf '\n'
}

main() {
  local milestone="" thresholds=$harness_dir/thresholds.json results=$harness_dir/results json=0 strict=0
  while (( $# )); do
    case $1 in
      --milestone) milestone=${2:-}; shift 2 ;;
      --thresholds) thresholds=${2:-}; shift 2 ;;
      --results) results=${2:-}; shift 2 ;;
      --json) json=1; shift ;;
      --strict) strict=1; shift ;;
      *) usage_error "unknown option $1" ;;
    esac
  done
  [[ -n $milestone ]] || usage_error "usage: check.zsh --milestone M<n> [--thresholds file] [--results dir] [--json] [--strict]"
  [[ $thresholds == /* ]] || thresholds=$PWD/$thresholds
  [[ $results == /* ]] || results=$PWD/$results
  local current; current=$(milestone_number $milestone)

  local doc; doc=$(load_thresholds $thresholds) || exit $?
  validate_thresholds $doc
  jq_defs=$(jq -r .jq_defs <<<$doc)
  default_max_age=$(jq -r .default_max_age_days <<<$doc)
  local loosened; loosened=("${(@f)$(loosened_metrics $doc)}")

  local metric_json id enforce_from verdict raw hint failed=0 report='[]' enforced
  for metric_json in "${(@f)$(jq -c '.metrics[]' <<<$doc)}"; do
    id=$(jq -r .id <<<$metric_json)
    enforce_from=$(milestone_number "$(jq -r .enforce_from <<<$metric_json)")
    evaluate_metric $doc $metric_json $results
    raw=$m_status
    if (( ${loosened[(Ie)$id]} )); then raw=FAIL m_detail="ceiling is looser than the committed one (tighten-only)"; fi
    hint=$(jq -r '.hint // empty' <<<$metric_json)
    [[ -n $hint && $raw == (MISSING|STALE) ]] && m_detail="${m_detail:+$m_detail; }$hint"
    enforced=$(( enforce_from <= current ))
    verdict=$raw
    if (( ! enforced )); then
      verdict=TRACK
      [[ $raw != TRACK ]] && m_detail="enforced from M$enforce_from; would be $raw${m_detail:+: $m_detail}"
    elif [[ $raw == (FAIL|MISSING|STALE) ]]; then
      failed=1
    fi
    (( json )) || print_line $verdict $id $m_value "$(jq -r .unit <<<$metric_json)" "$(jq -r .ceiling <<<$metric_json)" "$m_detail" "$m_file"
    report=$(jq -c --argjson m $metric_json --arg status $verdict --arg raw $raw --argjson value $m_value \
      --arg detail "$m_detail" --arg file "$m_file" --argjson enforced $enforced \
      '. + [{id:$m.id,status:$status,raw:$raw,enforced:($enforced==1),value:$value,ceiling:$m.ceiling,unit:$m.unit,detail:$detail,file:$file}]' <<<$report)
  done
  (( json )) && jq -n --arg milestone $milestone --argjson metrics $report --argjson ok $(( ! failed )) \
    '{milestone:$milestone,ok:($ok==1),metrics:$metrics}'
  (( json )) || print -r -- "check $milestone: $( (( failed )) && print FAILED || print OK )"
  exit $failed
}

main "$@"
