"""Offline checks of harness/tokens_compare.py (ofs-5uz.16): baseline selection, the 10% rule at its edges, the comparison
fields and the exit status, on synthetic results. Starts nothing.

    python3 -B -I harness/test_tokens_compare.py
    python3 -B -I harness/tokens_compare.py --self-test     (the same)
"""

import json
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import tokens_compare as tc  # noqa: E402

PAGES = ["bbc", "github", "wikipedia", "react", "mdn"]
CLEAN = "a" * 40
OTHER = "b" * 40
DIRTY = "uncommitted-0123456789ab"


def result(sha, values=None, wait_ms=0, modes=("text", "snapshot"), omit_wait=False):
    """A result as tokens.py writes it: values maps page/mode to inline_chars (default 1000 for all)."""
    values = values or {}
    rows = [{"page": page, "mode": mode, "inline_chars": values.get(f"{page}/{mode}", 1000), "full_chars": 5000, "spilled": True}
            for page in PAGES for mode in modes]
    data = {"schema": 1, "git_sha": sha, "wait_ms": wait_ms, "rows": rows}
    if omit_wait:
        del data["wait_ms"]
    return data


def current(values=None, modes=("text", "snapshot")):
    return result("unused", values, modes=modes)["rows"]


class Regression(unittest.TestCase):
    def test_edges(self):
        self.assertFalse(tc.regressed(1000, 1100))   # exactly +10.0%
        self.assertTrue(tc.regressed(1000, 1101))    # +10.1%
        self.assertFalse(tc.regressed(1000, 900))    # smaller
        self.assertFalse(tc.regressed(1000, 1000))
        self.assertFalse(tc.regressed(0, 50))        # no usable previous value
        self.assertTrue(tc.regressed(7, 8))          # +14.3% on a tiny value
        self.assertFalse(tc.regressed(10, 11))       # exactly +10%

    def test_one_page_grows_10_1_percent_fails_and_10_0_passes(self):
        previous = [("p.json", result(OTHER))]
        rows = current({"github/snapshot": 1101})
        block = tc.compare(rows, previous, CLEAN, 0)
        self.assertEqual(block["regressions"], ["github/snapshot"])
        self.assertEqual(tc.exit_status([], block["regressions"]), 1)
        rows = current({"github/snapshot": 1100})
        block = tc.compare(rows, previous, CLEAN, 0)
        self.assertEqual(block["regressions"], [])
        self.assertEqual(tc.exit_status([], block["regressions"]), 0)
        self.assertEqual(rows[3]["previous"]["change_percent"], 10.0)
        self.assertFalse(rows[3]["previous"]["regressed"])

    def test_markdown_is_compared_not_gated(self):
        previous = [("p.json", result(OTHER, modes=("text", "snapshot", "markdown")))]
        rows = current({"bbc/markdown": 5000}, modes=("text", "snapshot", "markdown"))
        block = tc.compare(rows, previous, CLEAN, 0)
        self.assertEqual(block["regressions"], [])
        md = next(row for row in rows if row["mode"] == "markdown" and row["page"] == "bbc")
        self.assertEqual(md["previous"]["change_percent"], 400.0)
        self.assertFalse(md["previous"]["gated"])
        self.assertEqual(block["compared"], 15)
        self.assertEqual(block["gated_compared"], 10)


