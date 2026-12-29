#!/bin/zsh
# Minimal token counter for the inline cap (ofs-faf.18).
#
#   harness/tokens.zsh [--mode text|snapshot|markdown|all] [--fidelity] [--cap N] [--wait-ms N] [--baseline <file>] [--out <file>] [--json]
#
# For each of the 5 corpus pages (harness/corpus) this opens the page through the real helper and
# app (as harness/e2e.zsh does), calls `read` in each chosen mode, and records
#   inline_chars   characters of the whole tool reply, which is all the agent sees inline
#   full_chars     characters of the page text (the spill file when the reply spilled; for
#                  snapshot, the full snapshot file, which is written on every read)
#   spilled        whether the full text went to a file (always true for snapshot)
#   navigate_chars the characters of the navigate reply that came before the read
#   playwright     Playwright MCP 0.0.87's snapshot characters for the page, and inline_ratio and full_ratio (below)
#   previous       the same read in the previous build (below): its file, git_sha, inline_chars, change_percent, gated, regressed
#   snapshot only: inline_refs and file_refs (refs listed inline, refs in the file), and cut
#                  (the inline list of elements in view was cut at the cap)
# --mode picks the modes: text, snapshot, markdown, or all three; without it, text and snapshot (the
# two the cap was set on, and the gate's inline_read_chars runs).
# --fidelity judges each markdown read against the bar of docs/decisions.md ("Markdown read mode")
# and adds markdown to the modes when --mode left it out. Right after the markdown read, in the same
# tab and load, it calls evaluate (isolated world) for the reference the reader spike defined (the
# h1-h3 innerText and a[href] targets of the main document, each with checkVisibility()), then reads
# text mode, and records per page (harness/tokens_fidelity.py): heading coverage (h1-h3 texts that are
# a Markdown heading line's text; the spike's rule, the text anywhere, as headings_strict),
# rendered-link coverage (destinations of the links CommonMark reads in the Markdown, resolved against
# the page's URL), off-page links on their own, all links, markdown and text characters, the size
# ratio, the ratio without link targets and the lower bound (text plus each rendered target once).
# The bar: headings and rendered links at least 95%, and the Markdown without its link targets at
# most 1.3x text mode (the user's ruling of 2026-12-26); the size with targets is recorded, not judged.
# `python3 -B -I harness/tokens_fidelity.py --self-test` checks the computation offline.
# Each read comes right after its navigate, as an agent's would. Since ofs-vhe.15 navigate settles
# before it replies, so the read sees content a page adds after its load (GitHub's snapshot lists the
# 329 refs the settled reads of refs.zsh see, where reads straight after the load listed 229).
# --wait-ms N waits N ms more between navigate and read, to see how much later content adds (the JSON
# records wait_ms; the default 0 is the acceptance run).
# Characters are Unicode scalars; 8,000 of them are about 2,000 tokens at 4 per token, so no
# tokenizer is needed (docs/roadmap.md, decision 9).
#
# Playwright MCP 0.0.87 (committed data in harness/tokens_compare.py, never run here): its snapshot characters per
# page (BBC 46k, GitHub 52k, Wikipedia 974k, react.dev 49k, MDN 36k; docs/safari-evaluation.md, New evidence 6; the
# repo holds no exact counts, so they are rounded and the JSON says `rounded`), its 224-502 character navigate stub, and
# its navigator.webdriver and user agent per engine (New evidence 7). What the ratios compare: Playwright's
# browser_snapshot returns the full snapshot inline, and its navigate returns the stub plus a snapshot file; Offstage's
# read returns an inline reply under the cap plus a file. So per row inline_ratio = inline_chars / Playwright's snapshot
# (what one read costs the agent against one browser_snapshot; below 1 is smaller) and full_ratio = full_chars / the
# same (like for like in snapshot mode; text and markdown are other representations, so it is only a size). The corpus
# is a recording of the five pages, Playwright's figures were taken on the live pages: an order of magnitude.
#
# Build regression: each read (page and mode) is compared with the newest earlier file in harness/results/tokens that
# has a different git_sha, the same wait_ms (a file without one ran at 0), the same navigate_settles (true when every
# navigate reply had a settle line; a file without it read straight after the load, before ofs-vhe.15) and a row for
# that page and mode. git_sha is
# HEAD's hash on a clean tree and "uncommitted-<digest of harness/tokens.zsh, tokens.py, tokens_compare.py, tokens_fidelity.py and Sources>" otherwise, so a rerun on the
# same build is never its own baseline. A file that was over the cap or regressed is never a baseline either. A read in the default modes (text and snapshot) more than 10% above that
# value fails the run (exactly 10% passes) and is named on stdout; markdown reads are compared, not gated. With no
# usable earlier file nothing is compared and nothing fails. --baseline <file> compares against that file instead
# (exit 2 if it is unreadable or its wait_ms differs). The JSON's `comparison` names the baseline files and the
# regressions; each row's `previous` has the earlier value and the change. harness/tokens_compare.py holds the rules;
# `python3 -B -I harness/test_tokens_compare.py` checks them offline.
#
# Page fingerprint, recorded not judged: after each page's first read, in the same tab, the evaluate tool (isolated
# world, the default) returns navigator.webdriver, navigator.userAgent and document.visibilityState, as `fingerprints`.
# The world does not matter for these native getters unless a page redefines them on its own objects, which only the
# page world would show; the fingerprint is what the browser reports, not what a hostile page claims.
#
# Output: JSON with git_sha, modes, per-page rows, max_inline_chars, playwright, comparison, fingerprints and, with
# --fidelity, fidelity (bar, pages, missed), written to
# harness/results/tokens/<UTC timestamp>.json (or --out), for harness/check.zsh (metric
# inline_read_chars). The cap is 8000 (--cap N changes it). stdout has one row per page and mode, the Playwright
# table, the previous-build table, then each page's fingerprint.
#
# Exit 0 when every inline size is within the cap, no default read regressed more than 10% and, with --fidelity, every
# page meets the bar; 1 when any is over the cap, regressed or misses the bar (the rows still print); 2 on usage or
# when the bundle, the corpus server or the app cannot be set up.
#
# The app is shared with other work on this Mac: the script takes build/offstage-app.lock itself.
zmodload zsh/datetime
set -uo pipefail

