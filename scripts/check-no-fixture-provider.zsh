#!/bin/zsh
# Checks that the Homebrew formula's build configuration carries no fixture credential provider (ofs-57v.3).
#
# Usage: scripts/check-no-fixture-provider.zsh [--record] [--json]
#            build the formula configuration and search its binaries
#        scripts/check-no-fixture-provider.zsh --app <path/to/Offstage.app> [--record] [--json]
#            search a bundled or installed app instead, building nothing (M10: the tap-installed keg's app); the dev
#            bundle, build/Offstage.app, fails it
#        scripts/check-no-fixture-provider.zsh --selftest
#            the search and the verdict on files it writes to a temporary folder; builds nothing
#
# The formula configuration is what the formula builds (spike 11, docs/distribution.md; ofs-7cz.4 writes the formula):
#   swift build --configuration release --disable-sandbox --disable-automatic-resolution --product Offstage
#   (then --product offstage-mcp), with no --traits, so the package's default traits apply, and it has none. The dev
#   build (scripts/swiftpm.zsh) passes --traits DevFixtureProvider, which links Sources/FixtureCredentials into the app.
#   Here that build runs in build/swiftpm-formula, never in the dev build's build/swiftpm (one scratch path holds one
#   configuration), seeded with clones of build/swiftpm's resolved package checkouts so it runs offline. The first
#   build takes a few minutes; later ones are incremental. SWIFTPM_JOBS sets -j (default 2), as for scripts/swiftpm.zsh.
#
# The search: `rg -a` (binaries read as text) for `FixtureCredentialProvider` (the provider's type), `FixtureCredentials`
# (its module, in every mangled name of its code) and the `marker` of harness/fixtures/creds.json, over Offstage,
# offstage-mcp and every SwiftPM resource bundle that scripts/bundle.zsh would copy into the app (with --app: every file
# under Contents/MacOS and Contents/Resources). Any hit fails.
#
# The probe: before anything is built or searched, the same search over a file the script writes, which holds every
# pattern between binary bytes, must find each one. It needs no dev build, so it runs in every mode, and a search that
# has stopped working (an rg that reads binaries differently, or prints its counts in another format) stops the check
# instead of passing it with no hit. An rg that is not on PATH, or a search that fails (an unreadable target), stops it
# too.
#
# The control: the same search over the dev build's app binary (build/swiftpm/release/Offstage) must find every
# pattern, so a search that cannot find them (a renamed type, a stripped binary, a changed marker) fails instead of
# passing vacuously. It is skipped, and says so, when there is no dev build.
#
# --record writes harness/results/release/no-fixture-provider-<timestamp>.json, which harness/check.zsh judges (metric
# fixture_provider_in_formula_build, source "release"; its git_sha covers the paths in identity_paths below, the same
# list as that source's sha_paths). --json prints the same document.
#
# Exit 0: no hit, and the control found every pattern or was skipped. 1: a hit, or the control failed. 2: usage, a
# missing creds.json marker, no rg on PATH, a search that failed, the probe failed, or the build failed.
zmodload zsh/datetime
set -uo pipefail

root=${0:A:h:h}
source $root/harness/lib/common.zsh

creds=$root/harness/fixtures/creds.json
scratch=$root/build/swiftpm-formula
dev_scratch=$root/build/swiftpm
dev_binary=$dev_scratch/release/Offstage
results_dir=$root/harness/results/release
# What the result's git_sha identifies; harness/thresholds.json's "release" source lists the same paths as sha_paths.
identity_paths=(Package.swift Sources scripts/swiftpm.zsh scripts/check-no-fixture-provider.zsh harness/fixtures/creds.json)

fail() {
  print -u2 -r -- "check-no-fixture-provider.zsh: $2"
  exit $1
}

# Sets the global `patterns` (searched as fixed strings) and `pattern_labels` (what output and results call them).
load_patterns() {
  local creds_file=$1 marker
  marker=$(jq -r '.marker // empty' $creds_file 2>/dev/null)
  [[ -n $marker ]] || fail 2 "no \"marker\" in $creds_file"
  patterns=(FixtureCredentialProvider FixtureCredentials $marker)
  pattern_labels=(FixtureCredentialProvider FixtureCredentials creds.json-marker)
}

# Prints how many times a fixed string occurs in a file, or in every file under a folder (binary or not, ignore files
# and hidden files included). Returns 2, printing nothing, when rg fails (rg's own exit 2, or no rg at all) or prints a
# line that is not a count, so a search that did not happen never reads as 0 hits.
count_hits() {
  local pattern=$1 target=$2 output
  output=$(rg -uuu -a --count-matches -F --no-filename -- $pattern $target)
  (( $? <= 1 )) || return 2
  print -r -- $output | awk '/^[0-9]+$/ { total += $1; next } NF { bad = 1 } END { if (bad) exit 2; print total + 0 }'
}