class Selection(unittest.TestCase):
    def pick(self, candidates, sha=CLEAN, wait_ms=0, explicit=None, navigate_settles=False):
        rows = current()
        block = tc.compare(rows, candidates, sha, wait_ms, explicit=explicit, navigate_settles=navigate_settles)
        return rows, block

    def test_same_sha_is_never_the_baseline(self):
        rows, block = self.pick([("same.json", result(CLEAN, {"bbc/text": 1}))])
        self.assertEqual(block["baseline"], "none")
        self.assertEqual(block["regressions"], [])
        self.assertTrue(all(row["previous"] is None for row in rows))
        self.assertIn("note", block)

    def test_same_sha_file_is_skipped_for_an_older_other_build(self):
        # the newest file is the same build (a rerun): the older file of another build is the baseline
        rows, block = self.pick([("new.json", result(CLEAN, {"bbc/text": 1})), ("old.json", result(OTHER))])
        self.assertEqual(block["baseline_files"], ["old.json"])
        self.assertEqual(rows[0]["previous"]["file"], "old.json")

    def test_newest_other_build_wins(self):
        rows, block = self.pick([("n.json", result(OTHER, {"bbc/text": 900})), ("o.json", result("c" * 40))])
        self.assertEqual(rows[0]["previous"]["inline_chars"], 900)
        self.assertEqual(block["baseline_files"], ["n.json"])

    def test_dirty_shas(self):
        # same dirty digest = same build; another digest = another build; a dirty run after a clean one is another build
        self.assertEqual(self.pick([("d.json", result(DIRTY))], sha=DIRTY)[1]["baseline"], "none")
        self.assertEqual(self.pick([("d.json", result("uncommitted-ffffffffffff"))], sha=DIRTY)[1]["baseline"], "previous build")
        self.assertEqual(self.pick([("c.json", result(CLEAN))], sha=DIRTY)[1]["baseline"], "previous build")
        self.assertEqual(self.pick([("d.json", result(DIRTY))], sha=CLEAN)[1]["baseline"], "previous build")

    def test_wait_ms_must_match(self):
        self.assertEqual(self.pick([("w.json", result(OTHER, wait_ms=3000))], wait_ms=0)[1]["baseline"], "none")
        self.assertEqual(self.pick([("w.json", result(OTHER, wait_ms=3000))], wait_ms=3000)[1]["baseline"], "previous build")
        # a file from before wait_ms existed ran right after navigate
        self.assertEqual(self.pick([("w.json", result(OTHER, omit_wait=True))], wait_ms=0)[1]["baseline"], "previous build")
        self.assertEqual(self.pick([("w.json", result(OTHER, omit_wait=True))], wait_ms=500)[1]["baseline"], "none")

    def test_navigate_settles_must_match(self):
        settled = dict(result(OTHER), navigate_settles=True)
        # a file from before the settle (no field) read right after the load: not a baseline for a settled run
        self.assertEqual(self.pick([("pre.json", result(OTHER))], navigate_settles=True)[1]["baseline"], "none")
        self.assertEqual(self.pick([("pre.json", result(OTHER))], navigate_settles=False)[1]["baseline"], "previous build")
        self.assertEqual(self.pick([("s.json", settled)], navigate_settles=True)[1]["baseline"], "previous build")
        self.assertEqual(self.pick([("s.json", settled)], navigate_settles=False)[1]["baseline"], "none")
        # the newest settled file wins over a newer pre-settle one
        rows, block = self.pick([("pre.json", result(OTHER, {"bbc/text": 1})), ("s.json", settled)], navigate_settles=True)
        self.assertEqual(block["baseline_files"], ["s.json"])
        self.assertFalse(tc.result_navigate_settles({"navigate_settles": "yes"}))

    def test_navigate_settled_reads_the_reply(self):
        self.assertTrue(tc.navigate_settled("url: http://x/\nsettled in 512 ms\n"))
        self.assertTrue(tc.navigate_settled("not settled after 10 s: the page was still loading. The action..."))
        self.assertTrue(tc.navigate_settled("settled in 1.2 s, on the page's load and DOM quiet alone"))
        self.assertFalse(tc.navigate_settled("url: http://x/\ntitle: Example\n"))
        self.assertFalse(tc.navigate_settled("unsettled"))

    def test_must_cover_page_and_mode_per_read(self):
        # the newest other-build file has text only; snapshot falls back to the older file that has it
        rows, block = self.pick([("t.json", result(OTHER, modes=("text",))), ("s.json", result("c" * 40, {"bbc/snapshot": 500}))])
        self.assertEqual(rows[0]["previous"]["file"], "t.json")
        self.assertEqual(rows[1]["previous"]["file"], "s.json")
        self.assertEqual(rows[1]["previous"]["inline_chars"], 500)
        self.assertEqual(block["baseline_files"], ["t.json", "s.json"])
        self.assertEqual(block["regressions"], ["bbc/snapshot"])   # 1000 against that file's 500

    def test_missing_or_bad_rows_are_not_covered(self):
        broken = {"git_sha": OTHER, "rows": [{"page": "bbc", "mode": "text"}, "x", {"page": "bbc", "mode": "text", "inline_chars": "9"}]}
        self.assertEqual(self.pick([("b.json", broken)])[1]["baseline"], "none")
        self.assertEqual(self.pick([("n.json", {"rows": result(OTHER)["rows"]})])[1]["baseline"], "none")  # no git_sha

    def test_failed_results_are_never_a_baseline(self):
        regressed = result(OTHER, {"bbc/text": 1})
        regressed["comparison"] = {"regressions": ["bbc/text"]}
        over = result("c" * 40)
        over["over_cap"] = ["github/text"]
        good = result("d" * 40, {"bbc/text": 900})
        rows, block = self.pick([("r.json", regressed), ("o.json", over), ("g.json", good)])
        self.assertEqual(block["baseline_files"], ["g.json"])
        self.assertEqual(rows[0]["previous"]["inline_chars"], 900)
        clean = result(OTHER)
        clean["comparison"] = {"regressions": []}
        clean["over_cap"] = []
        self.assertEqual(self.pick([("c.json", clean)])[1]["baseline_files"], ["c.json"])

    def test_explicit_baseline_covering_nothing_is_noted(self):
        rows, block = self.pick([], explicit=("e.json", result(OTHER, modes=("markdown",))))
        self.assertEqual((block["baseline"], block["compared"]), ("explicit", 0))
        self.assertIn("note", block)
        self.assertIn("no previous build", "\n".join(tc.comparison_lines(rows, block)))

    def test_no_previous(self):
        rows, block = self.pick([])
        self.assertEqual((block["baseline"], block["compared"], block["regressions"]), ("none", 0, []))

    def test_explicit_baseline_is_used_as_given(self):
        explicit = ("e.json", result(CLEAN, {"bbc/text": 800}))   # even the same sha, when asked for
        rows, block = self.pick([("n.json", result(OTHER))], explicit=explicit)
        self.assertEqual(block["baseline"], "explicit")
        self.assertEqual(block["baseline_files"], ["e.json"])
        self.assertEqual(rows[0]["previous"]["inline_chars"], 800)
        self.assertEqual(block["regressions"], ["bbc/text"])      # 1000 vs 800 is +25%

    def test_explicit_baseline_missing_a_mode_leaves_that_read_uncompared(self):
        rows, block = self.pick([], explicit=("e.json", result(OTHER, modes=("text",))))
        self.assertEqual(block["compared"], 5)
        self.assertIsNone(rows[1]["previous"])


