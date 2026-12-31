"""Strict summarizer for the input gate.

Usage:
    python3 -I summarize.py --meta META.json --out RESULT.json \
        --pass 'REP|LABEL|RAW.json|mode,mode|route,route|DWELL' [--pass ...]

Each --pass names one raw results file written by one gate process, and the
cells it was supposed to produce (modes x routes). A cell is one hosting mode,
one input route and whether it ran after a dwell. Rules:

* A cell passes only if every check for its route holds. Checks read what the
  PAGE or a delegate saw, never what the harness sent.
* Errored, skipped and missing trials count as failures. They are reported
  separately from check failures and are never dropped.
* A cell is flaky when its pass/fail result differs between reps.
* Exit 0 only if every cell passes in every rep, with 0 focus steals,
  0 visible windows and, when the meta carries the sound server's reading
  (gate.zsh, ofs-285.15), 0 sound requests from Offstage processes over the
  run. Otherwise exit 1.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib/python"))
import sound_requests  # noqa: E402

Check = tuple[str, bool]


def page(step: Any) -> dict[str, Any]:
    """The page report of a step, or {} when the step is absent or errored."""
    if not isinstance(step, dict):
        return {}
    report = step.get("page")
    return report if isinstance(report, dict) and "error" not in report else {}


def step_note(trial: dict[str, Any], name: str) -> str | None:
    step = trial.get(name)
    return step.get("note") if isinstance(step, dict) else None


def trusted_click(trial: dict[str, Any]) -> bool:
    report = page(trial.get("click"))
    events = [e for e in report.get("log", []) if e.get("type") == "click"]
    return report.get("clicks", 0) >= 1 and bool(events) and all(e.get("trusted") for e in events)


def trusted_keys(trial: dict[str, Any]) -> bool:
    log = page(trial.get("type")).get("log", [])
    downs = [e for e in log if e.get("type") == "keydown"]
    return bool(downs) and all(e.get("trusted") for e in downs)


def hovered(trial: dict[str, Any]) -> bool:
    return bool(page(trial.get("hover")).get("hoverMatches")) or bool(
        page(trial.get("hoverSimulateMouseMove")).get("hoverMatches")
    )


# The product cells' routes (`--target app`), and the product's route name each one must run on.
PRODUCT_ROUTES = {"production-spi": "spi", "production-nsevent": "nsevent"}
PRODUCT_STEPS = ("click", "type", "press", "chord", "meta", "metaUnbound", "popup", "fileChooser", "hover", "otp", "select",
                 "confirm", "alert", "scroll")
# The NSEvent route's gaps (ofs-5uz.3): hover (a mouse move to the host window reaches no :hover) and select (never a
# click on a <select>). Refused before anything is sent, so the step's error is expected.
NSEVENT_GAP_STEPS = ("hover", "select")


def outcome(trial: dict[str, Any], name: str) -> dict[str, Any]:
    """The product's answer to a step's action (`WebKitEngine.perform`), or {}."""
    step = trial.get(name)
    answer = step.get("outcome") if isinstance(step, dict) else None
    return answer if isinstance(answer, dict) else {}


def production_route(trial: dict[str, Any]) -> str | None:
    """The product route a product cell's actions must run on: spi or nsevent."""
    return PRODUCT_ROUTES.get(trial.get("route", ""))


def on_production_route(trial: dict[str, Any], name: str) -> bool:
    """The step's action ran on the cell's production driver (SPI or NSEvent) and nothing failed first."""
    answer = outcome(trial, name)
    return (answer.get("route") == production_route(trial) and not answer.get("failedRoutes")
            and "error" not in answer)


def route_gap(trial: dict[str, Any], name: str) -> bool:
    """The step was refused before anything was sent: no input route could take it, in the product's words naming the
    NSEvent route's reason (`capabilityUnavailable(noInputRoute)`)."""
    step = trial.get(name)
    if not isinstance(step, dict):
        return False
    return (step.get("errorKind") == "capabilityUnavailable(noInputRoute)"
            and "nsevent: " in str(step.get("error", "")))


def reached_page(trial: dict[str, Any], name: str, target: str) -> bool:
    """Any pointer, mouse or click event on `target` in the step's page log."""
    kinds = ("pointer", "mouse", "click")
    return any(e.get("target") == target and str(e.get("type", "")).startswith(kinds)
               for e in page(trial.get(name)).get("log", []))


