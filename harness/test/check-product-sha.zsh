#!/bin/zsh
# Self-test for the product-identity rule in harness/check.zsh (ofs-4cg).
#
#   harness/test/check-product-sha.zsh
#
# Builds throwaway --thresholds and --results fixtures under a temp dir and asserts the status
# and exit code of check.zsh for each case. The fixture's product_sha_paths is harness/lib, a
# tracked tree these cases never edit, so nothing here depends on Sources changing.
# Exit 0 when every case passes, 1 otherwise.
set -uo pipefail

harness_dir=${0:A:h:h}
root=${harness_dir:h}
source $harness_dir/lib/common.zsh

scratch=$(mktemp -d ${TMPDIR:-/tmp}/check-product-sha.XXXXXX) || exit 2
trap 'rm -rf $scratch' EXIT

typeset -i failures=0

write_thresholds() {
  cat > $scratch/thresholds.json <<'JSON'
{
  "schema": 1, "default_max_age_days": 7, "memory_margin_floor": 0.05, "jq_defs": "",
  "sources": {
    "fixture": {
      "glob": "bench/*/native.jsonl", "meta_file": "meta.json", "prelude": ".", "where": "true",
      "sha": "$meta.git_sha", "product_sha": "$meta.product_sha", "product_sha_paths": ["harness/lib"]
    }
  },
  "metrics": [
    { "id": "fixture_ms", "enforce_from": "M1", "status": "measured", "source": "fixture",
      "value": ".[0].v", "unit": "ms", "rule": "absolute", "baseline": 100, "ceiling": 150 },
    { "id": "later_ms", "enforce_from": "M5", "status": "measured", "source": "fixture",
      "value": ".[0].v", "unit": "ms", "rule": "absolute", "baseline": 100, "ceiling": 150 }
  ]
}
JSON
}

# write_result <value> <product_sha or "none">: a fresh result folder with one run.
write_result() {
  local value=$1 product_sha=$2 run=$scratch/results/bench/run1
  rm -rf $scratch/results; mkdir -p $run
  print -r -- "{\"v\": $value}" > $run/native.jsonl
  if [[ $product_sha == none ]]; then print -r -- '{"git_sha": "x"}' > $run/meta.json
  else print -r -- "{\"git_sha\": \"x\", \"product_sha\": \"$product_sha\"}" > $run/meta.json; fi
}

# expect <label> <metric id> <status> <exit code> [extra check.zsh flags...]
expect() {
  local label=$1 id=$2 want_status=$3 want_exit=$4; shift 4
  local output exit_code got_status
  output=$($root/harness/check.zsh --milestone M1 --thresholds $scratch/thresholds.json \
    --results $scratch/results --json "$@" 2>&1); exit_code=$?
  got_status=$(jq -r --arg id $id '.metrics[] | select(.id==$id) | .status' <<<$output 2>/dev/null)
  if [[ $got_status == $want_status && $exit_code == $want_exit ]]; then
    print "ok    $label: $id $got_status, exit $exit_code"
  else
    print "FAIL  $label: $id want $want_status/exit $want_exit, got ${got_status:-?}/exit $exit_code"
    failures+=1
  fi
}

write_thresholds
current_sha=$(harness_git_sha $root harness/lib)

write_result 100 $current_sha
expect "(a) product matches" fixture_ms PASS 0
expect "(a) product matches, strict" fixture_ms PASS 0 --strict

write_result 100 0000000000000000000000000000000000000000
expect "(b) product changed, default" fixture_ms WARN 0
expect "(c) product changed, strict" fixture_ms STALE 1 --strict
expect "(f) enforced later keeps TRACK" later_ms TRACK 0

write_result 100 none
expect "(d) no product_sha, default" fixture_ms WARN 0
expect "(d) no product_sha, strict" fixture_ms STALE 1 --strict

write_result 200 0000000000000000000000000000000000000000
expect "(e) over ceiling, stale product, default" fixture_ms FAIL 1
expect "(e) over ceiling, stale product, strict" fixture_ms FAIL 1 --strict

(( failures == 0 )) && print "all cases passed" || print "$failures case(s) failed"
exit $(( failures > 0 ))
