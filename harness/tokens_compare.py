"""The comparisons of harness/tokens.zsh (ofs-5uz.16): Playwright MCP's figures as data, the previous build's results as
the baseline for the 10% rule, and the exit status. Pure functions on dicts; nothing here starts an app, a browser or a
network call (harness/test_tokens_compare.py runs them on synthetic results: python3 -B -I harness/test_tokens_compare.py).

Playwright baseline (committed data, never measured here)
    docs/safari-evaluation.md "New evidence" items 6 and 7 report Playwright MCP 0.0.87's snapshot sizes as 46k, 52k, 974k,
    49k and 36k characters for BBC, GitHub, Wikipedia, react.dev and MDN, a 224 to 502-character stub from
    browser_navigate, and each engine's navigator.webdriver and user agent. The repo holds no exact counts behind the
    rounded ones (searched docs/, spikes/, harness/ and harness/results/), so the figures below are the rounded ones and
    `rounded` says so. They were measured on the live sites in December 2026; the corpus here is a recording of the same
    five pages (harness/corpus), so a ratio is an order of magnitude, not a precise one.

What the ratios compare
    Playwright's browser_snapshot returns the whole snapshot inline (no cap). Its browser_navigate returns a stub plus a
    snapshot file. Offstage's `read` returns an inline reply under the cap plus, when the page is longer, a file.
      inline_ratio  Offstage's inline reply to `read` in that mode / Playwright's snapshot characters: what an agent
                    pays in its context for one read, here against what one browser_snapshot costs it. Below 1 means the
                    Offstage read is smaller.
      full_ratio    Offstage's full body (the spill file, or the snapshot file) / Playwright's snapshot characters:
                    how large the whole content is. Like for like for snapshot mode; text and markdown are other
                    representations of the page, so read it as a size, not as a fidelity.
    Characters on both sides (Unicode scalars for Offstage; Playwright's were reported as characters).

Build regression
    A read (page and mode) is compared with the newest earlier result in harness/results/tokens whose git_sha differs
    from this run's, whose wait_ms equals this run's (a file without wait_ms predates it and ran right after navigate:
    0), whose navigate_settles equals this run's, and which has a row for that page and mode. navigate_settles is true
    when every navigate reply of the run had a settle line (since ofs-vhe.15 navigate waits for the page to settle
    before it replies, so a read sees content a page adds after its load: GitHub's snapshot went from 229 refs to the
    329 the settled reads of refs.zsh see); a file without it predates the settle and read right after the load. Reads
    taken at a different moment of the page are not the same measurement, as with wait_ms. harness_git_sha is HEAD's hash on a clean tree and
    "uncommitted-<12 hex over the contents of harness/tokens.zsh and Sources>" otherwise, so two runs on one build have
    one string and one edit changes it: equal strings are the same build and never a baseline. (tokens.zsh also hashes harness/tokens.py,
    tokens_compare.py and tokens_fidelity.py, so a change to the measurement code is another build.) A result that
    was over the cap or had regressions is never a baseline: its figures were not accepted. A tree that was dirty and is later
    committed gets a new string though its sources are the same; compared with itself, its change is 0%.
    A gated read (the default modes, text and snapshot) more than 10% above its previous value fails the run;
    10.0% passes. Markdown reads are compared and recorded, not gated.
"""

import json
import re
import sys
from pathlib import Path

DEFAULT_MODES = ("text", "snapshot")
THRESHOLD_PERCENT = 10

PLAYWRIGHT = {
    "name": "Playwright MCP",
    "version": "0.0.87",
    "source": "docs/safari-evaluation.md, New evidence items 6 and 7 (docs/feasibility.md: @playwright/mcp 0.0.87, Playwright 1.66.0)",
    "rounded": True,
    "rounding": "reported to the nearest 1,000 characters; no exact counts exist in the repo",
    "snapshot_chars": {"bbc": 46000, "github": 52000, "wikipedia": 974000, "react": 49000, "mdn": 36000},
    "snapshot_returns": "browser_snapshot returns the full snapshot inline; browser_navigate returns the stub and a snapshot file",
    "navigate_stub_chars": [224, 502],
    "engines": {
        "chromium-headless-shell": {"navigator_webdriver": False, "user_agent": "HeadlessChrome/160.0.0.0"},
        "webkit": {"navigator_webdriver": True, "user_agent": "... Version/27.2 Safari/605.1.15"},
    },
}