def nsevent_checks(trial: dict[str, Any]) -> list[Check]:
    """What the NSEvent route adds to a product cell (ofs-5uz.3): trusted keys from a per-key fill, a named key and a
    chord with its modifier, two Meta chords (one WebKit's key bindings act on, one bound to nothing that WebKit hands
    back to AppKit, which must change nothing), a trusted wheel event, hover and select as route gaps with nothing sent,
    and every send inside the product's injection scope."""
    typed = page(trial.get("type"))
    type_entry = outcome(trial, "type").get("textEntry") or {}
    pressed = page(trial.get("press"))
    chord = page(trial.get("chord"))
    meta = page(trial.get("meta"))
    unbound = page(trial.get("metaUnbound"))
    hover = page(trial.get("hover"))
    select = page(trial.get("select"))

    def trusted_key(report: dict[str, Any], key: str, meta_key: bool = False) -> bool:
        downs = [e for e in report.get("log", []) if e.get("type") == "keydown"]
        return (any(e.get("key") == key and (not meta_key or e.get("meta") is True) for e in downs)
                and all(e.get("trusted") for e in downs))

    def typed_nothing(report: dict[str, Any]) -> bool:
        return not any(e.get("type") in ("beforeinput", "input") for e in report.get("log", []))

    wheels = [e for e in page(trial.get("scroll")).get("log", []) if e.get("type") == "wheel"]
    return [
        ("fill typed per key, trusted", trusted_keys(trial) and type_entry.get("entry") == "per-key"
         and type_entry.get("verified") is True and typed.get("value") == "Hi!"),
        ("named key pressed", pressed.get("value") == "Hi" and trusted_key(pressed, "Backspace")
         and on_production_route(trial, "press")),
        ("chord with its modifier", chord.get("caret") == 1 and trusted_key(chord, "ArrowLeft")
         and on_production_route(trial, "chord")),
        ("Meta chord moves the caret", meta.get("caret") == 2 and meta.get("value") == "Hi"
         and trusted_key(meta, "ArrowRight", meta_key=True) and on_production_route(trial, "meta")),
        ("unbound Meta chord changes nothing", unbound.get("caret") == 2 and unbound.get("value") == "Hi"
         and trusted_key(unbound, "k", meta_key=True) and typed_nothing(unbound)
         and on_production_route(trial, "metaUnbound")),
        ("hover is a route gap, nothing sent", route_gap(trial, "hover") and hover.get("hoverMatches") is False
         and not reached_page(trial, "hover", "hoverTarget")),
        ("select is a route gap, nothing sent", route_gap(trial, "select") and select.get("menu") == "Alpha"
         and not reached_page(trial, "select", "menu")),
        ("trusted wheel event", bool(wheels) and all(e.get("trusted") for e in wheels)
         and on_production_route(trial, "scroll")),
        ("every send inside the injection scope", int(trial.get("injectionSpans", 0) or 0) > 0
         and int(trial.get("injectionRefusals", 0) or 0) == 0),
    ]


