"""Report Offstage build progress from beads.

Default output is a table with one row per milestone (epic labeled `milestone:<id>`): tasks
closed of total, estimated effort closed of total (days), how many open tasks are ready now
(`bd ready`), how many are blocked by an open dependency, and how many are deferred.
In-progress tasks count as none of those. Then four summary rows:

- v1: everything labeled `tier:v1` or `tier:pre-v1` (`tier:done` was finished before the plan
  began and is excluded), the headline number for "how close is v1";
- Deferred: every deferred bead, whatever its tier (these are also counted in their milestone
  row, and in the v1 row when they are v1 work);
- Unlabeled: beads with no `milestone:` label, so nothing above counts them.

Below the table, pace against the plan line (docs/plan-line.json, 5 days a week from its start
date): closed_days, plan_days_today, delta and closed_this_week. Closed days count every closed
bead that is not tier:done, including hand-filed bugs, so a defect fix can lift closed_days
above plan without planned work moving.

Effort-weighted progress is the honest measure: closing ten half-day chores is not the same as
closing ten three-day components. Issues without an `external_ref` (filed by hand) are fine.

Usage:
    python3 -I scripts/progress.py               # table and pace
    python3 -I scripts/progress.py --table-only  # the table alone (render_roadmap.py uses this)
    python3 -I scripts/progress.py --log         # also append a dated snapshot to docs/progress-log.md
    python3 -I scripts/progress.py --log --log-file PATH   # append to another file (for tests)
    python3 -I scripts/progress.py --accuracy    # actual vs estimated minutes instead of the table
"""

from __future__ import annotations

import argparse
import datetime
import json
import re
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
LOG_PATH = ROOT / "docs" / "progress-log.md"
PLAN_LINE_PATH = ROOT / "docs" / "plan-line.json"
MINUTES_PER_DAY = 8 * 60
V1_TIERS = ("tier:v1", "tier:pre-v1")
DONE_TIER = "tier:done"
ACCURACY_TARGET = 1.25


@dataclass
class Tally:
    """Counts and estimated days for one group of tasks."""

    total: int = 0
    closed: int = 0
    ready: int = 0
    blocked: int = 0
    deferred: int = 0
    days_total: float = 0.0
    days_closed: float = 0.0

    def add(self, issue: dict[str, Any], ready_ids: set[str]) -> None:
        days = (issue.get("estimated_minutes") or 0) / MINUTES_PER_DAY
        self.total += 1
        self.days_total += days
        if issue["status"] == "closed":
            self.closed += 1
            self.days_closed += days
        elif issue["status"] == "deferred":
            self.deferred += 1
        elif issue["id"] in ready_ids:
            self.ready += 1
        elif issue["status"] != "in_progress":
            # Open but not ready means at least one dependency is still open.
            self.blocked += 1

    @property
    def effort_percent(self) -> float:
        return 100 * self.days_closed / self.days_total if self.days_total else 0.0


@dataclass
class Tallies:
    """Every group the table shows."""

    milestones: dict[str, Tally] = field(default_factory=dict)
    names: dict[str, str] = field(default_factory=dict)
    v1: Tally = field(default_factory=Tally)
    deferred: Tally = field(default_factory=Tally)
    unlabeled: Tally = field(default_factory=Tally)


@dataclass
class Pace:
    """Closed work against the plan line. plan_days_today and delta are None without a plan line."""

    closed_days: float
    closed_this_week: int
    plan_days_today: float | None
    delta: float | None


def bd_json(*args: str) -> Any:
    result = subprocess.run(["bd", *args, "--json"], cwd=ROOT, capture_output=True, text=True, check=False)
    if result.returncode != 0:
        sys.exit(f"bd {' '.join(args)} failed: {result.stderr.strip()}")
    return json.loads(result.stdout or "[]")


def milestone_sort_key(label: str) -> tuple[int, str]:
    match = re.fullmatch(r"M(\d+)", label)
    return (int(match.group(1)), label) if match else (10_000, label)


def milestone_of(issue: dict[str, Any]) -> str | None:
    labels = issue.get("labels") or []
    return next((label.split(":", 1)[1] for label in labels if label.startswith("milestone:")), None)


def tally(issues: list[dict[str, Any]], ready_ids: set[str]) -> Tallies:
    result = Tallies()
    for issue in issues:
        labels = issue.get("labels") or []
        milestone = milestone_of(issue)
        if issue["issue_type"] == "epic":
            if milestone is not None:
                result.names[milestone] = issue["title"]
            continue
        if issue["status"] == "deferred":
            result.deferred.add(issue, ready_ids)
        if milestone is None:
            result.unlabeled.add(issue, ready_ids)
            continue
        result.milestones.setdefault(milestone, Tally()).add(issue, ready_ids)
        if any(tier in labels for tier in V1_TIERS):
            result.v1.add(issue, ready_ids)
    return result


