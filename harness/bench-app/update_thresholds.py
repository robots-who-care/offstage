"""Writes the measured baseline of each app-bench metric into harness/thresholds.json.

    python3 -I harness/bench-app/update_thresholds.py <run dir> <thresholds.json>

For every metric whose `samples` jq expression yields one value per rep from the run's
native.jsonl, this sets baseline (median), baseline_reps, spread_rel (relative sample standard
deviation), ceiling (baseline x (1 + max(2 x spread, memory_margin_floor)), the rule check.zsh
validates), status "measured" and measured_run. Only those fields change, and the file is edited
in place so the rest of its layout stays as written. A metric with fewer than 5 samples is left
alone and named. A metric with a `budget` (the roadmap's M1 figure) gets a warning when the rule's
ceiling lands above it; the ceiling itself always follows the rule.

Exit 0 when every metric was updated, 1 when any was skipped.
"""

from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import rep_stats  # noqa: E402

MINIMUM_REPS = 5


def samples_for(metric: dict, jq_defs: str, results: Path, meta: dict) -> list[float]:
    """The metric's per-rep values from one run, via the same jq definitions check.zsh uses."""
    program = f"{jq_defs} {metric['samples']}"
    output = subprocess.run(["jq", "-s", "-c", "--argjson", "meta", json.dumps(meta), program, str(results)],
                            capture_output=True, text=True, check=True).stdout
    return [value for value in json.loads(output) if value is not None]


def format_number(value: float) -> str:
    return json.dumps(value)


def rewrite_metric(text: str, metric_id: str, fields: dict) -> str:
    """Replaces the baseline fields inside the metric's own object, leaving the rest as is."""
    start = text.index(f'"id": "{metric_id}"')
    end = text.index("\n    }", start)
    block = text[start:end]
    for key, value in fields.items():
        rendered = json.dumps(value)
        pattern = re.compile(rf'("{key}": )("[^"]*"|[-0-9.eE]+|null|true|false)')
        if pattern.search(block):
            block = pattern.sub(lambda match: match.group(1) + rendered, block, count=1)
        else:
            block = block.rstrip() + f', "{key}": {rendered}'
    return text[:start] + block + text[end:]


def main(argv: list[str]) -> int:
    run_dir, thresholds_path = Path(argv[0]), Path(argv[1])
    text = thresholds_path.read_text()
    document = json.loads(text)
    meta = json.loads((run_dir / "meta.json").read_text())
    results = run_dir / "native.jsonl"
    skipped = 0
    for metric in document["metrics"]:
        if "samples" not in metric:
            continue
        values = samples_for(metric, document["jq_defs"], results, meta)
        if len(values) < MINIMUM_REPS:
            print(f"thresholds: {metric['id']} left alone, {len(values)} samples (need {MINIMUM_REPS})")
            skipped += 1
            continue
        baseline = rep_stats.significant(rep_stats.median(values))
        spread = round(rep_stats.relative_spread(values), 4)
        ceiling = rep_stats.significant(rep_stats.ceiling(baseline, spread, document["memory_margin_floor"]))
        fields = {"baseline": baseline, "baseline_reps": len(values), "spread_rel": spread,
                  "status": "measured", "measured_run": run_dir.name}
        budget = metric.get("budget")
        if budget is not None and ceiling > budget:
            print(f"thresholds: WARNING {metric['id']} ceiling {ceiling} is above the M1 budget {budget}")
        fields["ceiling"] = ceiling
        text = rewrite_metric(text, metric["id"], fields)
        print(f"thresholds: {metric['id']} baseline {baseline} spread {spread} ceiling {ceiling} from {len(values)} reps")
    thresholds_path.write_text(text)
    json.loads(text)
    return 1 if skipped else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