root=${0:A:h:h}
source $root/scripts/lib/app-lock.zsh
hold_app_lock ${0:A} "$@"
source $root/harness/lib/common.zsh

cap=8000
wait_ms=0
mode=default
fidelity=()
baseline=()
out=""
print_json=0
while (( $# )); do
  case $1 in
    --mode) mode=${2:-}; [[ $mode == (text|snapshot|markdown|all) ]] || { print -u2 "tokens.zsh: --mode needs text, snapshot, markdown or all"; exit 2 }; shift 2 ;;
    --fidelity) fidelity=(--fidelity); shift ;;
    --cap) cap=${2:-}; [[ $cap == <1-> ]] || { print -u2 "tokens.zsh: --cap needs a positive integer"; exit 2 }; shift 2 ;;
    --wait-ms) wait_ms=${2:-}; [[ $wait_ms == <-> ]] || { print -u2 "tokens.zsh: --wait-ms needs a number"; exit 2 }; shift 2 ;;
    --baseline) [[ -f ${2:-} ]] || { print -u2 "tokens.zsh: --baseline needs an existing result file"; exit 2 }; baseline=(--baseline ${2:A}); shift 2 ;;
    --out) out=${2:?}; shift 2 ;;
    --json) print_json=1; shift ;;
    -h|--help) sed -n '2,/^set -u/p' ${0:A} | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) print -u2 "tokens.zsh: unknown argument $1"; exit 2 ;;
  esac
done

export OFFSTAGE_BUNDLE=${OFFSTAGE_BUNDLE:-$root/build/Offstage.app}
[[ -x $OFFSTAGE_BUNDLE/Contents/MacOS/offstage-mcp ]] || { print -u2 "tokens.zsh: missing $OFFSTAGE_BUNDLE; run scripts/bundle.zsh dev"; exit 2 }

stamp=$(date -u +%Y%m%dT%H%M%SZ)
[[ -n $out ]] || out=$root/harness/results/tokens/$stamp.json
mkdir -p ${out:h}

git_sha=$(harness_git_sha $root harness/tokens.zsh harness/tokens.py harness/tokens_compare.py harness/tokens_fidelity.py Sources)
corpus_started=0
if ! $root/harness/corpus/serve.zsh --start >$root/build/tokens-corpus.$$ 2>&1; then
  cat $root/build/tokens-corpus.$$ >&2; rm -f $root/build/tokens-corpus.$$; exit 2
fi
grep -q 'already running' $root/build/tokens-corpus.$$ || corpus_started=1
rm -f $root/build/tokens-corpus.$$

python3 -B -I $root/harness/tokens.py --cap $cap --wait-ms $wait_ms --mode $mode $fidelity $baseline --out $out --git-sha $git_sha --timestamp $stamp
measure_status=$?
(( corpus_started )) && $root/harness/corpus/serve.zsh --stop
(( print_json )) && [[ -f $out ]] && cat $out
exit $measure_status