def product_checks(trial: dict[str, Any]) -> list[Check]:
    """The product cells (ofs-vhe.21): each step passes on what the page or the product's own delegates saw, under the
    product's documented policies (docs/architecture.md, "Page policies", "Text entry"), and only when its action ran on
    the cell's production driver: SPI, or NSEvent (ofs-5uz.3), whose cells add `nsevent_checks` and expect hover and
    select to be its gaps."""
    is_nsevent = production_route(trial) == "nsevent"
    typed = page(trial.get("type"))
    popup = trial.get("popup") if isinstance(trial.get("popup"), dict) else {}
    popup_tabs = popup.get("popupTabs") or []
    hosting = popup.get("sessionHosting")

    def hosted_like_session(tab: dict[str, Any]) -> bool:
        """Hidden: no window. Live: the product's own live host window (`NativePopupSuppression.HostWindow`)."""
        window = tab.get("window") or {}
        if hosting == "hidden":
            return window.get("windowless") is True
        return window.get("windowless") is False and window.get("productHostWindow") is True

    otp_entry = outcome(trial, "otp").get("textEntry") or {}
    confirm = trial.get("confirm") if isinstance(trial.get("confirm"), dict) else {}
    held = outcome(trial, "confirm").get("openedDialog") or {}
    answered = (confirm.get("answer") or {}).get("answered") or {}
    alert = trial.get("alert") if isinstance(trial.get("alert"), dict) else {}
    alert_events = (alert.get("notices") or {}).get("events") or []
    checks: list[Check] = [
        ("trusted click by ref", trusted_click(trial) and on_production_route(trial, "click")),
        ("fill then focus", typed.get("value") == "Hi!" and typed.get("active") == "textField"
         and on_production_route(trial, "type")),
        ("popup became a session tab", on_production_route(trial, "popup")
         and (page(popup).get("popup") or {}).get("opened") is True
         and len(popup_tabs) == 1 and all(hosted_like_session(t) for t in popup_tabs)),
        ("file chooser held, canceled and counted", on_production_route(trial, "fileChooser")
         and (trial.get("fileChooser") or {}).get("heldFileChoosers") == 1
         and (trial.get("fileChooser") or {}).get("refusedFileChoosers") == 1
         and page(trial.get("fileChooser")).get("file") is None),
        ("one-time code per key in one fill", page(trial.get("otp")).get("otp") == "123456"
         and otp_entry.get("entry") == "per-key" and str(otp_entry.get("target", "")).startswith("one-time-code group")
         and otp_entry.get("verified") is True and on_production_route(trial, "otp")),
        ("confirm held and answered", held.get("kind") == "confirm"
         and outcome(trial, "confirm").get("route") == production_route(trial)
         and answered.get("kind") == "confirm" and page(confirm).get("confirm") is True),
        ("alert accepted", page(alert).get("alert") == "returned" and not outcome(trial, "alert").get("openedDialog")
         and on_production_route(trial, "alert")
         and any(e.get("kind") == "dialogClosed" and (e.get("dialog") or {}).get("kind") == "alert"
                 and e.get("resolution") == "acceptedAlert" for e in alert_events)),
    ]
    if is_nsevent:
        return checks + nsevent_checks(trial)
    return checks + [
        ("hover", page(trial.get("hover")).get("hoverMatches") is True and on_production_route(trial, "hover")),
        ("select option", page(trial.get("select")).get("menu") == "Bravo" and on_production_route(trial, "select")),
    ]


def route_checks(trial: dict[str, Any]) -> list[Check]:
    """Checks every route must meet, then the checks specific to the route."""
    if trial.get("route") in PRODUCT_ROUTES:
        return product_checks(trial)
    typed = page(trial.get("type"))
    checks: list[Check] = [
        ("trusted click", trusted_click(trial)),
        ("focus and type", typed.get("value") == "Hi!" and typed.get("active") == "textField"),
        ("popup granted", (trial.get("popup") or {}).get("popupRequests", 0) > 0),
        ("file chooser granted", (trial.get("fileChooser") or {}).get("openPanelRequests", 0) > 0),
        ("hover", hovered(trial)),
        ("otp typed key by key", page(trial.get("otpKeys")).get("otp") == "123456"),
        ("confirm reaches delegate", (trial.get("confirm") or {}).get("confirmRequests", 0) > 0),
    ]
    route = trial["route"]
    if route == "spi":
        by_id = page(trial.get("clickByIdentifier"))
        checks += [
            ("select option", page(trial.get("select")).get("menu") == "Bravo"),
            ("click by node identifier", by_id.get("clicks", 0) > 0),
        ]
    elif route == "nsevent-key":
        checks += [
            ("trusted per-key events", trusted_keys(trial)),
            ("otp paste", page(trial.get("otpPaste")).get("otp") == "123456"),
        ]
    return checks


def visible_windows(trial: dict[str, Any]) -> list[dict[str, Any]]:
    """Windows the user could have seen: the sampler's first sighting if it caught one (it hides
    the window at once, so the end-of-trial list can be empty), else the end-of-trial list."""
    violation = trial.get("windowViolation")
    source = violation.get("windows", []) if isinstance(violation, dict) else trial.get("onScreenWindows", [])
    return [w for w in source if w.get("visibleToUser")]


def invisibility_counts(trial: dict[str, Any]) -> tuple[int, int]:
    """Focus steals (the app became active, resigned active, or became frontmost) and visible windows. A resign counts:
    the app never becomes active, so AppKit announcing a resign means it was active after all (ofs-5uz.1). Product
    cells run with no active-app override (ofs-5uz.27) and are judged the same way."""
    steals = (int(trial.get("appActivations", 0) or 0) + int(trial.get("appResignations", 0) or 0)
              + (1 if trial.get("frontmostBecameSelf") else 0))
    return steals, len(visible_windows(trial))


