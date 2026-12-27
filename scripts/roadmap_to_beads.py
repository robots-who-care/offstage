"""Create and maintain beads issues from docs/roadmap.json, the roadmap's structured source.

Each milestone becomes an epic; each task becomes a child issue of its milestone, with
priority, estimate, acceptance criteria and labels (`milestone:<id>`, `area:<area>`,
`tier:<tier>`). Task dependencies become beads "blocks" dependencies. On top of that:

- Every milestone gets an exit bead, `Exit M<n>: <name>` (external ref `roadmap:exit-M<n>`),
  that depends on every other task in the milestone and closes only when
  `harness/exit.zsh M<n>` exits 0.
- The `needs-user` and `conditional` labels come from docs/roadmap-labels.json.
- Each epic gets a due date: its latest-finishing prerequisite milestone's due date plus its
  own `estimate_weeks_high`, counted from the start date (see `epic_due_dates`).
- docs/plan-line.json records cumulative planned days per milestone at 5 days a week;
  scripts/progress.py compares closed work against it.

Idempotent: every issue carries an external reference `roadmap:<key>` (milestones:
`roadmap:milestone:<id>`). A re-run creates only what is missing, adds only missing
dependencies, labels and due dates, and never changes or deletes anything else: once
imported, beads is the source of truth for status. Issues filed by hand have no external
reference and are ignored.

Usage:
    python3 -I scripts/roadmap_to_beads.py [--dry-run] [--start YYYY-MM-DD]
    python3 -I scripts/roadmap_to_beads.py --plan-line-only [--start YYYY-MM-DD]
"""

from __future__ import annotations

import argparse
import collections
import datetime
import json
import subprocess
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
ROADMAP_PATH = ROOT / "docs" / "roadmap.json"
LABELS_PATH = ROOT / "docs" / "roadmap-labels.json"
PLAN_LINE_PATH = ROOT / "docs" / "plan-line.json"
HARNESS_COMMON = ROOT / "harness" / "lib" / "common.zsh"
MINUTES_PER_DAY = 8 * 60
DAYS_PER_WEEK = 5
DEFAULT_START = "2026-12-17"
DONE_TIER = "done"


class BeadsError(RuntimeError):
    """A bd command failed or was refused; the message says why."""


def bd(*args: str, stdin: str | None = None) -> str:
    """Runs bd in the project root and returns stdout.

    Refuses empty arguments: an empty id passed to `bd update` once silently updated the
    last-touched issue instead of failing.
    """
    for position, argument in enumerate(args):
        if not isinstance(argument, str) or not argument.strip():
            raise BeadsError(f"refusing bd {' '.join(args[:2])}: argument {position} is empty or missing")
    result = subprocess.run(
        ["bd", *args], cwd=ROOT, input=stdin, capture_output=True, text=True, check=False
    )
    if result.returncode != 0:
        raise BeadsError(f"bd {' '.join(args[:3])} failed: {result.stderr.strip()}")
    return result.stdout


def require_id(issue_id: str | None, context: str) -> str:
    """Returns the id, or raises if it is empty or missing."""
    if not issue_id or not issue_id.strip():
        raise BeadsError(f"no issue id for {context}; refusing to pass an empty id to bd")
    return issue_id.strip()


def existing_issues() -> dict[str, dict[str, Any]]:
    """All issues that came from the roadmap, keyed by external reference.

    Issues filed by hand (bugs, decisions) have no external reference and are skipped.
    """
    issues = json.loads(bd("list", "--all", "--json", "-n", "0") or "[]")
    return {
        issue["external_ref"]: issue
        for issue in issues
        if (issue.get("external_ref") or "").startswith("roadmap:")
    }


# --- Roadmap structure -------------------------------------------------------------


def dominant_tier(tasks: list[dict[str, Any]]) -> str:
    """The tier most of a milestone's tasks have (ties go to the first one seen)."""
    return collections.Counter(task["tier"] for task in tasks).most_common(1)[0][0]


