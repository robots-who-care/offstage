import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import stats  # noqa: E402


class PercentileTests(unittest.TestCase):
    def test_p95_of_fifty_is_the_48th_smallest(self):
        values = list(range(1, 51))
        self.assertEqual(stats.percentile(values, 95), 48)

    def test_order_does_not_matter(self):
        self.assertEqual(stats.percentile([5, 1, 4, 2, 3], 50), 3)

    def test_the_maximum_at_100_and_the_minimum_for_a_tiny_p(self):
        self.assertEqual(stats.percentile([3, 9, 1], 100), 9)
        self.assertEqual(stats.percentile([3, 9, 1], 0.1), 1)

    def test_one_value(self):
        self.assertEqual(stats.percentile([7], 95), 7)

    def test_empty_is_none(self):
        self.assertIsNone(stats.percentile([], 95))

    def test_p_outside_the_range_is_refused(self):
        for bad in (0, -1, 101):
            with self.assertRaises(ValueError):
                stats.percentile([1], bad)


class SummarizeTests(unittest.TestCase):
    def test_summary_of_fifty(self):
        summary = stats.summarize([float(n) for n in range(1, 51)])
        self.assertEqual(summary, {"n": 50, "min_ms": 1.0, "p50_ms": 25.0, "p95_ms": 48.0, "max_ms": 50.0, "mean_ms": 25.5})

    def test_empty_summary_has_no_numbers(self):
        self.assertEqual(stats.summarize([])["p95_ms"], None)
        self.assertEqual(stats.summarize([])["n"], 0)


if __name__ == "__main__":
    unittest.main()
