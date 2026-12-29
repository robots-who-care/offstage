"""harness/tokens.zsh's measurement: read the 5 corpus pages in the chosen modes through the real helper and app, and
with --fidelity judge each markdown read against the bar (harness/tokens_fidelity.py).

Prints one line per page and mode (and per page for fidelity) and writes the JSON result. Exit 0 within the cap and the
bar, 1 over the cap, when a default read regressed more than 10% against the previous build, or when any page misses the
bar, 2 on setup failure. The comparisons are in harness/tokens_compare.py. See harness/tokens.zsh."""

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/e2e"))

import mcp_relay_scenarios as scenarios  # noqa: E402

sys.path.insert(0, str(ROOT / "harness"))
import tokens_compare as compare  # noqa: E402
import tokens_fidelity as fidelity  # noqa: E402

CORPUS_SERVE = ROOT / "harness/corpus/serve.zsh"
RESULTS_DIR = ROOT / "harness/results/tokens"
# --mode: the default is the two modes the cap was set on; markdown (ofs-5uz.5) is chosen by name or with all.
MODE_CHOICES = {"default": ["text", "snapshot"], "text": ["text"], "snapshot": ["snapshot"], "markdown": ["markdown"],
                "all": ["text", "snapshot", "markdown"]}
MARKER_OPEN = "<untrusted-page-content>"
MARKER_CLOSE = "</untrusted-page-content>"


def corpus_pages():
    listing = subprocess.run(["/bin/zsh", str(CORPUS_SERVE), "--urls"], capture_output=True, text=True, timeout=30)
    pages = [line.split(" ", 1) for line in listing.stdout.splitlines() if line.strip()]
    if len(pages) != 5:
        raise RuntimeError(f"expected 5 corpus pages, got {pages}")
    return pages


def reply_text(response):
    result = (response or {}).get("result") or {}
    if result.get("isError") or not result.get("content"):
        raise RuntimeError(f"tool call failed: {str(response)[:300]}")
    return result["content"][0]["text"]


def spilled_file(text):
    """The spill file named in the reply's header lines, or None when the text came back whole."""
    header = text.partition(MARKER_OPEN)[0]
    for line in header.splitlines():
        if line.startswith("file: "):
            return Path(line[6:])
    return None


def full_body(text):
    """The whole result of a read or evaluate reply: the spill file when it spilled, else the block's body (after its
    notice, url and title lines and the blank line)."""
    spill = spilled_file(text)
    return (spill.read_text(encoding="utf-8") if spill else fidelity.page_body(text, MARKER_OPEN, MARKER_CLOSE)), spill


def measure(helper, url, mode, wait_ms=0, judge=False):
    """One page in one mode. Snapshot mode always saves the full snapshot to a file (ofs-vhe.6), so its full_chars
    is the file's size and spilled is always true; cut says whether the inline list was cut at the cap. wait_ms > 0
    waits that long between navigate and read, for content a page adds after navigate's settle (navigate settles
    before it replies since ofs-vhe.15); 0 reads as an agent would, right after navigate. judge (markdown, with --fidelity) then fetches
    the reference with the evaluate tool and reads text mode on the same load, and returns the page's fidelity too."""
    navigated = reply_text(helper.call("navigate", {"url": url}, timeout=90))
    if wait_ms > 0:
        time.sleep(wait_ms / 1000)
    text = reply_text(helper.call("read", {"mode": mode}, timeout=90))
    body, spill = full_body(text)
    row = {"inline_chars": len(text), "inline_bytes": len(text.encode()), "full_chars": len(body), "spilled": spill is not None,
           "navigate_chars": len(navigated), "navigate_settled": compare.navigate_settled(navigated)}
    if mode == "snapshot":
        header = text.partition(MARKER_OPEN)[0].splitlines()
        row["cut"] = any(line.startswith("cut: ") for line in header)
        row["inline_refs"] = text.partition(MARKER_OPEN)[2].count("[ref=")
        row["file_refs"] = sum(1 for line in body.splitlines() if not line.startswith("#") and "[ref=" in line)
    if not judge:
        return row, None
    page_url = fidelity.page_url(text, MARKER_OPEN)
    if not page_url:
        raise RuntimeError(f"{url}: the markdown reply has no url line")
    evaluated = reply_text(helper.call("evaluate", {"script": fidelity.REFERENCE_SCRIPT}, timeout=90))
    reference = json.loads(full_body(evaluated)[0])
    if str(reference.get("url", "")).split("#", 1)[0] != page_url.split("#", 1)[0]:
        raise RuntimeError(f"{url}: the page moved to {reference.get('url')} between the markdown read and the reference")
    plain = full_body(reply_text(helper.call("read", {"mode": "text"}, timeout=90)))[0]
    return row, {"url": page_url, **fidelity.compute(reference, body, plain, page_url)}