def exit_task(milestone: dict[str, Any]) -> dict[str, Any]:
    """The synthetic exit bead for a milestone, shaped like a roadmap task."""
    milestone_id = milestone["id"]
    return {
        "key": f"exit-{milestone_id}",
        "title": f"Exit {milestone_id}: {milestone['name']}",
        "type": "task",
        "area": "testing",
        "tier": dominant_tier(milestone["tasks"]),
        "priority": min((task["priority"] for task in milestone["tasks"]), default=2),
        "estimate_days": 0,
        "status": "open",
        "description": (
            f"Exit gate for {milestone_id}. Run `harness/exit.zsh {milestone_id}` once every other "
            f"task in the milestone is closed; close this bead with --reason-file "
            f"harness/results/exit-{milestone_id}.json. It also depends on any bug filed against "
            f"the milestone's exit criteria."
        ),
        "acceptance": f"`harness/exit.zsh {milestone_id}` exits 0",
        "depends_on": [task["key"] for task in milestone["tasks"]],
        "source": "docs/roadmap.json (exit criteria); scripts/roadmap_to_beads.py",
    }


def with_exit_beads(roadmap: dict[str, Any]) -> dict[str, Any]:
    """A copy of the roadmap with each milestone's exit bead appended to its tasks."""
    milestones = [
        {**milestone, "tasks": [*milestone["tasks"], exit_task(milestone)]}
        for milestone in roadmap["milestones"]
    ]
    return {**roadmap, "milestones": milestones}


def parse_start(value: str) -> datetime.date:
    try:
        return datetime.date.fromisoformat(value)
    except ValueError:
        sys.exit(f"--start must be YYYY-MM-DD, got {value!r}")


def epic_due_dates(roadmap: dict[str, Any], start: datetime.date) -> dict[str, datetime.date]:
    """Due date per milestone: start + estimate_weeks_high, after its prerequisites.

    A milestone cannot finish before the ones it depends on, so its due date is the latest
    prerequisite's due date plus its own high estimate. For a milestone with no prerequisites
    (M0) that is exactly start + estimate_weeks_high. M1 and M2 both depend only on M0, so they
    share a start and run side by side, as the roadmap plans.
    """
    offsets_in_weeks: dict[str, float] = {}
    for milestone in roadmap["milestones"]:
        prerequisites = [offsets_in_weeks[other] for other in milestone["depends_on_milestones"]]
        offsets_in_weeks[milestone["id"]] = max(prerequisites, default=0.0) + milestone["estimate_weeks_high"]
    return {
        milestone_id: start + datetime.timedelta(days=round(weeks * 7))
        for milestone_id, weeks in offsets_in_weeks.items()
    }


# --- Plan line ---------------------------------------------------------------------


def plan_line_body(roadmap: dict[str, Any], start: datetime.date) -> dict[str, Any]:
    """Cumulative planned task-days per milestone at 5 days a week.

    tier:done tasks are finished before the plan starts and are not planned work.
    """
    due_dates = epic_due_dates(roadmap, start)
    cumulative = 0.0
    milestones = []
    for milestone in roadmap["milestones"]:
        task_days = sum(task["estimate_days"] for task in milestone["tasks"] if task["tier"] != DONE_TIER)
        cumulative += task_days
        weeks = cumulative / DAYS_PER_WEEK
        milestones.append({
            "id": milestone["id"],
            "name": milestone["name"],
            "task_days": round(task_days, 2),
            "cumulative_days": round(cumulative, 2),
            "week": round(weeks, 2),
            "week_rounded": int(weeks + 0.5),
            "plan_date": (start + datetime.timedelta(days=round(weeks * 7))).isoformat(),
            "epic_due": due_dates[milestone["id"]].isoformat(),
        })
    return {
        "start": start.isoformat(),
        "days_per_week": DAYS_PER_WEEK,
        "counts": "estimate_days of every task not tier:done, in milestone order",
        "total_days": round(cumulative, 2),
        "milestones": milestones,
    }


def source_sha() -> str:
    """Identifies the sources via harness_git_sha, the repo's convention for results files."""
    command = 'source "$1" && harness_git_sha "$2" docs/roadmap.json scripts/roadmap_to_beads.py'
    result = subprocess.run(
        ["zsh", "-c", command, "zsh", str(HARNESS_COMMON), str(ROOT)],
        capture_output=True, text=True, check=False,
    )
    return result.stdout.strip() or "unknown"


def write_plan_line(roadmap: dict[str, Any], start: datetime.date) -> None:
    """Writes docs/plan-line.json, leaving it untouched if the plan itself did not change."""
    body = plan_line_body(roadmap, start)
    if PLAN_LINE_PATH.exists():
        previous = json.loads(PLAN_LINE_PATH.read_text())
        if {key: previous.get(key) for key in body} == body:
            print(f"{PLAN_LINE_PATH.relative_to(ROOT)} unchanged")
            return
    stamped = {
        **body,
        "generated_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
        "source_sha": source_sha(),
    }
    PLAN_LINE_PATH.write_text(json.dumps(stamped, indent=2) + "\n")
    print(f"wrote {PLAN_LINE_PATH.relative_to(ROOT)}: {body['total_days']} days, start {body['start']}")