def bar(percent: float, width: int = 20) -> str:
    filled = round(width * percent / 100)
    return "#" * filled + "." * (width - filled)


def table_row(name: str, t: Tally, bold: bool = False) -> str:
    mark = "**" if bold else ""
    return (
        f"| {mark}{name}{mark} | {mark}{t.closed}/{t.total}{mark} | {mark}{t.days_closed:.1f}/{t.days_total:.1f}{mark} "
        f"| `{bar(t.effort_percent)}` {mark}{t.effort_percent:.0f}%{mark} | {t.ready} | {t.blocked} | {t.deferred} |"
    )


def render(tallies: Tallies) -> str:
    lines = [
        "| Milestone | Tasks | Effort (days) | Effort | Ready | Blocked | Deferred |",
        "|---|---|---|---|---|---|---|",
    ]
    for milestone in sorted(tallies.milestones, key=milestone_sort_key):
        lines.append(table_row(tallies.names.get(milestone, milestone), tallies.milestones[milestone]))
    lines.append(table_row("v1 (tier v1 and pre-v1, not done)", tallies.v1, bold=True))
    lines.append(table_row("Deferred (all tiers, also counted above)", tallies.deferred))
    lines.append(table_row("Unlabeled (no milestone label)", tallies.unlabeled))
    return "\n".join(lines)


# --- Pace against the plan line -----------------------------------------------------


def load_plan_line() -> dict[str, Any] | None:
    return json.loads(PLAN_LINE_PATH.read_text()) if PLAN_LINE_PATH.exists() else None


def plan_days_on(plan_line: dict[str, Any], today: datetime.date) -> float:
    """Planned cumulative days by `today`: 5 days a week from the start, capped at the total."""
    start = datetime.date.fromisoformat(plan_line["start"])
    elapsed_days = max((today - start).days, 0)
    planned = elapsed_days * plan_line["days_per_week"] / 7
    return min(planned, plan_line["total_days"])


def parse_timestamp(value: str) -> datetime.datetime:
    return datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))


def compute_pace(issues: list[dict[str, Any]], plan_line: dict[str, Any] | None, now: datetime.datetime) -> Pace:
    counted = [
        issue for issue in issues
        if issue["status"] == "closed" and issue["issue_type"] != "epic" and DONE_TIER not in (issue.get("labels") or [])
    ]
    closed_days = sum((issue.get("estimated_minutes") or 0) / MINUTES_PER_DAY for issue in counted)
    week_ago = now - datetime.timedelta(days=7)
    closed_this_week = sum(1 for issue in counted if issue.get("closed_at") and parse_timestamp(issue["closed_at"]) >= week_ago)
    if plan_line is None:
        return Pace(closed_days, closed_this_week, None, None)
    planned = plan_days_on(plan_line, now.astimezone().date())
    return Pace(closed_days, closed_this_week, planned, closed_days - planned)


def render_pace(pace: Pace) -> str:
    if pace.plan_days_today is None or pace.delta is None:
        plan_text = "plan_days_today: n/a (docs/plan-line.json missing; run roadmap_to_beads.py --plan-line-only)\n- delta: n/a"
    else:
        plan_text = f"plan_days_today: {pace.plan_days_today:.2f}\n- delta: {pace.delta:+.2f}"
    return f"- closed_days: {pace.closed_days:.2f}\n- {plan_text}\n- closed_this_week: {pace.closed_this_week}"


def append_log(content: str, log_path: Path) -> None:
    today = datetime.date.today().isoformat()
    header = "" if log_path.exists() else (
        "# Progress log\n\nSnapshots from `python3 -I scripts/progress.py --log`, oldest first.\n"
    )
    with log_path.open("a") as log:
        log.write(f"{header}\n## {today}\n\n{content}\n")
    print(f"\nappended snapshot to {log_path}")


# --- Estimate accuracy --------------------------------------------------------------


def metadata_of(issue: dict[str, Any]) -> dict[str, Any]:
    """The issue's metadata as a dict, whether bd gave an object or a JSON string."""
    metadata = issue.get("metadata")
    if isinstance(metadata, str):
        try:
            metadata = json.loads(metadata)
        except json.JSONDecodeError:
            return {}
    return metadata if isinstance(metadata, dict) else {}