def fingerprint(helper):
    """navigator.webdriver, the user agent and document.visibilityState, from the evaluate tool in the tab just read.
    Recorded, never judged; a failure is recorded as an error and does not fail the run."""
    try:
        evaluated = reply_text(helper.call("evaluate", {"script": compare.FINGERPRINT_SCRIPT}, timeout=90))
        facts = json.loads(full_body(evaluated)[0])
        return {"world": compare.FINGERPRINT_WORLD, "url": facts.get("url"), "navigator_webdriver": facts.get("webdriver"),
                "user_agent": facts.get("userAgent"), "visibility_state": facts.get("visibilityState")}
    except Exception as failure:  # noqa: BLE001 - recorded, not judged
        return {"world": compare.FINGERPRINT_WORLD, "error": str(failure)[:300]}


def run(modes, wait_ms, judge):
    helper = scenarios.Helper()
    try:
        if helper.handshake() is None:
            raise RuntimeError("initialize was not answered")
        rows, pages, prints = [], [], []
        for page_id, url in corpus_pages():
            for index, mode in enumerate(modes):
                row, judged = measure(helper, url, mode, wait_ms, judge=judge and mode == "markdown")
                rows.append({"page": page_id, "mode": mode, **row})
                if index == 0:  # once per page, in the tab its first read just used
                    prints.append({"page": page_id, **fingerprint(helper)})
                if judged:
                    pages.append({"page": page_id, "spilled": row["spilled"], **judged})
    finally:
        helper.stop()
    return rows, pages, prints


def fingerprint_line(print_):
    if "error" in print_:
        return f"{print_['page']:<10} fingerprint unavailable: {print_['error']}"
    return (f"{print_['page']:<10} fingerprint ({print_['world']} world)  webdriver {print_['navigator_webdriver']}  "
            f"visibility {print_['visibility_state']}  UA {print_['user_agent']}")