# --- Issue creation ----------------------------------------------------------------


def milestone_body(milestone: dict[str, Any]) -> tuple[str, str]:
    """Description and acceptance text for a milestone epic."""
    weeks = f"{milestone['estimate_weeks_low']:g}-{milestone['estimate_weeks_high']:g} weeks"
    description = f"{milestone['goal']}\n\nDemo: {milestone['demo']}\n\nEstimate: {weeks}. Full plan: docs/roadmap.md."
    acceptance = "\n".join(f"- [ ] {criterion}" for criterion in milestone["exit_criteria"])
    return description, acceptance


def dry_run_id(key: str) -> str:
    return f"(dry-run {key})"


def create_milestone(milestone: dict[str, Any], priority: int, dry_run: bool) -> str:
    description, acceptance = milestone_body(milestone)
    title = f"{milestone['id']}: {milestone['name']}"
    if dry_run:
        print(f"would create epic roadmap:milestone:{milestone['id']}: {title}")
        return dry_run_id(milestone["id"])
    args = [
        "create", title, "-t", "epic", "-p", str(priority),
        "-l", f"milestone:{milestone['id']}", "-d", description, "--acceptance", acceptance,
        "--external-ref", f"roadmap:milestone:{milestone['id']}", "--silent",
    ]
    return require_id(bd(*args), f"new epic {milestone['id']}")


def create_task(task: dict[str, Any], milestone_id: str, parent_id: str, dry_run: bool) -> str:
    labels = f"milestone:{milestone_id},area:{task['area']},tier:{task['tier']}"
    if dry_run:
        dependency_count = len(task["depends_on"])
        print(f"would create {task['type']} roadmap:{task['key']}: {task['title']} "
              f"[{labels}] ({dependency_count} dependencies)")
        return dry_run_id(task["key"])
    args = [
        "create", task["title"], "-t", task["type"], "-p", str(task["priority"]),
        "--parent", require_id(parent_id, f"parent of {task['key']}"), "-l", labels,
        "-d", f"{task['description']}\n\nSource: {task['source']}",
        "--acceptance", task["acceptance"],
        "--external-ref", f"roadmap:{task['key']}", "--silent",
    ]
    if task["estimate_days"]:
        args += ["-e", str(round(task["estimate_days"] * MINUTES_PER_DAY))]
    return require_id(bd(*args), f"new task {task['key']}")


def import_issues(roadmap: dict[str, Any], issues: dict[str, dict[str, Any]], dry_run: bool) -> dict[str, str]:
    """Creates missing epics and tasks. Returns task key -> issue id for every task."""
    ids: dict[str, str] = {}
    created = 0
    for milestone in roadmap["milestones"]:
        ref = f"roadmap:milestone:{milestone['id']}"
        priority = min((task["priority"] for task in milestone["tasks"]), default=2)
        if ref not in issues:
            issues[ref] = {"id": create_milestone(milestone, priority, dry_run), "status": "open"}
            created += 1
        parent_id = issues[ref]["id"]
        for task in milestone["tasks"]:
            task_ref = f"roadmap:{task['key']}"
            if task_ref not in issues:
                issues[task_ref] = {"id": create_task(task, milestone["id"], parent_id, dry_run), "status": "open"}
                created += 1
            ids[task["key"]] = issues[task_ref]["id"]
    print(f"{'would create' if dry_run else 'created'} {created} issues ({'dry run' if dry_run else 'live'})")
    return ids


# --- Dependencies, labels, due dates, closures -------------------------------------