RATIO_NOTE = (
    "Playwright's browser_snapshot returns the full snapshot inline; its browser_navigate returns a 224-502 character stub plus "
    "a snapshot file; Offstage's read returns an inline reply under the cap plus a file. inline_ratio = Offstage's inline read "
    "reply (inline_chars) / Playwright's snapshot characters: what one read costs the agent's context against one "
    "browser_snapshot; below 1 is smaller. full_ratio = Offstage's full body (full_chars: the spill or snapshot file) / "
    "Playwright's snapshot characters: like for like in snapshot mode, a size only in text and markdown. Playwright's "
    "figures are rounded to 1k and were measured on the live pages, the corpus is a recording of them."
)

# The evaluate tool's script (the body of an async function): what the page's own scripts read.
FINGERPRINT_SCRIPT = """\
return { url: location.href, webdriver: navigator.webdriver, userAgent: navigator.userAgent,
         visibilityState: document.visibilityState };
"""
# The tool's default world. navigator.webdriver, navigator.userAgent and document.visibilityState are native getters
# whose values do not depend on the world; they differ only if a page's script redefines them on its own wrapper
# objects, which an isolated world would not see. This records what the browser reports, not what a hostile page shows.
FINGERPRINT_WORLD = "isolated"


def ratio(numerator, denominator):
    return round(numerator / denominator, 4) if denominator else None


def playwright_fields(page, inline_chars, full_chars):
    """The per-row comparison with Playwright's snapshot of the same page; None for a page it has no figure for."""
    snapshot = PLAYWRIGHT["snapshot_chars"].get(page)
    if snapshot is None:
        return None
    return {"snapshot_chars": snapshot, "rounded": PLAYWRIGHT["rounded"],
            "inline_ratio": ratio(inline_chars, snapshot), "full_ratio": ratio(full_chars, snapshot)}


def result_wait_ms(result):
    return result.get("wait_ms", 0) or 0


def result_navigate_settles(result):
    """Whether the run's navigates settled before replying; a file without the field predates the settle (ofs-vhe.15)."""
    return result.get("navigate_settles") is True


def navigate_settled(reply):
    """Whether a navigate reply carries the settle's line ("settled in 640 ms", "not settled after 10 s: ...")."""
    return bool(re.search(r"\b(?:settled in|not settled)\b", reply))


def find_row(result, page, mode):
    for row in result.get("rows") or []:
        if isinstance(row, dict) and row.get("page") == page and row.get("mode") == mode and isinstance(row.get("inline_chars"), int):
            return row
    return None


def load_results(directory, exclude=()):
    """(name, result) for each parsable result file in the directory, newest first (by the timestamp in the name)."""
    skip = {Path(path).resolve() for path in exclude}
    found = []
    for path in sorted(Path(directory).glob("*.json"), reverse=True):
        if path.resolve() in skip:
            continue
        try:
            data = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        if isinstance(data, dict) and isinstance(data.get("rows"), list):
            found.append((path.name, data))
    return found


def usable_baseline(result, git_sha, wait_ms, navigate_settles=False):
    """Whether a result may stand as the previous build's: another build, the same wait, the same navigate settle."""
    sha = result.get("git_sha")
    if not (isinstance(sha, str) and bool(sha) and sha != git_sha and result_wait_ms(result) == wait_ms):
        return False
    if result_navigate_settles(result) != navigate_settles:
        return False
    # A run that failed the gate must not become the next build's yardstick: its figures were not accepted.
    failed = (result.get("over_cap") or []) or ((result.get("comparison") or {}).get("regressions") or [])
    return not failed


def regressed(previous, current, percent=THRESHOLD_PERCENT):
    """More than `percent` above the previous value, in integers: exactly +10% is not a regression."""
    return previous > 0 and current * 100 > previous * (100 + percent)


def change_percent(previous, current):
    return round((current - previous) * 100 / previous, 2) if previous > 0 else None


