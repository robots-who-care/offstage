"""Parsing, statistics and verdicts for the app bench's wake, restore and unload-floor scenarios (ofs-3jg.1).

Nothing here starts the app, reads a file or runs a process: bench_app.py and idle_scenarios.py call these functions
while they measure, summarize_latency.py calls them on a finished run, and harness/bench-app/test_latency.py tests
them without the app (`python3 -B -I harness/bench-app/test_latency.py`). See harness/bench.md, "Wake, restore and
the unload floor".
"""

from __future__ import annotations

import collections
import json
import re
import statistics

# A wake trial counts only on a page whose processes were seen suspended without a break for at least this long, and
# the result file check.zsh judges is written only for a run whose dwell was at least this long.
MIN_DWELL_SECONDS = 90
# The page events the wake listener records (the first of each kind since the last collection), and those that count as a
# click's first effect: the earliest of them. A route may move the pointer before it presses, so the moves count too.
WAKE_EVENTS = ("pointerover", "pointermove", "pointerdown", "mouseover", "mousemove", "mousedown", "pointerup", "mouseup",
               "click", "keydown")
WAKE_EFFECT_EVENTS = tuple(name for name in WAKE_EVENTS if name != "keydown")
# How far before the click call's start a page event may read and still be the click's (Date.now() has 1 ms steps).
EFFECT_CLOCK_SLACK_MS = 5
# The dev hook's route names (`offstage-mcp --dev-input-route`) and the word each one gives the reply's `input:` line.
ROUTE_REPLY_NAMES = {"spi": "spi", "script": "js", "nsevent": "nsevent"}
# The routes that act on a hidden page; the NSEvent route needs live hosting, and a live page is never suspended.
HIDDEN_ROUTES = ("spi", "script")
# A cell is given up when it has not been ready for this long past the dwell since its last touch.
WAKE_PATIENCE_SECONDS = 300

MARKER_OPEN, MARKER_CLOSE = "<untrusted-page-content>", "</untrusted-page-content>"

# The id and name of the button the wake scenario adds to each page, and the scripts it runs in the isolated world.
WAKE_TARGET_ID = "offstage-wake-target"
WAKE_TARGET_NAME = "Offstage wake target"
WAKE_INSTALL_SCRIPT = """
if (!window.__offstageWake) {
  const record = {first: {}, count: 0};
  window.__offstageWake = record;
  for (const type of %(events)s) {
    window.addEventListener(type, (event) => {
      if (record.first[type] === undefined) {
        record.first[type] = {wall: Date.now(), perf: performance.timeOrigin + performance.now(), trusted: event.isTrusted};
      }
      record.count += 1;
    }, true);
  }
}
let target = document.getElementById("%(id)s");
if (!target) {
  target = document.createElement("button");
  target.id = "%(id)s";
  target.type = "button";
  target.textContent = "%(name)s";
  target.setAttribute("style", "position: fixed !important; inset: auto !important; top: 4px !important; left: 4px !important; " +
    "z-index: 2147483647 !important; width: 180px !important; height: 40px !important; margin: 0 !important; " +
    "display: block !important; visibility: visible !important; opacity: 1 !important; pointer-events: auto !important;");
  target.addEventListener("click", (event) => event.preventDefault());
  // A manual popover sits in the top layer, above a page's own banners and dialogs there, which no z-index can beat
  // (a consent banner covered the plain fixed button on a news page). Shown again each time, so it is the newest.
  target.setAttribute("popover", "manual");
  document.body.prepend(target);
}
if (target.showPopover) {
  try { if (target.matches(":popover-open")) target.hidePopover(); target.showPopover(); } catch (error) {}
}
window.__offstageWake.first = {};
window.__offstageWake.count = 0;
return {installed: true, now: Date.now()};
""" % {"id": WAKE_TARGET_ID, "name": WAKE_TARGET_NAME, "events": json.dumps(list(WAKE_EVENTS))}
WAKE_COLLECT_SCRIPT = """
const record = window.__offstageWake;
if (!record) return {missing: true, now: Date.now()};
const first = record.first;
const count = record.count;
record.first = {};
record.count = 0;
return {first: first, count: count, now: Date.now(), target: document.getElementById("%(id)s") !== null};
""" % {"id": WAKE_TARGET_ID}
CLOCK_SCRIPT = "return Date.now();"


