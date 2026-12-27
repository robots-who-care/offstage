"""Median and relative spread over reps, as harness/bench.md defines them."""

from __future__ import annotations

import statistics


def median(values: list[float]) -> float:
    return statistics.median(values)


def relative_spread(values: list[float]) -> float:
    """Sample standard deviation over the mean (0 for a single value or a zero mean)."""
    if len(values) < 2:
        return 0.0
    mean = statistics.fmean(values)
    return statistics.stdev(values) / mean if mean else 0.0


def ceiling(baseline: float, spread: float, margin_floor: float) -> float:
    """baseline x (1 + max(2 x spread, margin floor)): the rule check.zsh validates."""
    return baseline * (1 + max(2 * spread, margin_floor))


def significant(value: float, digits: int = 4) -> float:
    return float(f"{value:.{digits}g}")
