"""Summarizes an app bench run: per-step medians and spread, and every step whose WebContent
process count differs between reps (the usual count is the most common one).

    python3 -I harness/bench-app/summarize_app.py <run dir> [--load-start "<loadavg>"]

Writes <run dir>/summary.json, adds the load average and uptime to meta.json, and prints a table.
Exit 0 always when the results file parses; flags are information, not failures.
"""

from __future__ import annotations

import argparse
import collections
import json
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import rep_stats  # noqa: E402


def read_rows(run_dir: Path) -> list[dict]:
    return [json.loads(line) for line in (run_dir / "native.jsonl").read_text().splitlines() if line.strip()]


def row_name(row: dict) -> str:
    """The scenario, with its variant when it has one (unload_floor[network-kept])."""
    return f'{row["scenario"]}[{row["variant"]}]' if row.get("variant") else row["scenario"]


def step_table(rows: list[dict]) -> dict:
    """{scenario: {step label: [step dict per rep]}} in the order the rows were written."""
    table: dict = collections.defaultdict(lambda: collections.defaultdict(list))
    for row in rows:
        for step in row["steps"]:
            table[row_name(row)][step["label"]].append(step)
    return table


def process_count_flags(table: dict) -> list[dict]:
    """Steps whose WebContent count is not the same in every rep."""
    flags = []
    for scenario, steps in table.items():
        for label, samples in steps.items():
            counts = [step["kinds"].get("WebContent", 0) for step in samples]
            usual = collections.Counter(counts).most_common(1)[0][0]
            if len(set(counts)) > 1:
                flags.append({"scenario": scenario, "step": label, "usualWebContent": usual, "perRep": counts,
                              "fpMBPerRep": [round(step["fpMB"], 1) for step in samples]})
    return flags


def summarize(rows: list[dict]) -> dict:
    table = step_table(rows)
    steps = {}
    for scenario, by_label in table.items():
        for label, samples in by_label.items():
            footprints = [step["fpMB"] for step in samples]
            steps[f"{scenario}/{label}"] = {
                "reps": len(samples), "fpMBMedian": round(rep_stats.median(footprints), 1),
                "fpMBSpreadRel": round(rep_stats.relative_spread(footprints), 4),
                "webContent": [step["kinds"].get("WebContent", 0) for step in samples],
                "processes": [step["n"] for step in samples]}
    launches = [row["launchMs"] for row in rows if row.get("launchMs") is not None]
    blanks = [row["firstBlankPageMs"] for row in rows if "firstBlankPageMs" in row]
    return {
        "rows": len(rows), "errors": {f'{row_name(row)}#{row["rep"]}': row["errors"] for row in rows if row["errors"]},
        "launchMs": {"median": rep_stats.median(launches), "spreadRel": rep_stats.relative_spread(launches),
                     "values": launches} if launches else None,
        "firstBlankPageMs": {"median": rep_stats.median(blanks), "spreadRel": rep_stats.relative_spread(blanks),
                             "values": blanks} if blanks else None,
        "externalConnections": {f'{row_name(row)}#{row["rep"]}': row["externalConnections"]
                                for row in rows if row.get("externalConnections")},
        "invisibilityCounters": [row["counters"] for row in rows if any(row.get("counters", {}).values())],
        "loadAverages": [row.get("loadStart") for row in rows],
        "processCountFlags": process_count_flags(step_table(rows)),
        "steps": steps,
    }


def add_load_to_meta(run_dir: Path, load_start: str | None) -> None:
    meta_path = run_dir / "meta.json"
    meta = json.loads(meta_path.read_text())
    meta["load_start"] = load_start
    meta["load_end"] = subprocess.run(["/usr/sbin/sysctl", "-n", "vm.loadavg"], capture_output=True, text=True).stdout.strip()
    meta["uptime"] = subprocess.run(["/usr/bin/uptime"], capture_output=True, text=True).stdout.strip()
    meta_path.write_text(json.dumps(meta, indent=2))


def print_report(summary: dict) -> None:
    print(f"app bench: {summary['rows']} rows")
    for name in ("launchMs", "firstBlankPageMs"):
        stats = summary[name]
        if stats:
            print(f"  {name}: median {stats['median']:.1f}, relative spread {stats['spreadRel']:.3f}, values {stats['values']}")
    for name, stats in summary["steps"].items():
        print(f"  {name}: median {stats['fpMBMedian']} MB, spread {stats['fpMBSpreadRel']:.3f}, "
              f"WebContent {stats['webContent']}, processes {stats['processes']}")
    for flag in summary["processCountFlags"]:
        print(f"  FLAG process count differs: {flag}")
    if not summary["processCountFlags"]:
        print("  process counts: the same in every rep")
    for key in ("errors", "externalConnections", "invisibilityCounters"):
        if summary[key]:
            print(f"  {key}: {summary[key]}")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("run_dir", type=Path)
    parser.add_argument("--load-start")
    arguments = parser.parse_args(argv)
    summary = summarize(read_rows(arguments.run_dir))
    (arguments.run_dir / "summary.json").write_text(json.dumps(summary, indent=2))
    add_load_to_meta(arguments.run_dir, arguments.load_start)
    print_report(summary)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