# MARK: Statistics


def percentile(values: list[float], fraction: float) -> float | None:
    """Linear interpolation between the closest ranks (rank fraction x (n - 1), counted from 0): the p95 of 30 trials
    lies 55% of the way from the 28th to the 29th smallest. None for no values."""
    if not values:
        return None
    ordered = sorted(values)
    position = fraction * (len(ordered) - 1)
    lower = int(position)
    upper = min(lower + 1, len(ordered) - 1)
    return ordered[lower] + (ordered[upper] - ordered[lower]) * (position - lower)


def distribution(values: list[float]) -> dict | None:
    """n, p50, p95, min and max in milliseconds (one decimal), or None for no values."""
    if not values:
        return None
    return {"n": len(values), "p50": round(percentile(values, 0.5), 1), "p95": round(percentile(values, 0.95), 1),
            "min": round(min(values), 1), "max": round(max(values), 1)}


# MARK: Replies


class Reply:
    """A tool reply in the response contract's layout: Offstage's outcome line and facts, then one untrusted block
    holding url, title and the page's text or value."""

    def __init__(self, response: dict | None) -> None:
        result = (response or {}).get("result")
        self.answered = result is not None
        self.is_error = result is None or bool(result.get("isError"))
        parts = (result or {}).get("content") or []
        self.text = "\n".join(part.get("text", "") for part in parts if isinstance(part, dict))
        head, _, rest = self.text.partition(MARKER_OPEN + "\n")
        lines = head.splitlines()
        self.outcome = lines[0] if lines else ""
        self.facts = dict(line.split(": ", 1) for line in lines[1:] if ": " in line)
        block = rest.rpartition("\n" + MARKER_CLOSE)[0] if MARKER_CLOSE in rest else rest
        block_lines = block.split("\n")[1:]  # the first line is the "came from the web" notice
        blank = block_lines.index("") if "" in block_lines else len(block_lines)
        self.url = next((line[5:] for line in block_lines[:blank] if line.startswith("url: ")), None)
        self.body = "\n".join(block_lines[blank + 1:])

    def json_body(self):
        """The block's body as JSON (an evaluate result), or None when it is not JSON."""
        try:
            return json.loads(self.body)
        except ValueError:
            return None


def settled_ms(text: str) -> float | None:
    """The settle wait's own time from a reply's "settled in 640 ms" / "settled in 8.2 s" line (ofs-vhe.15)."""
    match = re.search(r"\bsettled in ([0-9]+(?:\.[0-9]+)?) (ms|s)\b", text)
    if not match:
        return None
    value = float(match.group(1))
    return value if match.group(2) == "ms" else value * 1000


def settle_wait(text: str) -> tuple[float | None, bool, bool]:
    """How long a reply's settle wait took, whether it reached the cap, and whether the page was still loading then:
    "settled in 640 ms" is (640, False, False); "not settled after 10 s: the page was still loading; ..." is
    (10000, True, True). (None, False, False) when the reply has no settle line."""
    settled = settled_ms(text)
    if settled is not None:
        return settled, False, False
    match = re.search(r"\bnot settled after ([0-9]+(?:\.[0-9]+)?) (ms|s)\b(.*)", text)
    if not match:
        return None, False, False
    value = float(match.group(1)) * (1 if match.group(2) == "ms" else 1000)
    return value, True, "the page was still loading" in match.group(3)


def input_route(facts: dict) -> str | None:
    """The route word of a reply's `input:` line (`spi`, `nsevent`, `js`, `js-edit`), or None."""
    line = facts.get("input")
    return line.split()[0].rstrip(";") if line else None