class Fields(unittest.TestCase):
    def test_comparison_fields(self):
        rows = current({"bbc/text": 1100})
        block = tc.compare(rows, [("p.json", result(OTHER))], CLEAN, 0)
        self.assertEqual(rows[0]["previous"], {"file": "p.json", "git_sha": OTHER, "inline_chars": 1000, "change_percent": 10.0,
                                               "gated": True, "regressed": False})
        for key in ("rule", "threshold_percent", "gated_modes", "baseline", "baseline_files", "compared", "gated_compared", "regressions"):
            self.assertIn(key, block)
        self.assertEqual(block["gated_modes"], ["text", "snapshot"])
        json.dumps(block)

    def test_playwright_fields(self):
        fields = tc.playwright_fields("bbc", 2300, 46000)
        self.assertEqual(fields, {"snapshot_chars": 46000, "rounded": True, "inline_ratio": 0.05, "full_ratio": 1.0})
        self.assertEqual(tc.playwright_fields("wikipedia", 4059, 974000)["inline_ratio"], 0.0042)
        self.assertIsNone(tc.playwright_fields("nowhere", 1, 1))
        self.assertEqual(sorted(tc.PLAYWRIGHT["snapshot_chars"]), sorted(PAGES))
        self.assertEqual(tc.PLAYWRIGHT["navigate_stub_chars"], [224, 502])

    def test_tables_print(self):
        rows = current({"bbc/text": 1101})
        for row in rows:
            row["navigate_chars"] = 300
            row["playwright"] = tc.playwright_fields(row["page"], row["inline_chars"], row["full_chars"])
        block = tc.compare(rows, [("p.json", result(OTHER))], CLEAN, 0)
        text = "\n".join(tc.comparison_lines(rows, block))
        self.assertIn("REGRESSED", text)
        self.assertIn("+10.1%", text)
        self.assertIn("224-502", text)
        none = tc.compare(current(), [], CLEAN, 0)
        self.assertIn("no previous build", "\n".join(tc.comparison_lines(current(), none)))


class LoadAndExit(unittest.TestCase):
    def test_load_results_newest_first_skipping_exclusions_and_junk(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for stamp in ("20261201T000000Z", "20261203T000000Z", "20261202T000000Z"):
                (root / f"{stamp}.json").write_text(json.dumps(result(OTHER)))
            (root / "20261204T000000Z.json").write_text("{not json")
            (root / "20261205T000000Z.json").write_text(json.dumps([1]))
            names = [name for name, _ in tc.load_results(root, exclude=[root / "20261203T000000Z.json"])]
            self.assertEqual(names, ["20261202T000000Z.json", "20261201T000000Z.json"])

    def test_exit_status(self):
        self.assertEqual(tc.exit_status([], []), 0)
        self.assertEqual(tc.exit_status(["bbc/text"], []), 1)        # over the cap
        self.assertEqual(tc.exit_status([], ["bbc/text"]), 1)        # regressed
        self.assertEqual(tc.exit_status([], [], ["bbc"]), 1)         # fidelity missed
        self.assertEqual(tc.exit_status([], [], []), 0)


def main():
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    outcome = unittest.TextTestRunner(verbosity=1).run(suite)
    return 0 if outcome.wasSuccessful() else 1


if __name__ == "__main__":
    sys.exit(main())