def actual_minutes(issue: dict[str, Any]) -> float | None:
    try:
        return float(metadata_of(issue)["actual_min"])
    except (KeyError, TypeError, ValueError):
        return None


def evidence_paths(issue: dict[str, Any]) -> list[str]:
    """Paths named in the `evidence` metadata: a string (comma or newline separated) or a list."""
    evidence = metadata_of(issue).get("evidence")
    parts = evidence if isinstance(evidence, list) else re.split(r"[,\n]", evidence) if isinstance(evidence, str) else []
    return [part.strip() for part in parts if isinstance(part, str) and part.strip()]


def accuracy_ratios(issues: list[dict[str, Any]]) -> dict[str, tuple[float, float, int]]:
    """Per milestone: (sum actual_min, sum estimate minutes, bead count) over closed beads with actuals."""
    sums: dict[str, tuple[float, float, int]] = {}
    for issue in closed_work(issues):
        actual = actual_minutes(issue)
        if actual is None:
            continue
        actual_sum, estimate_sum, count = sums.get(milestone_of(issue) or "(none)", (0.0, 0.0, 0))
        sums[milestone_of(issue) or "(none)"] = (actual_sum + actual, estimate_sum + (issue.get("estimated_minutes") or 0), count + 1)
    return sums


def closed_work(issues: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Closed non-epic beads that were closed through the plan (not tier:done)."""
    return [
        issue for issue in issues
        if issue["status"] == "closed" and issue["issue_type"] != "epic" and DONE_TIER not in (issue.get("labels") or [])
    ]


def render_accuracy(issues: list[dict[str, Any]]) -> str:
    ratios = accuracy_ratios(issues)
    lines = [
        f"Estimate accuracy: sum(actual_min) / sum(estimate), closed beads with actual_min (target <= {ACCURACY_TARGET})",
        "",
        "| Milestone | Beads with actuals | Actual (min) | Estimate (min) | Ratio |",
        "|---|---|---|---|---|",
    ]
    for milestone in sorted(ratios, key=milestone_sort_key):
        actual, estimate, count = ratios[milestone]
        ratio = f"{actual / estimate:.2f}" + (" OVER" if actual / estimate > ACCURACY_TARGET else "") if estimate else "n/a (no estimate)"
        lines.append(f"| {milestone} | {count} | {actual:.0f} | {estimate:.0f} | {ratio} |")
    if not ratios:
        lines.append("| (no closed bead has actual_min yet) | 0 | 0 | 0 | n/a |")
    missing = [issue for issue in closed_work(issues) if actual_minutes(issue) is None]
    lines += ["", f"Closed beads missing actual_min: {len(missing)}"]
    lines += [f"- {issue['id']} {milestone_of(issue) or '(none)'}: {issue['title']}" for issue in missing]
    lines += ["", *render_missing_evidence(issues)]
    return "\n".join(lines)


def render_missing_evidence(issues: list[dict[str, Any]]) -> list[str]:
    absent = [
        (issue["id"], path)
        for issue in issues
        for path in evidence_paths(issue)
        if not (ROOT / path).exists()
    ]
    return [f"Evidence paths that do not exist: {len(absent)}", *[f"- {issue_id}: {path}" for issue_id, path in absent]]


# --- Entry point --------------------------------------------------------------------


def parse_arguments(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Report Offstage build progress from beads.")
    parser.add_argument("--log", action="store_true", help="append a dated snapshot to the progress log")
    parser.add_argument("--log-file", type=Path, default=LOG_PATH, help="log file for --log (default docs/progress-log.md)")
    parser.add_argument("--table-only", action="store_true", help="print the table without the pace lines")
    parser.add_argument("--accuracy", action="store_true", help="print estimate accuracy instead of the table")
    return parser.parse_args(argv)


def main(argv: list[str]) -> None:
    args = parse_arguments(argv)
    issues = bd_json("list", "--all", "-n", "0")
    if args.accuracy:
        print(render_accuracy(issues))
        return
    ready_ids = {issue["id"] for issue in bd_json("ready", "-n", "0")}
    tallies = tally(issues, ready_ids)
    if not tallies.milestones:
        sys.exit("no milestone-labeled issues found; run scripts/roadmap_to_beads.py first")
    table = render(tallies)
    print(table)
    pace_text = render_pace(compute_pace(issues, load_plan_line(), datetime.datetime.now(datetime.timezone.utc)))
    if not args.table_only:
        print(f"\n{pace_text}")
    if args.log:
        append_log(f"{table}\n\n{pace_text}", args.log_file)


if __name__ == "__main__":
    main(sys.argv[1:])