def target_ref(body: str, name: str = WAKE_TARGET_NAME) -> str | None:
    """The ref of the snapshot line that names the button `name`, from a snapshot read's inline list, or None."""
    quoted = '"' + name + '"'
    for line in body.splitlines():
        if quoted in line and line.lstrip("- ").startswith("button"):
            match = re.search(r"\[ref=([^\]\s]+)\]", line)
            if match:
                return match.group(1)
    return None


# MARK: Wake


def effect_time(first_events: dict | None, names: tuple[str, ...] = WAKE_EFFECT_EVENTS) -> float | None:
    """The earliest page clock (Date.now(), epoch ms) among the click's effect events (or the events named), or None
    when none fired."""
    times = [entry["wall"] for name, entry in (first_events or {}).items()
             if name in names and isinstance(entry, dict) and isinstance(entry.get("wall"), (int, float))]
    return min(times) if times else None


class SuspensionTracker:
    """Whether one page's WebContent processes have stayed suspended, from status polls. `since` is the first poll of
    the current unbroken run of suspended readings, so a span is counted from when it was seen, never before: the
    process may have been suspended up to one poll interval longer."""

    def __init__(self) -> None:
        self.since: float | None = None
        self.states: list[str] = []

    def observe(self, at: float, states: list[str]) -> None:
        self.states = list(states)
        if states and all(state == "suspended" for state in states):
            if self.since is None:
                self.since = at
        else:
            self.since = None

    def touched(self) -> None:
        self.since = None

    def suspended_for(self, now: float) -> float:
        return 0.0 if self.since is None else now - self.since


class WakeCell:
    """One route and page: one session with one tab, pinned to the route."""

    def __init__(self, route: str, page_index: int, url: str) -> None:
        self.route = route
        self.page_index = page_index
        self.url = url
        self.hosting = "hidden" if route in HIDDEN_ROUTES else "live"
        self.tracker = SuspensionTracker()
        self.last_touch = 0.0
        self.valid = 0
        self.attempts = 0
        self.dropped: str | None = None
        self.helper = None
        self.target: dict = {}
        self.target_form: str | None = None  # "ref", or "role" when the snapshot read gave no ref
        self.switch: list | None = None  # a live cell's hosting switch reports

    @property
    def key(self) -> str:
        return f"{self.route}/{self.page_index}"

    def touch(self, now: float) -> None:
        self.last_touch = now
        self.tracker.touched()

    def idle_for(self, now: float) -> float:
        return now - self.last_touch

    def is_ready(self, now: float, dwell: float) -> bool:
        """A hidden page is ready once suspended without a break for the dwell; a live page (never suspended) once left
        alone that long."""
        if self.hosting == "live":
            return self.idle_for(now) >= dwell
        return self.tracker.suspended_for(now) >= dwell

    def is_pending(self, wanted: int) -> bool:
        return self.dropped is None and self.valid < wanted and self.attempts < max_attempts(wanted)

    def is_overdue(self, now: float, dwell: float, patience: float = WAKE_PATIENCE_SECONDS) -> bool:
        return not self.is_ready(now, dwell) and self.idle_for(now) > dwell + patience


