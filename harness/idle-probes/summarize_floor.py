"""Summarizes a floor_probe.py run (ofs-3jg.9) and writes the result harness/check.zsh reads.

    python3 -I summarize_floor.py DIR --git-sha SHA [--idle-result harness/results/idle/<ts>-floor.json]

Prints, per process kind, when it exited (seconds after the helpers ended) in each rep, and the
footprint at each sample. With --idle-result it writes {git_sha, reps, total_footprint_mb,
floor_sample, per_kind_fate}, where total_footprint_mb is the median over reps of the last sample
(+300 s), the figure floor_total_footprint_mb in harness/thresholds.json judges.
"""

from __future__ import annotations

import argparse
import json
import statistics
from pathlib import Path

SHORT = {"com.apple.WebKit.WebContent": "WebContent", "com.apple.WebKit.GPU": "GPU",
         "com.apple.WebKit.Networking": "Networking", "com.apple.audio.SandboxHelper": "audio helper",
         "SetStoreUpdateService": "SetStoreUpdateService"}


def load_reps(directory: Path) -> list[dict]:
    return [json.loads(line) for line in (directory / "floor.jsonl").read_text().splitlines() if line.strip()]


def fates(rep: dict) -> dict[str, str]:
    """Per kind: when the last pid of the kind exited (s after helpers ended), or 'stays'."""
    ended = rep["helpersEndedAt_s"]
    by_kind: dict[str, list] = {}
    for record in rep["processes"].values():
        by_kind.setdefault(SHORT.get(record["name"], record["name"]), []).append(record["exited_s"])
    result = {}
    for kind, exits in sorted(by_kind.items()):
        if any(exit_time is None for exit_time in exits):
            result[kind] = "stays"
        else:
            result[kind] = f"exits {round(max(exits) - ended, 1)} s after the helpers end"
    return result


def last_sample(rep: dict) -> dict:
    return rep["samples"][-1]


def summarize(reps: list[dict]) -> dict:
    labels = [sample["label"] for sample in reps[0]["samples"]]
    footprints = {label: [next(s for s in rep["samples"] if s["label"] == label).get("totalMB") for rep in reps] for label in labels}
    final_kinds = [sorted(SHORT.get(p["name"], p["name"]) for p in last_sample(rep)["processes"]) for rep in reps]
    return {"reps": len(reps), "footprintsMB": footprints,
            "medianMB": {label: round(statistics.median(values), 2) for label, values in footprints.items() if None not in values},
            "fatesByRep": [fates(rep) for rep in reps], "finalProcesses": final_kinds,
            "finalHostMB": [round(last_sample(rep)["hostMB"], 2) for rep in reps]}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("directory")
    parser.add_argument("--git-sha", required=True)
    parser.add_argument("--idle-result")
    arguments = parser.parse_args()
    reps = load_reps(Path(arguments.directory))
    summary = summarize(reps)
    print(json.dumps(summary, indent=1))
    (Path(arguments.directory) / "summary.json").write_text(json.dumps(summary, indent=1) + "\n")
    if arguments.idle_result:
        result = {"git_sha": arguments.git_sha, "reps": len(reps), "total_footprint_mb": summary["medianMB"][reps[0]["samples"][-1]["label"]],
                  "samples_mb": summary["footprintsMB"][reps[0]["samples"][-1]["label"]], "source": str(arguments.directory),
                  "fatesByRep": summary["fatesByRep"]}
        Path(arguments.idle_result).parent.mkdir(parents=True, exist_ok=True)
        Path(arguments.idle_result).write_text(json.dumps(result, indent=1) + "\n")


if __name__ == "__main__":
    main()