def wire_dependencies(roadmap: dict[str, Any], ids: dict[str, str], issues: dict[str, dict[str, Any]], dry_run: bool) -> None:
    """Adds every task dependency that beads does not already have."""
    existing = {
        (issue["id"], dependency["depends_on_id"])
        for issue in issues.values()
        for dependency in issue.get("dependencies", [])
        if dependency.get("type") == "blocks"
    }
    lines = []
    for milestone in roadmap["milestones"]:
        for task in milestone["tasks"]:
            for dependency_key in task["depends_on"]:
                edge = (ids[task["key"]], ids[dependency_key])
                if edge not in existing:
                    lines.append(json.dumps({"from": edge[0], "to": edge[1], "type": "blocks"}))
    print(f"{'would add' if dry_run else 'adding'} {len(lines)} dependencies")
    if lines and not dry_run:
        # Checking for cycles after every edge made 600 edges take over an hour (bd 1.0.4),
        # so add them unchecked and check the whole graph once.
        bd("dep", "add", "--file", "-", "--no-cycle-check", stdin="\n".join(lines) + "\n")
        cycles = bd("dep", "cycles").strip()
        print(f"cycle check: {cycles or 'none'}")


def apply_label_groups(
    label_groups: dict[str, list[str]], ids: dict[str, str], issues: dict[str, dict[str, Any]], dry_run: bool
) -> None:
    """Adds each group's label to the tasks that lack it; never removes a label."""
    for label, keys in label_groups.items():
        unknown = [key for key in keys if key not in ids]
        if unknown:
            raise BeadsError(f"{LABELS_PATH.name} names tasks that are not in the roadmap: {', '.join(unknown)}")
        missing_ids = [
            require_id(ids[key], f"label {label} on {key}")
            for key in keys
            if label not in (issues[f"roadmap:{key}"].get("labels") or [])
        ]
        print(f"{'would label' if dry_run else 'labeling'} {len(missing_ids)} of {len(keys)} beads {label}")
        if missing_ids and not dry_run:
            bd("label", "add", *missing_ids, label)


def set_epic_due_dates(
    roadmap: dict[str, Any], start: datetime.date, issues: dict[str, dict[str, Any]], dry_run: bool
) -> None:
    """Sets the due date on each epic that has none (bd stores it as `due_at`)."""
    due_dates = epic_due_dates(roadmap, start)
    changed = 0
    for milestone in roadmap["milestones"]:
        issue = issues[f"roadmap:milestone:{milestone['id']}"]
        if issue.get("due_at"):
            continue
        changed += 1
        due = due_dates[milestone["id"]].isoformat()
        print(f"{'would set' if dry_run else 'setting'} {milestone['id']} due {due}")
        if not dry_run:
            bd("update", require_id(issue.get("id"), f"epic {milestone['id']}"), "--due", due, "-q")
    print(f"{'would set' if dry_run else 'set'} due dates on {changed} epics")


def close_finished(roadmap: dict[str, Any], ids: dict[str, str], issues: dict[str, dict[str, Any]], dry_run: bool) -> None:
    """Closes tasks the roadmap marks closed (finished spikes) if beads still has them open."""
    for milestone in roadmap["milestones"]:
        for task in milestone["tasks"]:
            if task["status"] != "closed" or issues[f"roadmap:{task['key']}"].get("status") == "closed":
                continue
            print(f"closing {ids[task['key']]} {task['title']}")
            if not dry_run:
                bd("close", require_id(ids[task["key"]], task["key"]), "--reason",
                   f"Done before import; see {task['source']}", "-q")


def parse_arguments(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Create and maintain beads issues from docs/roadmap.json.")
    parser.add_argument("--dry-run", action="store_true", help="print what would change; touch nothing")
    parser.add_argument("--start", default=DEFAULT_START, help=f"plan start date (default {DEFAULT_START})")
    parser.add_argument("--plan-line-only", action="store_true",
                        help="only write docs/plan-line.json; do not run bd")
    return parser.parse_args(argv)


def main(argv: list[str]) -> None:
    args = parse_arguments(argv)
    start = parse_start(args.start)
    base_roadmap = json.loads(ROADMAP_PATH.read_text())
    if args.plan_line_only:
        write_plan_line(base_roadmap, start)
        return
    roadmap = with_exit_beads(base_roadmap)
    label_groups = json.loads(LABELS_PATH.read_text())
    issues = existing_issues()
    ids = import_issues(roadmap, issues, args.dry_run)
    if not args.dry_run:
        issues = existing_issues()
    wire_dependencies(roadmap, ids, issues, args.dry_run)
    apply_label_groups(label_groups, ids, issues, args.dry_run)
    set_epic_due_dates(roadmap, start, issues, args.dry_run)
    close_finished(roadmap, ids, issues, args.dry_run)
    if args.dry_run:
        print(f"dry run: nothing written; docs/plan-line.json would use start {start}")
        return
    write_plan_line(base_roadmap, start)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except BeadsError as error:
        sys.exit(str(error))
