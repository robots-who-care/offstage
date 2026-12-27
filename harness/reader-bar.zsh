#!/bin/zsh
# The reader bar on the production read (ofs-vhe.6): does the read the agent gets meet the bar the
# confirming bake-off set (docs/decisions.md, 2026-12-23, "Reader: WebKit text extraction")?
#
#   harness/reader-bar.zsh [--pages "bbc github ..."] [--census all|none|id,id] [--out <file>] [--clip-on]
#                          [--previous <result file>|none]
#
# Pages: the 5 corpus pages (harness/corpus, replayed on loopback) and the ARIA fixture
# (harness/fixtures/reader/aria.html, served on two loopback origins, http://127.0.0.1:P and
# http://localhost:P+1, so it has a cross-origin frame). For each page the dev-only driver
# offstage-reader-bar opens a hidden tab of the real WebKitEngine, takes the engine's snapshot read
# (what the read tool's snapshot mode returns) and Playwright's AI snapshot (the vendored bundle,
# harness/vendor/playwright, in a private content world of the same view) of the same document, and
# judges the six bar items with the bake-off's rules (Sources/offstage-reader-bar/BarRun.swift).
#
# Preparation steps (decision 2026-12-24, "Reader bar: BBC's consent banner is cleared there too, and
# the census hit test sees into shadow roots", ofs-vhe.6): the driver gets harness/corpus/pages.json
# (--prepare) and applies each page's "prepare" steps that name "reader-bar" in "harnesses" after the
# load and before either reader reads, so both readers and the census see the page without them. BBC's
# removes the Sourcepoint consent banner and its scroll lock, from Offstage's private world, with the
# same code the ref-click oracle runs (Sources/CorpusPreparation). It checks the effect right away and
# again after the census; a target that never shows up, an overlay that remains or comes back fails the
# page as an error (exit 2). Each prepared page's JSON row carries "preparation" (the evidence) and the
# table a line for it.
#
# The items:
#   1. 0 hidden interactive lines (checkVisibility)
#   2. by census, every interactive line hovered once: every production hover whose hit test passes
#      lands, with a hit-test pass rate no lower than Playwright's. The hit test is shadow-aware
#      (ofs-vhe.33): from the document's elementFromPoint it descends through open shadow roots
#      (shadowRoot.elementFromPoint at the same point) to the deepest element, in every frame and in
#      the frame check, and "the element or inside it" follows the event path across shadow
#      boundaries (assigned slot, parent, a root's host); the hover's verdict uses the same relation.
#      Closed roots stay opaque: hits that stop at a host with a closed root are counted per reader
#      (closedRootStops), as are the passes of the hit test before the ruling (hitTestOkDocument).
#   3. >= 97% coverage of Playwright's reachable named interactive lines
#   4. >= 95% of matched names equal or contained
#   5. >= 99% of matched roles agree
#   6. fixture: every ARIA widget has a ref and its role (ElementInternals-only widgets exempt)
# Items 3 to 5 are judged on reachable lines, matched by element (docs/decisions.md 2026-12-24,
# ofs-vhe.30): Playwright lines that Playwright itself finds unrendered (checkVisibility) or that fail
# its own hit test in the census are left out, on every page (no exception: BBC's banner is cleared
# first), and each remaining line is paired with the production line on its element (the identity
# cross-check), never by name or URL. Only when the census did not run on a page (--census) are just
# the unrendered lines left out. Per page the JSON's "reachable" block and a table line give how many
# lines were left out and why. For information, never gated: "previousRun" and a table line give the
# previous run's items 2-5 and left-out counts (--previous, default the run at 638d8c7,
# harness/results/reader-bar/20261224T202733Z.json, before these rulings, or none when this checkout has
# no such file, as in the public tree; none to skip), and
# "nameRule" and a lower-case table line the name rule's numbers (name matching with a URL fallback,
# over every line).
#
# --clip-on is information for a decision, never the production verdict: the driver treats the
# clipped-content switch's own private symbol as missing, so the production reader takes its fallback
# (WebKit's default keeps clipped content, the reader drops nodes with an empty rect), which is the
# confirming bake-off's "clip on" reader. Its results are <timestamp>-clip-on.json and
# private/reader-bar/<timestamp>-clip-on/, and their "variant" and "spiDisabled" keys say so.
#
# Output: counts only (roles, tags, fixture ids, no page text) in
# harness/results/reader-bar/<UTC timestamp>.json (or --out), and a table on stdout. Page text (both
# snapshots per page, the lists of misses, Playwright's census failures paired with production lines)
# goes to harness/results/private/reader-bar/<timestamp>/, which git ignores. Exit 0 when every measured item passes on every page, 1 when one misses, 2 on
# usage or setup failure, 3 when a window of the driver reached a display.
#
# Silent and invisible: windowless views with the product's native popup suppression, beep
# suppression, activation policy prohibited, a loopback-only content rule list. Hovers only, never a
# click or a key. Needs no app and no app lock. Starts the corpus server if it is not running and the
# two fixture servers (127.0.0.1 only), and stops what it started at exit.
zmodload zsh/datetime
set -uo pipefail