def compare(rows, candidates, git_sha, wait_ms, gated_modes=DEFAULT_MODES, explicit=None, navigate_settles=False):
    """Adds `previous` to each row and returns the comparison block.

    candidates: [(name, result)] newest first. explicit: (name, result) from --baseline, used for every row as given.
    A row's previous is None when no usable result covers its page and mode."""
    regressions, used = [], []
    for row in rows:
        source = None
        if explicit is not None:
            source = explicit if find_row(explicit[1], row["page"], row["mode"]) else None
        else:
            for name, result in candidates:
                if usable_baseline(result, git_sha, wait_ms, navigate_settles) and find_row(result, row["page"], row["mode"]):
                    source = (name, result)
                    break
        if source is None:
            row["previous"] = None
            continue
        name, result = source
        before = find_row(result, row["page"], row["mode"])["inline_chars"]
        gated = row["mode"] in gated_modes
        bad = gated and regressed(before, row["inline_chars"])
        row["previous"] = {"file": name, "git_sha": result.get("git_sha"), "inline_chars": before,
                           "change_percent": change_percent(before, row["inline_chars"]), "gated": gated, "regressed": bad}
        if name not in used:
            used.append(name)
        if bad:
            regressions.append(f"{row['page']}/{row['mode']}")
    compared = [row for row in rows if row["previous"] is not None]
    if explicit is not None:
        how = "explicit"
    elif used:
        how = "previous build"
    else:
        how = "none"
    block = {
        "rule": f"a read in {'/'.join(gated_modes)} more than {THRESHOLD_PERCENT}% above the same page and mode in the newest earlier result "
                f"of another build (git_sha differs) with the same wait_ms and navigate_settles fails the run; exactly {THRESHOLD_PERCENT}% passes",
        "threshold_percent": THRESHOLD_PERCENT, "gated_modes": list(gated_modes), "baseline": how, "baseline_files": used,
        "compared": len(compared), "gated_compared": sum(1 for row in compared if row["previous"]["gated"]),
        "regressions": regressions,
    }
    if how == "explicit" and not compared:
        block["note"] = "the explicit baseline covers none of these reads; nothing compared, nothing failed"
    if how == "none":
        block["note"] = "no earlier result of another build with this wait_ms and navigate_settles covers these reads; nothing compared, nothing failed"
    return block


def exit_status(over_cap, regressions, fidelity_missed=()):
    """1 when any read is over the cap, a gated read regressed, or --fidelity missed the bar; else 0."""
    return 1 if over_cap or regressions or fidelity_missed else 0


def comparison_lines(rows, comparison):
    """The stdout tables: Playwright, then the previous build."""
    pw = PLAYWRIGHT
    low, high = pw["navigate_stub_chars"]
    lines = [f"vs {pw['name']} {pw['version']} (snapshot figures {'rounded to 1k, so ratios are approximate, ' if pw['rounded'] else ''}from {pw['source'].split(',')[0]}); "
             f"inline = Offstage's read reply / its browser_snapshot, which is all inline; full = Offstage's full body / the same; "
             f"navigate = Offstage's navigate reply (Playwright's stub is {low}-{high})"]
    for row in rows:
        fields = row.get("playwright")
        if fields is None:
            lines.append(f"{row['page']:<10} {row['mode']:<9} no Playwright figure")
            continue
        lines.append(f"{row['page']:<10} {row['mode']:<9} inline {row['inline_chars']:>6} / {fields['snapshot_chars']:>6} = {fields['inline_ratio']:.4f}  "
                     f"full {row['full_chars']:>7} / {fields['snapshot_chars']:>6} = {fields['full_ratio']:.4f}  navigate {row.get('navigate_chars', '-')}")
    lines.append(f"vs the previous build (a gated read over {comparison['threshold_percent']}% above it fails; gated modes {', '.join(comparison['gated_modes'])}):")
    for row in rows:
        previous = row.get("previous")
        if previous is None:
            continue
        change = "n/a" if previous["change_percent"] is None else f"{previous['change_percent']:+.1f}%"
        verdict = "REGRESSED" if previous["regressed"] else ("ok" if previous["gated"] else "not gated")
        lines.append(f"{row['page']:<10} {row['mode']:<9} inline {row['inline_chars']:>6} vs {previous['inline_chars']:>6} ({previous['file']})  {change:>7}  {verdict}")
    if comparison["baseline"] == "none" or not comparison["compared"]:
        lines.append(f"no previous build to compare: {comparison['note']}")
    else:
        lines.append(f"previous build: {comparison['compared']} reads compared ({comparison['gated_compared']} gated) against {', '.join(comparison['baseline_files'])}; "
                     + (f"REGRESSED: {', '.join(comparison['regressions'])}" if comparison["regressions"] else "no regression"))
    return lines


def self_test():
    from test_tokens_compare import main
    return main()


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        sys.exit(self_test())
    print("usage: tokens_compare.py --self-test (tokens.py imports the rest)", file=sys.stderr)
    sys.exit(2)
