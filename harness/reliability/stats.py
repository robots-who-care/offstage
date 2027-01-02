"""Latency statistics for harness/reliability.zsh. Pure functions: no app, no clock."""

import math


def percentile(values, p):
    """The nearest-rank percentile: the smallest value with at least p percent of the values at or below it. So the p95
    of 50 values is the 48th smallest. None for an empty list."""
    if not values:
        return None
    if not 0 < p <= 100:
        raise ValueError(f"percentile {p} is outside (0, 100]")
    ordered = sorted(values)
    return ordered[max(math.ceil(p / 100 * len(ordered)), 1) - 1]


def summarize(latencies_ms):
    """Count, min, median, p95, max and mean of latencies in milliseconds, rounded to 0.1 ms."""
    if not latencies_ms:
        return {"n": 0, "min_ms": None, "p50_ms": None, "p95_ms": None, "max_ms": None, "mean_ms": None}
    return {
        "n": len(latencies_ms),
        "min_ms": round(min(latencies_ms), 1),
        "p50_ms": round(percentile(latencies_ms, 50), 1),
        "p95_ms": round(percentile(latencies_ms, 95), 1),
        "max_ms": round(max(latencies_ms), 1),
        "mean_ms": round(sum(latencies_ms) / len(latencies_ms), 1),
    }