def override_failures(trial: dict[str, Any], forced_active_installed: bool) -> list[str]:
    """The active-app override a binary nsevent cell needs: the binary's own, app-global (`gate-global`). Product cells
    need none: the product's NSEvent route works without one (ofs-5uz.3), and its activation evidence is the per-cell
    focus checks and the app's counters."""
    if not trial.get("forcesActiveApp") or trial.get("route") in PRODUCT_ROUTES:
        return []
    return [] if forced_active_installed else ["_isActiveApp override unavailable"]


# The app's own invisibility counters (`offstage-mcp status --json`, app.counters) judged over an in-app run: the run
# holds an agent-action scope, so the 10 ms active sampler runs throughout (ofs-5uz.1). frontmost_changes is reported,
# not judged: the person may switch apps during the run, and the per-cell frontmost check already judges Offstage.
JUDGED_APP_COUNTERS = ("activations", "deactivations", "active_outside_injection", "own_windows_on_display")


def app_counter_failures(meta: dict[str, Any]) -> list[str]:
    """Non-zero judged counters over the run (after minus before, same app process), or why they cannot be judged."""
    counters = meta.get("app_counters")
    if not isinstance(counters, dict):
        return []
    before, after = counters.get("before"), counters.get("after")
    if not isinstance(before, dict) or not isinstance(after, dict):
        return [f"app counters unreadable: {counters.get('error') or 'no reading'}"]
    if counters.get("same_process") is False:
        return ["app counters span an app restart, so the run's counts are unknown"]
    failures = []
    for key in JUDGED_APP_COUNTERS:
        if key not in after:
            failures.append(f"app counter {key} missing")
            continue
        delta = int(after.get(key, 0) or 0) - int(before.get(key, 0) or 0)
        if delta:
            failures.append(f"app counter {key} +{delta}")
    return failures


def sound_request_failures(meta: dict[str, Any]) -> list[str]:
    """Each sound-server request from an Offstage process over the run (gate.zsh reads the server's log after the run,
    harness/lib/python/sound_requests.py), or why the run's requests are unknown. Nothing when the meta has no reading
    (results summarized from before ofs-285.15). When the app's silent-sound hook fired (OFFSTAGE_TEST_SILENT_SOUND=1)
    and the reading holds no request from an Offstage process, that is a failure too: the demonstration showed nothing."""
    if "sound_requests" not in meta:
        return []
    found = sound_requests.failures(meta["sound_requests"])
    if meta.get("silent_sound_hook_fired"):
        reply = meta.get("silent_sound") if isinstance(meta.get("silent_sound"), dict) else {}
        found += sound_requests.silent_sound_failures(meta["sound_requests"], reply.get("sound_id"))
    return found


def describe_window(window: dict[str, Any]) -> str:
    """Which window, which frame, which display (ofs-faf.23)."""
    app_kit = window.get("appKit") if isinstance(window.get("appKit"), dict) else {}
    display = window.get("display") if isinstance(window.get("display"), dict) else {}
    kind = f"{app_kit['class']} \"{app_kit['title']}\"" if app_kit else "a window AppKit does not list"
    where = (f"display {display['id']} (index {display['index']}, bounds {display['bounds']})"
             if display else "no display")
    return (f"window #{window.get('windowNumber')} {kind}: server bounds {window.get('bounds')}, "
            f"alpha {window.get('alpha')}, on {where}")


def display_events_note(trial: dict[str, Any]) -> str:
    events = trial.get("displayEventsDuringTrial") or []
    if not events:
        return "no display or sleep/wake event during the cell (not explained by a display change)"
    names = sorted({e.get("name", "?") for e in events})
    return f"{len(events)} display/sleep/wake event(s) during the cell: {', '.join(names)} (a display change moves parked windows)"


def window_failure(trial: dict[str, Any]) -> str:
    violation = trial.get("windowViolation") if isinstance(trial.get("windowViolation"), dict) else {}
    windows = visible_windows(trial)
    detail = "; ".join(describe_window(w) for w in windows)
    when = f" at +{violation['atSeconds']:.1f}s during step '{violation.get('step')}'" if violation else " at the end of the cell"
    return (f"visible window x{len(windows)}{when}: {detail}; host window {trial.get('windowFrame')} -> "
            f"{trial.get('windowFrameAfter')}; {display_events_note(trial)}")