def max_attempts(wanted: int) -> int:
    """Trials a cell may run to reach `wanted` valid ones."""
    return wanted + max(5, wanted // 2)


def ready_order(cells: list[WakeCell], now: float, dwell: float, wanted: int) -> list[WakeCell]:
    """The pending cells that are ready, the longest-waiting first."""
    ready = [cell for cell in cells if cell.is_pending(wanted) and cell.is_ready(now, dwell)]
    return sorted(ready, key=lambda cell: cell.last_touch)


def wake_verdict(trial: dict, dwell: float) -> tuple[bool, str | None]:
    """Whether a wake trial counts, and why not. A trial counts when the click succeeded on the pinned route, a hidden
    page's every process read suspended just before it after an unbroken run of at least the dwell (a live page: left
    alone that long), and the page saw a pointer event no earlier than the clock's slack before the call began."""
    if trial.get("clickError"):
        return False, f"the click failed: {trial['clickError'][:160]}"
    expected = ROUTE_REPLY_NAMES.get(trial.get("route"))
    if trial.get("routeUsed") != expected:
        return False, f"the click ran on route {trial.get('routeUsed')}, not {expected}"
    if trial.get("hosting") == "live":
        if (trial.get("idleForS") or 0) < dwell:
            return False, f"left alone {trial.get('idleForS', 0):.0f} s, under the {dwell:.0f} s dwell"
    else:
        states = trial.get("statesBefore") or []
        if not states:
            return False, "no process state before the click"
        if any(state != "suspended" for state in states):
            return False, f"not suspended before the click ({', '.join(states)})"
        if (trial.get("suspendedForS") or 0) < dwell:
            return False, f"suspended {trial.get('suspendedForS', 0):.0f} s, under the {dwell:.0f} s dwell"
    effect = trial.get("effectMs")
    if effect is None:
        return False, "the page saw no pointer or mouse event"
    if effect < -EFFECT_CLOCK_SLACK_MS:
        return False, f"the page's first event came {-effect:.0f} ms before the click call"
    return True, None


def wake_rows(rows: list[dict]) -> list[dict]:
    return [row for row in rows if row.get("scenario") == "wake" and isinstance(row.get("wake"), dict)]


def summarize_wake(rows: list[dict]) -> dict | None:
    """Per route and page (cell) and per route: the distribution of effectMs over valid trials, the call's own time,
    and the reasons trials did not count. None when the run has no wake row."""
    selected = wake_rows(rows)
    if not selected:
        return None
    dwell = min(row["wake"]["dwellS"] for row in selected)
    cells: dict = {}
    for row in selected:
        pages = row.get("pages") or []
        for cell in row["wake"]["cells"]:
            key = (cell["route"], cell["pageIndex"])
            page = cell.get("url") or (pages[cell["pageIndex"]] if cell["pageIndex"] < len(pages) else None)
            entry = cells.setdefault(key, {"route": cell["route"], "pageIndex": cell["pageIndex"], "page": page,
                                           "hosting": cell["hosting"], "effects": [], "calls": [],
                                           "invalid": collections.Counter(), "dropped": []})
            if cell.get("dropped"):
                entry["dropped"].append(cell["dropped"])
        for trial in row["wake"]["trials"]:
            entry = cells.get((trial["route"], trial["pageIndex"]))
            if entry is None:
                continue
            valid, reason = wake_verdict(trial, dwell)
            if valid:
                entry["effects"].append(trial["effectMs"])
                entry["calls"].append(trial["callMs"])
            else:
                entry["invalid"][reason.split(" (")[0]] += 1
    by_route: dict = {}
    out_cells = []
    for (route, page_index), entry in sorted(cells.items(), key=lambda item: (item[0][0], item[0][1])):
        by_route.setdefault(route, {"effects": [], "hosting": entry["hosting"]})["effects"] += entry["effects"]
        out_cells.append({"route": route, "pageIndex": page_index, "page": entry["page"], "hosting": entry["hosting"],
                          "valid": len(entry["effects"]), "effectMs": distribution(entry["effects"]),
                          "callMs": distribution(entry["calls"]), "invalid": dict(entry["invalid"]),
                          "dropped": entry["dropped"] or None})
    return {"dwellS": dwell, "trialsWanted": max(row["wake"]["trialsWanted"] for row in selected),
            "routes": sorted(by_route),
            "byRoute": {route: {"hosting": value["hosting"], "effectMs": distribution(value["effects"])}
                        for route, value in sorted(by_route.items())},
            "cells": out_cells}


def wake_result(summary: dict | None, git_sha: str, source: str) -> tuple[dict | None, str]:
    """The result check.zsh judges as wake_p95_ms (`results/idle/<run>-wake.json`): the worst p95 of any hidden-page
    cell, with reps the fewest valid trials of any such cell (a cell with none makes it 0). None, and why, when the run
    cannot stand for the metric."""
    if summary is None:
        return None, "no wake row"
    if summary["dwellS"] < MIN_DWELL_SECONDS:
        return None, f"the dwell was {summary['dwellS']} s, under {MIN_DWELL_SECONDS} s"
    hidden = [cell for cell in summary["cells"] if cell["hosting"] == "hidden"]
    if not hidden:
        return None, "no hidden-page route was measured"
    measured = [cell for cell in hidden if cell["effectMs"]]
    if not measured:
        return None, "no hidden-page trial counted"
    worst = max(measured, key=lambda cell: cell["effectMs"]["p95"])
    result = {
        "git_sha": git_sha, "reps": min(cell["valid"] for cell in hidden),
        "wake_p95_ms": worst["effectMs"]["p95"],
        "wake_p50_ms": max(cell["effectMs"]["p50"] for cell in measured),
        "worst_cell": {"route": worst["route"], "page": worst["page"]},
        "dwell_s": summary["dwellS"], "trials_wanted": summary["trialsWanted"],
        "measure": "the page's first pointer, mouse or click event (Date.now()) minus the click call's start, on pages "
                   "suspended without a break for at least dwell_s; reps is the fewest valid trials of any route and page",
        "by_route": summary["byRoute"],
        "cells": [{key: cell[key] for key in ("route", "page", "hosting", "valid", "effectMs", "invalid", "dropped")}
                  for cell in summary["cells"]],
        "source": source,
    }
    return result, "written"


# MARK: Restore


def restore_verdict(trial: dict) -> tuple[bool, str | None]:
    """A restore trial counts when its navigate and read succeeded on the persistent store and the navigate reported a
    settle wait to take off; a page still loading at the settle cap has no load time and does not count."""
    if trial.get("error"):
        return False, trial["error"][:160]
    if trial.get("stillLoading"):
        return False, "the page was still loading at the settle cap"
    if trial.get("loadMs") is None or trial.get("firstActionMs") is None:
        return False, "no settle line to take off the navigate call"
    if trial["loadMs"] < 0:
        return False, "the settle wait is longer than the navigate call"
    return True, None


def summarize_restore(rows: list[dict]) -> dict | None:
    """Per page and pooled, over valid trials: loadMs (the navigate call less its settle wait: the new session, its view
    and the load), firstActionMs (loadMs plus the first action's call: a restore that waits for the load alone, then
    acts), wallFirstActionMs (the navigate call's start to the first action's reply, settle included) and the navigate
    call. The first load of each page (the store's warm-up) is kept apart."""
    selected = [row for row in rows if row.get("scenario") == "restore" and isinstance(row.get("restore"), dict)]
    if not selected:
        return None
    pages: dict = {}
    for row in selected:
        for trial in row["restore"]["trials"]:
            entry = pages.setdefault(trial["pageIndex"], {"page": trial.get("page"), "load": [], "navigate": [], "first": [],
                                                          "wall": [], "invalid": collections.Counter(), "networkStarted": 0,
                                                          "capped": 0})
            valid, reason = restore_verdict(trial)
            if not valid:
                entry["invalid"][reason] += 1
                continue
            entry["load"].append(trial["loadMs"])
            entry["navigate"].append(trial["navigateMs"])
            entry["first"].append(trial["firstActionMs"])
            if trial.get("wallFirstActionMs") is not None:
                entry["wall"].append(trial["wallFirstActionMs"])
            if trial.get("settleCapped"):
                entry["capped"] += 1
            if trial.get("networkRunningBefore") is False:
                entry["networkStarted"] += 1
    out_pages = []
    pooled = {"load": [], "first": []}
    for index, entry in sorted(pages.items()):
        pooled["load"] += entry["load"]
        pooled["first"] += entry["first"]
        out_pages.append({"pageIndex": index, "page": entry["page"], "valid": len(entry["first"]),
                          "loadMs": distribution(entry["load"]), "navigateMs": distribution(entry["navigate"]),
                          "firstActionMs": distribution(entry["first"]), "wallFirstActionMs": distribution(entry["wall"]),
                          "invalid": dict(entry["invalid"]), "settleCapped": entry["capped"],
                          "networkStartedForTrial": entry["networkStarted"]})
    initial = [{"page": trial.get("page"), "loadMs": trial.get("loadMs"), "firstActionMs": trial.get("firstActionMs"),
                "error": trial.get("error")} for row in selected for trial in row["restore"].get("initial", [])]
    return {"trialsWanted": max(row["restore"]["trialsWanted"] for row in selected),
            "firstAction": selected[0]["restore"].get("firstAction", "read"),
            "pages": out_pages, "loadMs": distribution(pooled["load"]), "firstActionMs": distribution(pooled["first"]),
            "initial": initial}


def restore_result(summary: dict | None, git_sha: str, source: str) -> tuple[dict | None, str]:
    """The result check.zsh judges as restore_p95_ms (`results/idle/<run>-restore.json`): the worst per-page p95 of the
    time to the first action, with reps the fewest valid trials of any page."""
    if summary is None:
        return None, "no restore row"
    measured = [page for page in summary["pages"] if page["firstActionMs"]]
    if not measured:
        return None, "no restore trial counted"
    worst = max(measured, key=lambda page: page["firstActionMs"]["p95"])
    return {
        "git_sha": git_sha, "reps": min(page["valid"] for page in summary["pages"]),
        "restore_p95_ms": worst["firstActionMs"]["p95"],
        "restore_load_p95_ms": max(page["loadMs"]["p95"] for page in measured),
        "restore_wall_p95_ms": max((page["wallFirstActionMs"] or {}).get("p95", 0) for page in measured),
        "worst_page": worst["page"], "trials_wanted": summary["trialsWanted"],
        "measure": "a new session's view on the same persistent store: the load (the navigate call less its settle wait) "
                   f"plus the first action's call ({summary['firstAction']}); restore_wall_p95_ms keeps the navigate "
                   "tool's settle in; reps is the fewest valid trials of any page",
        "pages": summary["pages"], "source": source,
    }, "written"


# MARK: Unload floor and paired rows


def summarize_unload_floor(rows: list[dict]) -> dict | None:
    """Per variant and step: the footprint median and the WebContent and Networking counts of each rep."""
    selected = [row for row in rows if row.get("scenario") == "unload_floor"]
    if not selected:
        return None
    table: dict = {}
    for row in selected:
        variant = row.get("variant", "unknown")
        for step in row["steps"]:
            entry = table.setdefault(variant, {}).setdefault(step["label"], {"fpMB": [], "webContent": [], "networking": []})
            entry["fpMB"].append(step["fpMB"])
            entry["webContent"].append(step["kinds"].get("WebContent", 0))
            entry["networking"].append(step["kinds"].get("Networking", 0))
    return {variant: {label: {"reps": len(entry["fpMB"]), "fpMBMedian": round(statistics.median(entry["fpMB"]), 1),
                              "webContent": entry["webContent"], "networking": entry["networking"]}
                      for label, entry in steps.items()}
            for variant, steps in table.items()}


# The rows a run compares side by side: the scenario, its counterpart and the steps to compare.
PAIRS = (
    ("five_idle", "five_idle_persistent", ("5tabs", "idle_end")),
    ("three_ctx", "three_ctx_persistent", ("3ctx_x2",)),
    ("idle_windowless", "idle_offscreen", ("5pages", "idle_end")),
)


def summarize_pairs(rows: list[dict]) -> dict:
    """For each pair present in the run: the footprint median of each compared step and the idle CPU median of each
    scenario, side by side."""
    def medians(scenario: str, label: str) -> float | None:
        values = [step["fpMB"] for row in rows if row.get("scenario") == scenario for step in row["steps"] if step["label"] == label]
        return round(statistics.median(values), 1) if values else None

    def idle_cpu(scenario: str) -> float | None:
        values = [row["idleCpuSec"] for row in rows if row.get("scenario") == scenario and "idleCpuSec" in row]
        return round(statistics.median(values), 3) if values else None

    pairs = {}
    for base, other, labels in PAIRS:
        if not any(row.get("scenario") == other for row in rows):
            continue
        pairs[f"{base} vs {other}"] = {
            "fpMBMedian": {label: {base: medians(base, label), other: medians(other, label)} for label in labels},
            "idleCpuSecMedian": {base: idle_cpu(base), other: idle_cpu(other)},
        }
    return pairs