def fidelity_line(page):
    def share(name):
        return f"{page[name]['present']}/{page[name]['total']}"
    verdict = "; ".join(page["misses"]) if page["misses"] else "meets the bar"
    return (f"{page['page']:<10} markdown  headings {share('headings'):>7} (spike's rule {share('headings_strict')})  "
            f"rendered links {share('rendered_links'):>9}  "
            f"off-page {share('off_page_links'):>9}  markdown {page['markdown_chars']:>7}  text {page['text_chars']:>7}  "
            f"without targets {page['without_targets_ratio']:.3f}  ratio {page['size_ratio']:.3f} (bound {page['lower_bound']:.3f})  "
            f"spilled {page['spilled']}: {verdict}")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--cap", type=int, required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--git-sha", required=True)
    parser.add_argument("--timestamp", required=True)
    parser.add_argument("--wait-ms", type=int, default=0)
    parser.add_argument("--mode", choices=sorted(MODE_CHOICES), default="default")
    parser.add_argument("--fidelity", action="store_true")
    parser.add_argument("--baseline", help="a result file to compare against, instead of the newest earlier result of another build")
    arguments = parser.parse_args()
    modes = list(MODE_CHOICES[arguments.mode])
    if arguments.fidelity and "markdown" not in modes:
        modes.append("markdown")
    explicit = None
    if arguments.baseline:
        path = Path(arguments.baseline)
        try:
            data = json.loads(path.read_text())
            assert isinstance(data, dict) and isinstance(data.get("rows"), list)
        except (OSError, ValueError, AssertionError):
            print(f"tokens.zsh: --baseline {path} is not a readable tokens result", file=sys.stderr)
            return 2
        if compare.result_wait_ms(data) != arguments.wait_ms:
            print(f"tokens.zsh: --baseline {path.name} has wait_ms {compare.result_wait_ms(data)}, this run {arguments.wait_ms}; reads taken at different waits are not comparable", file=sys.stderr)
            return 2
        explicit = (path.name, data)
    try:
        rows, pages, prints = run(modes, arguments.wait_ms, arguments.fidelity)
    except Exception as failure:  # noqa: BLE001 - any setup or call failure is exit 2 with its reason
        print(f"tokens.zsh: {failure}", file=sys.stderr)
        return 2
    over = [row for row in rows if row["inline_chars"] > arguments.cap]
    for row in rows:
        row["playwright"] = compare.playwright_fields(row["page"], row["inline_chars"], row["full_chars"])
    # Every navigate of this build settles before it replies (ofs-vhe.15); a run where one did not is not the same
    # measurement as a settled run, so it is compared only with runs like it.
    navigate_settles = all(row["navigate_settled"] for row in rows)
    if explicit and compare.result_navigate_settles(explicit[1]) != navigate_settles:
        print(f"tokens.zsh: --baseline {explicit[0]} has navigate_settles {compare.result_navigate_settles(explicit[1])}, this run {navigate_settles}; "
              "reads taken before and after the settle are not comparable", file=sys.stderr)
        return 2
    candidates = [] if explicit else compare.load_results(RESULTS_DIR, exclude=[arguments.out])
    comparison = compare.compare(rows, candidates, arguments.git_sha, arguments.wait_ms, explicit=explicit,
                                 navigate_settles=navigate_settles)
    if explicit and explicit[1].get("git_sha") == arguments.git_sha:
        comparison["note"] = "the explicit baseline is a result of this same build (same git_sha)"
    result = {
        "schema": 1, "git_sha": arguments.git_sha, "timestamp": arguments.timestamp, "cap": arguments.cap,
        "unit": "Unicode scalars", "wait_ms": arguments.wait_ms, "navigate_settles": navigate_settles, "modes": modes, "max_inline_chars": max(row["inline_chars"] for row in rows),
        "over_cap": [f"{row['page']}/{row['mode']}" for row in over], "rows": rows,
        "playwright": {**compare.PLAYWRIGHT, "ratio_note": compare.RATIO_NOTE},
        "comparison": comparison, "fingerprints": prints,
    }
    missed = [page["page"] for page in pages if page["misses"]]
    if arguments.fidelity:
        result["fidelity"] = {"bar": fidelity.BAR, "pages": pages, "missed": missed}
    Path(arguments.out).write_text(json.dumps(result, indent=2) + "\n")
    for row in rows:
        extra = f"  refs inline {row['inline_refs']} of {row['file_refs']}{'  cut' if row['cut'] else ''}" if row["mode"] == "snapshot" else ""
        print(f"{row['page']:<10} {row['mode']:<9} inline {row['inline_chars']:>6}  full {row['full_chars']:>7}  spilled {row['spilled']}{extra}")
    for page in pages:
        print(fidelity_line(page))
    for line in compare.comparison_lines(rows, comparison):
        print(line)
    for print_ in prints:
        print(fingerprint_line(print_))
    print(f"fingerprints: {sum(1 for print_ in prints if 'error' not in print_)} of {len(prints)} read")
    print(f"max inline {result['max_inline_chars']} against cap {arguments.cap}: {'OVER' if over else 'ok'}; wrote {arguments.out}")
    if arguments.fidelity:
        print(f"markdown fidelity: {len(pages) - len(missed)} of {len(pages)} pages meet the bar" + (f"; missed: {', '.join(missed)}" if missed else ""))
    if comparison["regressions"]:
        print(f"tokens.zsh: REGRESSION over {compare.THRESHOLD_PERCENT}% against the previous build: {', '.join(comparison['regressions'])}")
    return compare.exit_status(over, comparison["regressions"], missed)


if __name__ == "__main__":
    sys.exit(main())