def evaluate_trial(trial: dict[str, Any], forced_active_installed: bool) -> dict[str, Any]:
    """One cell outcome: status is pass, fail, error or skipped."""
    if "skipped" in trial:
        return {"status": "skipped", "failures": [f"skipped: {trial['skipped']}"]}
    if "error" in trial:
        return {"status": "error", "failures": [f"error: {trial['error']}"]}
    failures = [f"check failed: {name}" for name, ok in route_checks(trial) if not ok]
    steals, windows = invisibility_counts(trial)
    if steals:
        failures.append(
            f"focus steal x{steals} (app activated or became frontmost; frontmost {trial.get('frontmostBefore')} -> {trial.get('frontmostAfter')})"
        )
    if windows:
        failures.append(window_failure(trial))
    failures += override_failures(trial, forced_active_installed)
    if trial.get("dwellCapSeconds", 0) > 0:
        state = (trial.get("processAfterDwell") or {}).get("state")
        if state != "suspended":
            failures.append(f"process not suspended after dwell (state={state}, cap hit={trial.get('dwellHitCap')})")
    for name in ("click", "type", "popup", "fileChooser", "hover", "otpKeys", "select", "confirm", "clickByIdentifier"):
        note = step_note(trial, name)
        if note and "missing" in note:
            failures.append(f"{name}: {note}")
    if trial.get("route") in PRODUCT_ROUTES:
        # The product's own words for a step it could not do: they name the gap (a route ruled out, a refusal). The
        # NSEvent route's own gaps are expected, and judged by their checks.
        expected = NSEVENT_GAP_STEPS if production_route(trial) == "nsevent" else ()
        for name in PRODUCT_STEPS:
            if name in expected:
                continue
            step = trial.get(name)
            if isinstance(step, dict) and step.get("error"):
                failures.append(f"{name}: {step['error']}")
        if trial.get("gateSPIUsed"):
            failures.append(f"the gate's own SPI was used in a product cell: {', '.join(trial['gateSPIUsed'])}")
    return {
        "status": "fail" if failures else "pass",
        "failures": failures,
        "focus_steals": steals,
        "visible_windows": windows,
        "dwell_seconds": trial.get("dwellSeconds"),
        "driver": trial.get("driver", "gate"),
    }


def cell_id(mode: str, route: str, is_dwell: bool) -> str:
    return f"{mode}/{route}" + ("/dwell" if is_dwell else "")


def load_pass(spec: str) -> dict[str, Any]:
    rep, label, raw, modes, routes, dwell = spec.split("|")
    return {
        "rep": int(rep), "label": label, "raw": raw, "dwell": dwell == "1",
        "expected": [(m, r) for m in modes.split(",") for r in routes.split(",")],
    }


def collect(specs: list[dict[str, Any]], product: dict[str, Any] | None = None) -> dict[str, list[dict[str, Any]]]:
    """cell id -> one outcome per rep (in order). Missing trials become errors. When `product` is given, the first
    raw file's product facts (what the product cells ran on) are put in it."""
    cells: dict[str, list[dict[str, Any]]] = {}
    for spec in specs:
        trials: dict[tuple[str, str], dict[str, Any]] = {}
        forced_ok = False
        raw_path = Path(spec["raw"])
        if raw_path.exists():
            try:
                data = json.loads(raw_path.read_text())
                forced_ok = bool(data.get("forcedActiveInstalled"))
                trials = {(t["mode"], t["route"]): t for t in data.get("trials", [])}
                if product is not None and not product and isinstance(data.get("product"), dict):
                    product.update(data["product"])
            except (json.JSONDecodeError, KeyError) as error:
                print(f"unreadable results {raw_path}: {error}", file=sys.stderr)
        for mode, route in spec["expected"]:
            trial = trials.get((mode, route))
            outcome = (
                evaluate_trial(trial, forced_ok) if trial
                else {"status": "error", "failures": [f"error: no trial recorded ({raw_path.name} missing or crashed)"]}
            )
            outcome["rep"] = spec["rep"]
            cells.setdefault(cell_id(mode, route, spec["dwell"]), []).append(outcome)
    return cells


