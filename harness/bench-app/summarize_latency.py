"""Summarizes an app bench run's wake, restore, unload-floor and paired rows (ofs-3jg.1).

    python3 -I harness/bench-app/summarize_latency.py <run dir> [--idle-dir DIR --git-sha SHA]

Writes <run dir>/latency.json (p50 and p95 per route and page for wake, per page for restore, the unload floor per
variant and step, and the persistent-store and hosting pairs side by side) and prints a table. With --idle-dir it also
writes the results harness/check.zsh judges as wake_p95_ms and restore_p95_ms: <idle dir>/<run>-wake.json and
<idle dir>/<run>-restore.json, each with git_sha (the product's sources, `harness_git_sha . Sources`) and reps; a run
that cannot stand for a metric (a dwell under 90 s, no counted trial) writes no file for it and says why.
Exit 0 when the results file parses.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import latency  # noqa: E402


def read_rows(run_dir: Path) -> list[dict]:
    path = run_dir / "native.jsonl"
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()] if path.exists() else []


def summarize(rows: list[dict]) -> dict:
    return {"wake": latency.summarize_wake(rows), "restore": latency.summarize_restore(rows),
            "unloadFloor": latency.summarize_unload_floor(rows), "pairs": latency.summarize_pairs(rows)}


def source_name(run_dir: Path) -> str:
    """The run folder as check.zsh's users name it: from harness/ when it is inside the repository's results."""
    parts = run_dir.resolve().parts
    return "/".join(parts[parts.index("harness"):]) if "harness" in parts else str(run_dir)


def write_idle_results(summary: dict, run_dir: Path, idle_dir: Path, git_sha: str) -> list[str]:
    """Writes each judged result the run can stand for; returns one line per metric saying what happened."""
    lines = []
    source = source_name(run_dir)
    for name, (result, why) in (("wake", latency.wake_result(summary["wake"], git_sha, source)),
                                ("restore", latency.restore_result(summary["restore"], git_sha, source))):
        if summary[name] is None:
            continue
        if result is None:
            lines.append(f"{name}: no result file ({why})")
            continue
        idle_dir.mkdir(parents=True, exist_ok=True)
        path = idle_dir / f"{run_dir.name}-{name}.json"
        path.write_text(json.dumps(result, indent=1) + "\n")
        lines.append(f"{name}: {path} ({name}_p95_ms {result[f'{name}_p95_ms']}, reps {result['reps']})")
    return lines


def report(summary: dict) -> list[str]:
    lines = []
    wake = summary["wake"]
    if wake:
        lines.append(f"wake: dwell {wake['dwellS']} s, {wake['trialsWanted']} trials wanted per route and page")
        for route, value in wake["byRoute"].items():
            lines.append(f"  {route} ({value['hosting']}): {value['effectMs']}")
        for cell in wake["cells"]:
            lines.append(f"  {cell['route']} page {cell['pageIndex']}: valid {cell['valid']}, effect {cell['effectMs']}, "
                         f"call {cell['callMs']}" + (f", not counted {cell['invalid']}" if cell["invalid"] else "")
                         + (f", dropped {cell['dropped']}" if cell["dropped"] else ""))
    restore = summary["restore"]
    if restore:
        lines.append(f"restore: first action {restore['firstAction']}, load {restore['loadMs']}, to first action {restore['firstActionMs']}")
        for page in restore["pages"]:
            lines.append(f"  page {page['pageIndex']}: valid {page['valid']}, load {page['loadMs']}, first action {page['firstActionMs']}"
                         + (f", not counted {page['invalid']}" if page["invalid"] else ""))
    for variant, steps in (summary["unloadFloor"] or {}).items():
        for label, entry in steps.items():
            lines.append(f"unload_floor {variant} {label}: median {entry['fpMBMedian']} MB, WebContent {entry['webContent']}, "
                         f"Networking {entry['networking']}")
    for name, pair in summary["pairs"].items():
        lines.append(f"{name}: footprint medians {pair['fpMBMedian']}, idle CPU medians {pair['idleCpuSecMedian']}")
    return lines


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("run_dir", type=Path)
    parser.add_argument("--idle-dir", type=Path)
    parser.add_argument("--git-sha")
    arguments = parser.parse_args(argv)
    if arguments.idle_dir and not arguments.git_sha:
        parser.error("--idle-dir needs --git-sha")
    summary = summarize(read_rows(arguments.run_dir))
    if not any(summary.values()):
        return 0
    (arguments.run_dir / "latency.json").write_text(json.dumps(summary, indent=1) + "\n")
    lines = report(summary)
    if arguments.idle_dir:
        lines += write_idle_results(summary, arguments.run_dir, arguments.idle_dir, arguments.git_sha)
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