# Searches each target for every pattern. Sets `scan_lines` (one readable line per target), `scan_json` (a JSON array
# of {file, hits}) and `scan_total` (every hit added up), and fills `scan_found` with how many targets each label hit.
scan() {
  local target label count index line hits_json
  scan_lines=() scan_json='[]' scan_total=0
  typeset -gA scan_found
  for label in $pattern_labels; do scan_found[$label]=0; done
  for target in $@; do
    line="${target#$root/}:" hits_json='{}'
    for index in {1..${#patterns}}; do
      label=$pattern_labels[$index]
      count=$(count_hits $patterns[$index] $target) || fail 2 "the search of ${target#$root/} for $label failed"
      line+=" $label $count,"
      hits_json=$(jq -c --arg k $label --argjson v $count '. + {($k): $v}' <<<$hits_json)
      (( scan_total += count ))
      (( count > 0 )) && scan_found[$label]=$(( ${scan_found[$label]} + 1 ))
    done
    scan_lines+=(${line%,})
    scan_json=$(jq -c --arg f ${target#$root/} --argjson h $hits_json '. + [{file: $f, hits: $h}]' <<<$scan_json)
  done
}

# Prints "pass" when the control's scan found every pattern, "fail" otherwise.
control_verdict() {
  local label
  for label in $pattern_labels; do
    (( ${scan_found[$label]} > 0 )) || { print fail; return }
  done
  print pass
}

# Writes a file holding every pattern between binary bytes into the folder $1 and searches it, as the probe. Returns 0
# when the search found every pattern.
probe_search() {
  local work=$1 pattern
  for pattern in $patterns; do printf '\0\377%s\0' $pattern; done > $work/probe
  scan $work/probe
  [[ $(control_verdict) == pass ]]
}

# Gives build/swiftpm-formula the dev build's resolved packages (APFS clones), again whenever the dev build's
# resolution changed, so `--disable-automatic-resolution` finds every checkout without the network.
seed_scratch() {
  [[ -f $dev_scratch/workspace-state.json && -d $dev_scratch/checkouts && -d $dev_scratch/repositories ]] \
    || fail 2 "no resolved packages in build/swiftpm; run scripts/swiftpm.zsh build once first"
  mkdir -p $scratch
  if [[ -f $scratch/workspace-state.json ]] && cmp -s $dev_scratch/workspace-state.json $scratch/workspace-state.json; then
    return
  fi
  rm -rf $scratch/checkouts $scratch/repositories $scratch/workspace-state.json
  cp -c -R -p $dev_scratch/checkouts $dev_scratch/repositories $scratch/ \
    && cp -p $dev_scratch/workspace-state.json $scratch/ \
    || fail 2 "could not seed $scratch from build/swiftpm"
}

# Builds the formula configuration's two products; prints nothing on stdout.
build_formula_configuration() {
  $root/scripts/build-opbridge.zsh build >&2 || fail 2 "the 1Password bridge archive did not build (scripts/build-opbridge.zsh)"
  seed_scratch
  local product
  for product in Offstage offstage-mcp; do
    print -u2 "check-no-fixture-provider.zsh: building the formula configuration's $product (no --traits) in build/swiftpm-formula"
    nice -n 15 swift build --configuration release --disable-sandbox --package-path $root --scratch-path $scratch \
      --disable-automatic-resolution -j ${SWIFTPM_JOBS:-2} --product $product >&2 \
      || fail 2 "the formula configuration did not build ($product)"
  done
}

# The self-test: fixed files with and without each pattern, a folder like a resource bundle, and the control's verdict.
selftest() {
  local work passes=0 failures=0
  work=$(mktemp -d "${TMPDIR:-/tmp}/check-no-fixture-provider.XXXXXX") || exit 2
  trap "rm -rf ${(q)work}" EXIT
  local marker="test-marker: not the real one"
  print -r -- "{\"marker\": \"$marker\"}" > $work/creds.json
  load_patterns $work/creds.json
  printf 'head\0\001\002FixtureCredential\0Offstage\0fixture\0tail' > $work/clean
  printf '\0\001$s18FixtureCredentials0B25FixtureCredentialProviderC\0\002' > $work/type-and-module
  printf '\0\377%s\0' $marker > $work/marker
  mkdir -p $work/Resources.bundle/.hidden
  printf 'x\0%s\0y' $marker > $work/Resources.bundle/.hidden/data

  expect() {
    local label=$1 want_total=$2 got_total=$3
    if [[ $got_total == $want_total ]]; then
      print "ok    $label: $got_total"
      (( passes += 1 ))
    else
      print "FAIL  $label: want $want_total, got $got_total"
      (( failures += 1 ))
    fi
  }
  scan $work/clean;                      expect "a clean binary has no hit" 0 $scan_total
  scan $work/type-and-module;            expect "the type and the module in a mangled name are both hits" 2 $scan_total
  scan $work/marker;                     expect "the marker between binary bytes is a hit" 1 $scan_total
  scan $work/Resources.bundle;           expect "a hidden file inside a bundle folder is searched" 1 $scan_total
  scan $work/clean $work/marker;         expect "hits add up over targets" 1 $scan_total
  scan $work/type-and-module $work/marker
  expect "the control passes when every pattern is found" pass $(control_verdict)
  scan $work/type-and-module
  expect "the control fails when the marker is missing" fail $(control_verdict)
  scan $work/clean
  expect "the control fails on a clean binary" fail $(control_verdict)
  count_hits FixtureCredentials $work/missing >/dev/null 2>&1
  expect "a search that cannot read its target is an error, not 0 hits" 2 $?
  ( rg() { print -r -- "clean:1" }; count_hits FixtureCredentials $work/clean >/dev/null )
  expect "counts in another format are an error, not 0 hits" 2 $?
  probe_search $work
  expect "the probe finds every pattern in the file it writes" 0 $?
  ( rg() { return 1 }; probe_search $work )
  expect "the probe fails when the search finds nothing" 1 $?
  print "check-no-fixture-provider selftest: $passes passed, $failures failed"
  (( failures == 0 ))
  exit $?
}

(( $+commands[rg] )) || fail 2 "rg is not on PATH; the search needs ripgrep"

app="" record=0 json=0
while (( $# )); do
  case $1 in
    --app) [[ $# -ge 2 ]] || fail 2 "--app needs a path to Offstage.app"; app=${2:A}; shift 2 ;;
    --record) record=1; shift ;;
    --json) json=1; shift ;;
    --selftest) selftest ;;
    *) fail 2 "unknown option $1 (usage: check-no-fixture-provider.zsh [--app <Offstage.app>] [--record] [--json] | --selftest)" ;;
  esac
done

load_patterns $creds

probe_dir=$(mktemp -d "${TMPDIR:-/tmp}/check-no-fixture-provider.XXXXXX") || fail 2 "could not make a folder for the probe"
trap "rm -rf ${(q)probe_dir}" EXIT
probe_search $probe_dir \
  || fail 2 "the probe: the search did not find every pattern in a file that holds each of them, so a clean result would mean nothing"

targets=()
if [[ -n $app ]]; then
  [[ -d $app/Contents/MacOS ]] || fail 2 "$app is not an app bundle"
  configuration="app:$app"
  [[ $app == $HOME/* ]] && configuration="app:~${app#$HOME}"
  targets=($app/Contents/MacOS/*(N.) $app/Contents/Resources(N/))
else
  configuration=formula
  build_formula_configuration
  targets=($scratch/release/Offstage $scratch/release/offstage-mcp $scratch/release/*.bundle(N))
fi
for target in $targets; do
  [[ -e $target ]] || fail 2 "missing $target after the build"
done

scan $targets
checked_lines=($scan_lines) checked_json=$scan_json hits=$scan_total

if [[ -x $dev_binary ]]; then
  scan $dev_binary
  control_status=$(control_verdict) control_line=$scan_lines[1] control_json=$scan_json
else
  control_status=skipped control_line="no dev build at ${dev_binary#$root/}" control_json='[]'
fi

ok=1
(( hits == 0 )) || ok=0
[[ $control_status != fail ]] || ok=0

document=$(jq -n --arg git_sha "$(harness_git_sha $root $identity_paths)" --arg configuration $configuration \
  --argjson checked $checked_json --argjson hits $hits --arg control_status $control_status --argjson control $control_json \
  --arg timestamp "$(strftime %Y-%m-%dT%H:%M:%S%z $EPOCHSECONDS)" --argjson ok $ok \
  --argjson patterns "$(print -rl -- $pattern_labels | jq -R . | jq -s -c .)" '
  {git_sha: $git_sha, configuration: $configuration, patterns: $patterns, checked: $checked, hits: $hits,
   control: {status: $control_status, checked: $control}, ok: ($ok == 1), timestamp: $timestamp}')

if (( record )); then
  mkdir -p $results_dir
  result_file=$results_dir/no-fixture-provider-$(strftime %Y%m%dT%H%M%S $EPOCHSECONDS).json
  print -r -- $document > $result_file
fi

if (( json )); then
  print -r -- $document
else
  print "configuration: $configuration"
  for line in $checked_lines; do print "  $line"; done
  print "control (dev build, must find every pattern): $control_status: $control_line"
  (( record )) && print "recorded: ${result_file#$root/}"
  if (( ok )); then
    print "no-fixture-provider: OK ($hits hits in ${#targets} targets)"
  else
    print "no-fixture-provider: FAILED ($hits hits in ${#targets} targets; control $control_status)"
  fi
fi
(( ok )) && exit 0
exit 1