root=${0:A:h:h}
source $root/harness/lib/common.zsh

pages=(bbc github mdn react wikipedia aria)
census=all
out=""
variant=()
previous_default=$root/harness/results/reader-bar/20261224T202733Z.json
previous=$previous_default
while (( $# )); do
  case $1 in
    --pages) pages=(${=2:-}); shift 2 ;;
    --census) census=${2:?}; shift 2 ;;
    --out) out=${2:?}; shift 2 ;;
    --clip-on) variant=(--clip-on); shift ;;
    --previous) previous=${2:?}; shift 2 ;;
    -h|--help) sed -n '2,/^zmodload/p' ${0:A} | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) print -u2 "reader-bar.zsh: unknown argument $1"; exit 2 ;;
  esac
done

stamp=$(date -u +%Y%m%dT%H%M%SZ)
suffix=${variant:+-clip-on}
[[ -n $out ]] || out=$root/harness/results/reader-bar/$stamp$suffix.json
raw=$root/harness/results/private/reader-bar/$stamp$suffix
mkdir -p ${out:h} $raw $root/build/harness/reader-bar
work=$root/build/harness/reader-bar/run.$$
fport=${READER_FIXTURE_PORT:-18798}

corpus_started=0
fixture_pids=()
child=0
caffeinated=0
cleanup() {
  if (( child )); then
    kill -TERM $child 2>/dev/null
    local tries=0
    while kill -0 $child 2>/dev/null && (( tries++ < 50 )); do sleep 0.1; done
    kill -KILL $child 2>/dev/null
    child=0
  fi
  (( caffeinated )) && kill $caffeinated 2>/dev/null
  caffeinated=0
  for pid in $fixture_pids; do kill $pid 2>/dev/null; done
  fixture_pids=()
  (( corpus_started )) && $root/harness/corpus/serve.zsh --stop >/dev/null 2>&1
  corpus_started=0
  rm -f $work.*(N)
}
trap cleanup EXIT
trap 'print -u2 "reader-bar.zsh: interrupted"; exit 130' INT
trap 'print -u2 "reader-bar.zsh: terminated"; exit 143' TERM
trap 'exit 129' HUP

if ! $root/scripts/swiftpm.zsh build --product offstage-reader-bar >$work.build 2>&1; then
  grep -E 'error' $work.build | head -20 >&2
  print -u2 "reader-bar.zsh: the driver did not build"
  exit 2
fi
driver=$root/build/swiftpm/release/offstage-reader-bar
[[ -x $driver ]] || { print -u2 "reader-bar.zsh: missing $driver after the build"; exit 2 }

: >$work.pages
if (( ${pages[(I)bbc]} + ${pages[(I)github]} + ${pages[(I)mdn]} + ${pages[(I)react]} + ${pages[(I)wikipedia]} )); then
  $root/harness/corpus/serve.zsh --start >$work.serve 2>&1 || { cat $work.serve >&2; exit 2 }
  grep -q 'already running' $work.serve || corpus_started=1
  $root/harness/corpus/serve.zsh --urls >$work.corpus || { print -u2 "reader-bar.zsh: could not list the corpus pages"; exit 2 }
  while read -r id url; do
    (( ${pages[(Ie)$id]} )) && print -r -- "$id $url" >>$work.pages
  done <$work.corpus
fi
if (( ${pages[(Ie)aria]} )); then
  for port in $fport $((fport + 1)); do
    python3 -I -m http.server $port --bind 127.0.0.1 --directory $root/harness/fixtures/reader >/dev/null 2>&1 &
    fixture_pids+=($!)
  done
  for i in {1..50}; do
    curl -fs -m 1 -o /dev/null http://127.0.0.1:$fport/aria.html && curl -fs -m 1 -o /dev/null http://localhost:$((fport + 1))/aria-frame.html && break
    sleep 0.2
  done
  print -r -- "aria http://127.0.0.1:$fport/aria.html" >>$work.pages
fi
[[ -s $work.pages ]] || { print -u2 "reader-bar.zsh: no pages to measure"; exit 2 }

previous_args=()
if [[ $previous == $previous_default && ! -f $previous ]]; then
  print -u2 "reader-bar.zsh: no previous run recorded in this checkout (${previous#$root/}); reporting none"
  previous=none
fi
if [[ $previous != none ]]; then
  [[ -f $previous ]] || { print -u2 "reader-bar.zsh: no previous run at $previous (--previous <file>|none)"; exit 2 }
  previous_args=(--previous $previous)
fi

git_sha=$(harness_git_sha $root harness/reader-bar.zsh harness/corpus/pages.json Sources)
$driver --pages $work.pages --bundle $root/harness/vendor/playwright/injectedScript.js --prepare $root/harness/corpus/pages.json \
  $previous_args --out $out --raw-dir $raw --census $census --git-sha $git_sha --timestamp $stamp $variant &
child=$!
caffeinate -i -w $child &
caffeinated=$!
wait $child
measure_status=$?
child=0
cleanup
[[ -f $out ]] && print "reader-bar: wrote ${out#$root/}; page text in ${raw#$root/}"
exit $measure_status