def build_report(meta: dict[str, Any], cells: dict[str, list[dict[str, Any]]],
                 product: dict[str, Any] | None = None) -> dict[str, Any]:
    cell_report: dict[str, Any] = {}
    for cid, outcomes in sorted(cells.items()):
        results = [o["status"] == "pass" for o in outcomes]
        drivers = sorted({o["driver"] for o in outcomes if o.get("driver")})
        cell_report[cid] = {
            "passes": sum(results),
            "reps": len(results),
            "flaky": len(set(results)) > 1,
            "statuses": [o["status"] for o in outcomes],
            "failures": sorted({f for o in outcomes for f in o["failures"]}),
            "dwell_seconds": [o.get("dwell_seconds") for o in outcomes if o.get("dwell_seconds") is not None],
            # production: every step through the product's engine and input router; gate: spike 1's drivers.
            "driver": drivers[0] if len(drivers) == 1 else ("mixed" if drivers else "none"),
        }
    all_outcomes = [o for outcomes in cells.values() for o in outcomes]
    steals = sum(o.get("focus_steals", 0) for o in all_outcomes)
    windows = sum(o.get("visible_windows", 0) for o in all_outcomes)
    failing = [c for c, r in cell_report.items() if r["passes"] < r["reps"]]
    flaky = [c for c, r in cell_report.items() if r["flaky"]]
    errored = [c for c, r in cell_report.items() if "error" in r["statuses"]]
    skipped = [c for c, r in cell_report.items() if "skipped" in r["statuses"]]
    counter_failures = app_counter_failures(meta)
    sound_failures = sound_request_failures(meta)
    ok = not failing and not flaky and steals == 0 and windows == 0 and not counter_failures and not sound_failures
    production_cells = [c for c, r in cell_report.items() if r["driver"] == "production"]
    return {
        **meta,
        "app_counter_failures": counter_failures,
        "sound_request_failures": sound_failures,
        "production_driver_cells": production_cells,
        "product_facts": product or None,
        "focus_steals": steals,
        "visible_windows": windows,
        "cells_total": len(cell_report),
        "failing_cells": failing,
        "flaky_cells": flaky,
        "errored_cells": errored,
        "skipped_cells": skipped,
        "ok": ok,
        "cells": cell_report,
    }


def print_report(report: dict[str, Any]) -> None:
    cells = report["cells"]
    drivers = sorted({r.get("driver", "gate") for r in cells.values()})
    driver = drivers[0] if len(drivers) == 1 else "mixed (" + " + ".join(drivers) + ")"
    print(f"gate: {report['cells_total']} cells x {report['reps']} rep(s), spi_disable={report.get('spi_disable') or '-'}, "
          f"driver={driver}")
    for cid, r in cells.items():
        mark = "FLAKY" if r["flaky"] else ("ok" if r["passes"] == r["reps"] else "FAIL")
        print(f"  {mark:5} {cid}  {r['passes']}/{r['reps']}")
        checks = [x.removeprefix("check failed: ") for x in r["failures"] if x.startswith("check failed: ")]
        others = [x for x in r["failures"] if not x.startswith("check failed: ")]
        if checks:
            print(f"        failed checks: {'; '.join(checks)}")
        for failure in others:
            print(f"        - {failure}")
    print(f"focus steals: {report['focus_steals']}  visible windows: {report['visible_windows']}")
    counters = report.get("app_counters")
    if isinstance(counters, dict) and isinstance(counters.get("after"), dict):
        after, before = counters["after"], counters.get("before") or {}
        shown = ", ".join(f"{k} {int(after.get(k, 0) or 0) - int(before.get(k, 0) or 0)}"
                          for k in JUDGED_APP_COUNTERS + ("frontmost_changes",))
        print(f"app counters over the run ({counters.get('source', 'status')}): {shown}")
    for failure in report.get("app_counter_failures") or []:
        print(f"  - {failure}")
    if "sound_requests" in report:
        print(sound_requests.summary_line(report["sound_requests"]))
        for failure in report.get("sound_request_failures") or []:
            print(f"  - {failure}")
    for key, title in (("failing_cells", "FAILING"), ("flaky_cells", "FLAKY"),
                       ("errored_cells", "ERRORED"), ("skipped_cells", "SKIPPED")):
        if report[key]:
            print(f"{title}: {', '.join(report[key])}")
    print("RESULT: " + ("GREEN" if report["ok"] else "RED"))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--meta", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--pass", dest="passes", action="append", required=True)
    args = parser.parse_args()
    meta = json.loads(Path(args.meta).read_text())
    product: dict[str, Any] = {}
    cells = collect([load_pass(p) for p in args.passes], product)
    report = build_report(meta, cells, product)
    Path(args.out).write_text(json.dumps(report, indent=2, sort_keys=True) + "\n")
    print_report(report)
    sys.exit(0 if report["ok"] else 1)


if __name__ == "__main__":
    main()
