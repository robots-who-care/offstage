"""Checks that the summarizer reads the window audit and the product cells' policies: run
`python3 -I harness/gate/test_summarize.py`."""

import contextlib
import io
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import summarize  # noqa: E402

HOST_WINDOW = {
    "visibleToUser": True, "windowNumber": 7, "bounds": "{{240, 34}, {800, 600}}", "alpha": 1,
    "display": {"id": 1, "index": 0, "bounds": "{{0, 0}, {2560, 1440}}"},
    "appKit": {"class": "HostWindow", "title": "Offstage gate host window"},
}


def trial(**overrides):
    base = {"mode": "offscreen", "route": "spi", "windowFrame": "{{-30000, -30000}, {800, 600}}",
            "windowFrameAfter": "{{-30000, -30000}, {800, 600}}", "onScreenWindows": []}
    return {**base, **overrides}


class WindowAuditTests(unittest.TestCase):
    def test_sampler_sighting_counts_even_when_the_window_was_hidden_afterward(self):
        violation = {"atSeconds": 3.2, "step": "select", "windows": [HOST_WINDOW]}
        self.assertEqual(summarize.invisibility_counts(trial(windowViolation=violation))[1], 1)

    def test_failure_names_window_frame_display_and_step(self):
        violation = {"atSeconds": 3.2, "step": "select", "windows": [HOST_WINDOW]}
        text = summarize.window_failure(trial(windowViolation=violation))
        for expected in ("#7", "HostWindow", "{{240, 34}, {800, 600}}", "display 1", "step 'select'"):
            self.assertIn(expected, text)

    def test_display_events_are_named_as_an_explanation(self):
        events = [{"atSeconds": 1.0, "name": "NSApplicationDidChangeScreenParametersNotification"}]
        violation = {"atSeconds": 1.1, "step": "dwell", "windows": [HOST_WINDOW]}
        text = summarize.window_failure(trial(windowViolation=violation, displayEventsDuringTrial=events))
        self.assertIn("1 display/sleep/wake event(s)", text)
        self.assertIn("NSApplicationDidChangeScreenParametersNotification", text)

    def test_no_event_says_it_is_not_explained_by_a_display_change(self):
        text = summarize.window_failure(trial(onScreenWindows=[HOST_WINDOW]))
        self.assertIn("not explained by a display change", text)

    def test_parked_window_off_every_display_is_not_a_violation(self):
        parked = {**HOST_WINDOW, "visibleToUser": False, "display": None}
        self.assertEqual(summarize.invisibility_counts(trial(onScreenWindows=[parked]))[1], 0)


def clicked(target):
    return [{"type": t, "trusted": True, "target": target} for t in ("pointerdown", "mousedown", "mouseup", "click")]


def spi(**extra):
    return {"route": "spi", "failedRoutes": [], **extra}


def product_trial(**overrides):
    """A product cell (ofs-vhe.21) that meets every product policy; tests break one thing at a time."""
    notice = {"kind": "dialogClosed", "dialog": {"id": 2, "kind": "alert"}, "resolution": "acceptedAlert"}
    base = {
        "mode": "hidden", "route": "production-spi", "driver": "production", "onScreenWindows": [], "gateSPIUsed": [],
        "click": {"outcome": spi(), "page": {"log": clicked("clickTarget"), "clicks": 1}},
        "type": {"outcome": spi(textEntry={"entry": "paste-style", "verified": True}),
                 "page": {"value": "Hi!", "active": "textField"}},
        "popup": {"outcome": spi(), "page": {"popup": {"opened": True}}, "sessionHosting": "hidden",
                  "popupTabs": [{"tab": "t2", "window": {"windowless": True}}]},
        "fileChooser": {"outcome": spi(), "heldFileChoosers": 1, "refusedFileChoosers": 1, "page": {"file": None}},
        "hover": {"outcome": spi(), "page": {"hoverMatches": True}},
        "otp": {"outcome": spi(textEntry={"entry": "per-key", "target": "one-time-code group of 6 boxes", "verified": True}),
                "page": {"otp": "123456"}},
        "select": {"outcome": spi(), "page": {"menu": "Bravo"}},
        "confirm": {"outcome": spi(openedDialog={"id": 1, "kind": "confirm"}),
                    "answer": {"answered": {"id": 1, "kind": "confirm"}}, "page": {"confirm": True}},
        "alert": {"outcome": spi(openedDialog=None), "notices": {"events": [notice]}, "page": {"alert": "returned"}},
    }
    return {**base, **overrides}


class ProductCellTests(unittest.TestCase):
    def failures(self, trial):
        return summarize.evaluate_trial(trial, forced_active_installed=False)["failures"]

    def test_a_cell_meeting_every_product_policy_passes(self):
        outcome = summarize.evaluate_trial(product_trial(), forced_active_installed=False)
        self.assertEqual(outcome["failures"], [])
        self.assertEqual(outcome["driver"], "production")

    def test_a_step_the_product_could_not_do_fails_in_its_own_words(self):
        gap = "no input route can click here, so nothing was sent (spi: input.interaction.click is unavailable)"
        trial = product_trial(click={"outcome": {"error": gap}, "error": gap, "page": {"log": []}})
        failures = self.failures(trial)
        self.assertIn("check failed: trusted click by ref", failures)
        self.assertIn(f"click: {gap}", failures)

    def test_a_script_fallback_or_a_failed_route_first_is_not_the_production_route(self):
        trial = product_trial(select={"outcome": {"route": "script", "failedRoutes": []}, "page": {"menu": "Bravo"}})
        self.assertIn("check failed: select option", self.failures(trial))
        failed_first = spi(failedRoutes=[{"route": "spi", "reason": "x"}])
        trial = product_trial(hover={"outcome": failed_first, "page": {"hoverMatches": True}})
        self.assertIn("check failed: hover", self.failures(trial))

    def test_a_file_chooser_must_be_held_then_canceled_and_counted(self):
        trial = product_trial(fileChooser={"outcome": spi(), "heldFileChoosers": 1, "refusedFileChoosers": 0, "page": {"file": None}})
        self.assertIn("check failed: file chooser held, canceled and counted", self.failures(trial))
        trial = product_trial(fileChooser={"outcome": spi(), "heldFileChoosers": 0, "refusedFileChoosers": 1, "page": {"file": None}})
        self.assertIn("check failed: file chooser held, canceled and counted", self.failures(trial))

    def test_a_popup_must_be_one_tab_hosted_like_its_session(self):
        windowed = {"outcome": spi(), "page": {"popup": {"opened": True}}, "sessionHosting": "hidden",
                    "popupTabs": [{"tab": "t2", "window": {"windowless": False}}]}
        self.assertIn("check failed: popup became a session tab", self.failures(product_trial(popup=windowed)))
        live = {**windowed, "sessionHosting": "live",
                "popupTabs": [{"tab": "t2", "window": {"windowless": False, "productHostWindow": True}}]}
        self.assertNotIn("check failed: popup became a session tab", self.failures(product_trial(popup=live)))
        # Live: any other window (here the gate's own, or one whose facts do not say) is not hosted like the session.
        for window in ({"windowless": False, "productHostWindow": False}, {"windowless": False}, {"windowless": True}):
            other = {**live, "popupTabs": [{"tab": "t2", "window": window}]}
            self.assertIn("check failed: popup became a session tab", self.failures(product_trial(popup=other)), window)

    def test_a_confirm_must_be_held_then_answered_and_an_alert_accepted_without_being_held(self):
        unheld = {"outcome": spi(openedDialog=None), "answer": {"error": "no dialog"}, "page": {"confirm": True}}
        self.assertIn("check failed: confirm held and answered", self.failures(product_trial(confirm=unheld)))
        held_alert = {"outcome": spi(openedDialog={"id": 2, "kind": "alert"}), "notices": {"events": []}, "page": {"alert": None}}
        self.assertIn("check failed: alert accepted", self.failures(product_trial(alert=held_alert)))

    def test_the_code_must_be_one_per_key_fill_into_the_group(self):
        pasted = {"outcome": spi(textEntry={"entry": "paste-style", "target": "field", "verified": True}), "page": {"otp": "123456"}}
        self.assertIn("check failed: one-time code per key in one fill", self.failures(product_trial(otp=pasted)))

    def test_the_gates_own_spi_in_a_product_cell_fails_it(self):
        failures = self.failures(product_trial(gateSPIUsed=["_performInteraction:completionHandler:"]))
        self.assertTrue(any("gate's own SPI" in f for f in failures))

    def test_a_dwell_cell_needs_the_process_suspended(self):
        trial = product_trial(dwellCapSeconds=120, processAfterDwell={"state": "background"}, dwellHitCap=True)
        self.assertTrue(any("process not suspended after dwell" in f for f in self.failures(trial)))
        trial = product_trial(dwellCapSeconds=120, processAfterDwell={"state": "suspended"}, dwellSeconds=3.1)
        self.assertEqual(self.failures(trial), [])

    def test_report_marks_production_cells_and_keeps_the_product_facts(self):
        cells = {"hidden/production-spi": [summarize.evaluate_trial(product_trial(), False)]}
        report = summarize.build_report({"mode": "quick"}, cells, {"driver": "production"})
        self.assertEqual(report["production_driver_cells"], ["hidden/production-spi"])
        self.assertEqual(report["cells"]["hidden/production-spi"]["driver"], "production")
        self.assertEqual(report["product_facts"], {"driver": "production"})
        self.assertTrue(report["ok"])


def nsevent_trial(**overrides):
    """A binary nsevent cell that passed every route check, with the binary's own app-global override."""
    page_log = {"clicks": 1, "log": [{"type": "click", "trusted": True}]}
    typed = {"value": "Hi!", "active": "textField", "log": [{"type": "keydown", "trusted": True}]}
    base = trial(route="nsevent-key", forcesActiveApp=True, activeAppOverride="gate-global", appIsActive=True,
                 appActivations=0, appResignations=0,
                 click={"page": page_log}, type={"page": typed}, popup={"popupRequests": 1},
                 fileChooser={"openPanelRequests": 1}, hover={"page": {"hoverMatches": True}},
                 otpKeys={"page": {"otp": "123456"}}, otpPaste={"page": {"otp": "123456"}},
                 confirm={"confirmRequests": 1})
    return {**base, **overrides}


class BinaryOverrideTests(unittest.TestCase):
    def failures(self, trial, installed=True):
        return summarize.evaluate_trial(trial, installed)["failures"]

    def test_a_binary_cell_with_its_override_passes(self):
        self.assertEqual(self.failures(nsevent_trial()), [])

    def test_a_resign_is_a_focus_steal(self):
        outcome = summarize.evaluate_trial(nsevent_trial(appResignations=1), True)
        self.assertEqual(outcome["focus_steals"], 1)
        self.assertTrue(any("focus steal" in f for f in outcome["failures"]))

    def test_a_binary_cell_without_its_override_fails(self):
        self.assertEqual(self.failures(nsevent_trial(), installed=False), ["_isActiveApp override unavailable"])


def nsevent_gap(step, target):
    """A step the NSEvent route refused before sending anything, as the product reports it."""
    error = (f"no input route can {step} here, so nothing was sent "
             f"(nsevent: the NSEvent route cannot {step} {target})")
    return {"outcome": {"error": error}, "error": error, "errorKind": "capabilityUnavailable(noInputRoute)"}


def keys(*names, meta=False):
    return [{"type": "keydown", "trusted": True, "key": name, "meta": meta} for name in names]


def nsevent_product_trial(**overrides):
    """A production-nsevent cell (ofs-5uz.3) that meets every check; tests break one thing at a time."""
    ns = lambda **extra: {"route": "nsevent", "failedRoutes": [], **extra}  # noqa: E731
    cell = product_trial(
        mode="live", route="production-nsevent", injectionSpans=40, injectionRefusals=0,
        click={"outcome": ns(), "page": {"log": clicked("clickTarget"), "clicks": 1}},
        type={"outcome": ns(textEntry={"entry": "per-key", "target": "field", "verified": True}),
              "page": {"value": "Hi!", "active": "textField", "log": keys("H", "i", "!")}},
        press={"outcome": ns(), "page": {"value": "Hi", "log": keys("Backspace")}},
        chord={"outcome": ns(), "page": {"caret": 1, "log": keys("ArrowLeft")}},
        meta={"outcome": ns(), "page": {"caret": 2, "value": "Hi", "log": keys("ArrowRight", meta=True)}},
        metaUnbound={"outcome": ns(), "page": {"caret": 2, "value": "Hi", "log": keys("k", meta=True)}},
        popup={"outcome": ns(), "page": {"popup": {"opened": True}}, "sessionHosting": "live",
               "popupTabs": [{"tab": "t2", "window": {"windowless": False, "productHostWindow": True}}]},
        fileChooser={"outcome": ns(), "heldFileChoosers": 1, "refusedFileChoosers": 1, "page": {"file": None}},
        hover={**nsevent_gap("hover", "here"), "page": {"hoverMatches": False, "log": []}},
        otp={"outcome": ns(textEntry={"entry": "per-key", "target": "one-time-code group of 6 boxes", "verified": True}),
             "page": {"otp": "123456"}},
        select={**nsevent_gap("select", "an option"), "page": {"menu": "Alpha", "log": []}},
        confirm={"outcome": ns(openedDialog={"id": 1, "kind": "confirm"}),
                 "answer": {"answered": {"id": 1, "kind": "confirm"}}, "page": {"confirm": True}},
        alert={"outcome": ns(openedDialog=None), "page": {"alert": "returned"},
               "notices": {"events": [{"kind": "dialogClosed", "dialog": {"id": 2, "kind": "alert"},
                                       "resolution": "acceptedAlert"}]}},
        scroll={"outcome": ns(), "page": {"log": [{"type": "wheel", "trusted": True}]}},
    )
    return {**cell, **overrides}


class ProductNSEventCellTests(unittest.TestCase):
    def failures(self, trial):
        return summarize.evaluate_trial(trial, forced_active_installed=False)["failures"]

    def test_a_cell_meeting_every_check_passes_with_hover_and_select_as_gaps(self):
        outcome = summarize.evaluate_trial(nsevent_product_trial(), forced_active_installed=False)
        self.assertEqual(outcome["failures"], [])
        self.assertEqual(outcome["driver"], "production")

    def test_the_spi_route_or_a_script_fallback_is_not_the_nsevent_route(self):
        spi_click = {"outcome": spi(), "page": {"log": clicked("clickTarget"), "clicks": 1}}
        self.assertIn("check failed: trusted click by ref", self.failures(nsevent_product_trial(click=spi_click)))
        fell = {"outcome": {"route": "script", "failedRoutes": [{"route": "nsevent", "reason": "x"}]},
                "page": {"log": [{"type": "wheel", "trusted": True}]}}
        self.assertIn("check failed: trusted wheel event", self.failures(nsevent_product_trial(scroll=fell)))

    def test_a_paste_style_fill_or_an_untrusted_key_fails_the_fill(self):
        pasted = {"outcome": {"route": "nsevent", "failedRoutes": [], "textEntry": {"entry": "paste-style", "verified": True}},
                  "page": {"value": "Hi!", "active": "textField", "log": keys("H")}}
        self.assertIn("check failed: fill typed per key, trusted", self.failures(nsevent_product_trial(type=pasted)))
        untrusted = {"outcome": {"route": "nsevent", "failedRoutes": []},
                     "page": {"value": "Hi", "log": [{"type": "keydown", "trusted": False, "key": "Backspace"}]}}
        self.assertIn("check failed: named key pressed", self.failures(nsevent_product_trial(press=untrusted)))

    def test_a_chord_must_move_the_selection(self):
        chord = {"outcome": {"route": "nsevent", "failedRoutes": []}, "page": {"caret": 2, "log": keys("ArrowLeft")}}
        self.assertIn("check failed: chord with its modifier", self.failures(nsevent_product_trial(chord=chord)))

    def test_meta_chords_need_the_flag_the_caret_and_no_change(self):
        no_flag = {"outcome": {"route": "nsevent", "failedRoutes": []},
                   "page": {"caret": 2, "value": "Hi", "log": keys("ArrowRight")}}
        self.assertIn("check failed: Meta chord moves the caret", self.failures(nsevent_product_trial(meta=no_flag)))
        typed = {"outcome": {"route": "nsevent", "failedRoutes": []},
                 "page": {"caret": 3, "value": "Hik",
                          "log": keys("k", meta=True) + [{"type": "input", "trusted": True}]}}
        self.assertIn("check failed: unbound Meta chord changes nothing",
                      self.failures(nsevent_product_trial(metaUnbound=typed)))
        refused = {"outcome": {"error": "x"}, "error": "x", "page": {"caret": 2, "value": "Hi", "log": []}}
        failures = self.failures(nsevent_product_trial(metaUnbound=refused))
        self.assertIn("metaUnbound: x", failures)
        self.assertIn("check failed: unbound Meta chord changes nothing", failures)

    def test_a_hover_or_select_that_reached_the_page_is_not_a_gap(self):
        hovered = {"outcome": {"route": "nsevent", "failedRoutes": []}, "page": {"hoverMatches": True, "log": []}}
        self.assertIn("check failed: hover is a route gap, nothing sent", self.failures(nsevent_product_trial(hover=hovered)))
        clicked_menu = {**nsevent_gap("select", "an option"),
                        "page": {"menu": "Alpha", "log": [{"type": "mousedown", "trusted": True, "target": "menu"}]}}
        self.assertIn("check failed: select is a route gap, nothing sent",
                      self.failures(nsevent_product_trial(select=clicked_menu)))
        other_gap = {"error": "x", "errorKind": "targetRefused(covered)", "page": {"menu": "Alpha", "log": []}}
        failures = self.failures(nsevent_product_trial(select=other_gap))
        self.assertIn("check failed: select is a route gap, nothing sent", failures)
        self.assertNotIn("select: x", failures)

    def test_a_refused_scope_or_no_span_fails_the_cell(self):
        for broken in ({"injectionRefusals": 1}, {"injectionSpans": 0}):
            self.assertIn("check failed: every send inside the injection scope",
                          self.failures(nsevent_product_trial(**broken)), broken)

    def test_an_unexpected_step_error_fails_in_the_products_words(self):
        gap = "no input route can press here, so nothing was sent (nsevent: x)"
        failures = self.failures(nsevent_product_trial(press={"outcome": {"error": gap}, "error": gap, "page": {}}))
        self.assertIn(f"press: {gap}", failures)

    def test_the_report_marks_nsevent_cells_as_production(self):
        cells = {"live/production-nsevent": [summarize.evaluate_trial(nsevent_product_trial(), False)]}
        report = summarize.build_report({"mode": "quick"}, cells)
        self.assertEqual(report["production_driver_cells"], ["live/production-nsevent"])
        self.assertTrue(report["ok"])

    def test_a_product_cell_is_never_judged_on_an_override(self):
        self.assertEqual(self.failures(nsevent_product_trial(forcesActiveApp=True)), [])

    def test_with_no_override_a_product_cell_still_fails_on_any_focus_steal(self):
        # ofs-5uz.27: the product installs no active-app override; an activation, a resign or the app becoming
        # frontmost is still a focus steal that fails the cell.
        for steal in ({"appActivations": 1}, {"appResignations": 1}, {"frontmostBecameSelf": True}):
            outcome = summarize.evaluate_trial(nsevent_product_trial(**steal), forced_active_installed=False)
            self.assertEqual(outcome["focus_steals"], 1, steal)
            self.assertEqual(outcome["status"], "fail", steal)
            self.assertTrue(any(f.startswith("focus steal x1") for f in outcome["failures"]), steal)


class AppCounterTests(unittest.TestCase):
    ZERO = {"activations": 0, "deactivations": 0, "active_outside_injection": 0, "own_windows_on_display": 0,
            "frontmost_changes": 0}

    def report(self, counters):
        cells = {"live/production-nsevent": [summarize.evaluate_trial(nsevent_product_trial(), False)]}
        return summarize.build_report({"mode": "quick", "app_counters": counters}, cells)

    def test_zero_counters_over_the_run_keep_it_green(self):
        report = self.report({"before": self.ZERO, "after": {**self.ZERO, "frontmost_changes": 2}, "same_process": True})
        self.assertTrue(report["ok"])
        self.assertEqual(report["app_counter_failures"], [])

    def test_any_judged_counter_turns_it_red(self):
        for key in summarize.JUDGED_APP_COUNTERS:
            report = self.report({"before": self.ZERO, "after": {**self.ZERO, key: 3}, "same_process": True})
            self.assertFalse(report["ok"], key)
            self.assertEqual(report["app_counter_failures"], [f"app counter {key} +3"])

    def test_counters_already_counted_before_the_run_are_not_the_runs(self):
        before = {**self.ZERO, "activations": 1}
        self.assertTrue(self.report({"before": before, "after": before, "same_process": True})["ok"])

    def test_product_facts_with_only_the_scope_counts_keep_it_green(self):
        # ofs-5uz.27: the facts carry the injection scope's counts and nothing about an override.
        scope = {"scope": "InjectionScope.injecting", "spansOpened": 0, "spansRefused": 0, "revealedSessions": 0}
        cells = {"live/production-nsevent": [summarize.evaluate_trial(nsevent_product_trial(), False)]}
        counters = {"before": self.ZERO, "after": self.ZERO, "same_process": True}
        for key in ("injectionScope", "activeAppOverride"):  # the new key, and an older app's result (before ofs-4uw)
            report = summarize.build_report({"mode": "quick", "app_counters": counters}, cells, {key: scope})
            self.assertTrue(report["ok"], key)
            self.assertEqual(report["product_facts"], {key: scope})

    def test_unreadable_or_restarted_counters_are_red(self):
        self.assertFalse(self.report({"error": "status failed"})["ok"])
        self.assertFalse(self.report({"before": self.ZERO, "after": self.ZERO, "same_process": False})["ok"])

    def test_a_binary_run_has_no_app_counters_to_judge(self):
        cells = {"offscreen/nsevent-key": [summarize.evaluate_trial(nsevent_trial(), True)]}
        self.assertTrue(summarize.build_report({"mode": "quick"}, cells)["ok"])


class SoundRequestTests(unittest.TestCase):
    """The sound invariant (ofs-285.15): gate.zsh puts the sound server's reading in the meta; summarize judges it."""
    QUIET = {"since": 1.0, "until": 2.0, "pids": [4242], "offstage": [], "unnamed": [], "other_count": 3, "error": None}
    ALERT = {"epoch": 1.5, "time": "2026-12-26 15:43:30.785337-0800", "action_id": 4096, "pid": 4242, "name": "Offstage"}

    def report(self, reading):
        cells = {"live/production-nsevent": [summarize.evaluate_trial(nsevent_product_trial(), False)]}
        return summarize.build_report({"mode": "quick", "reps": 1, "sound_requests": reading}, cells)

    def test_no_request_from_an_offstage_process_keeps_it_green_and_prints_the_count(self):
        report = self.report(self.QUIET)
        self.assertTrue(report["ok"])
        self.assertEqual(report["sound_request_failures"], [])
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            summarize.print_report(report)
        self.assertIn("sound-server requests from Offstage processes over the run: 0 (3 from other processes, not counted)",
                      printed.getvalue())
        self.assertIn("RESULT: GREEN", printed.getvalue())

    def test_a_request_from_the_app_turns_it_red_naming_time_pid_name_and_action(self):
        report = self.report({**self.QUIET, "offstage": [self.ALERT]})
        self.assertFalse(report["ok"])
        self.assertEqual(report["sound_request_failures"], [
            "sound-server request from an Offstage process: 2026-12-26 15:43:30.785337-0800 pid 4242 (Offstage) actionID 4096"])
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            summarize.print_report(report)
        self.assertIn("over the run: 1", printed.getvalue())
        self.assertIn("RESULT: RED", printed.getvalue())

    def test_an_unreadable_log_is_red(self):
        self.assertFalse(self.report({**self.QUIET, "error": "/usr/bin/log show exited 64"})["ok"])

    def test_the_silent_sound_hooks_request_turns_it_red_as_a_request(self):
        silent = {**self.ALERT, "action_id": 4097}
        report = summarize.build_report({"mode": "quick", "reps": 1, "sound_requests": {**self.QUIET, "offstage": [silent]},
                                         "silent_sound_hook_fired": True, "silent_sound": {"played": True, "sound_id": 4097}},
                                        {"live/production-nsevent": [summarize.evaluate_trial(nsevent_product_trial(), False)]})
        self.assertFalse(report["ok"])
        self.assertEqual(report["sound_request_failures"], [
            "sound-server request from an Offstage process: 2026-12-26 15:43:30.785337-0800 pid 4242 (Offstage) actionID 4097"])

    def test_a_silent_sound_the_server_did_not_log_is_red_and_says_the_run_showed_nothing(self):
        report = summarize.build_report({"mode": "quick", "reps": 1, "sound_requests": self.QUIET,
                                         "silent_sound_hook_fired": True, "silent_sound": {"played": True, "sound_id": 4097}},
                                        {"live/production-nsevent": [summarize.evaluate_trial(nsevent_product_trial(), False)]})
        self.assertFalse(report["ok"])
        self.assertEqual(report["sound_request_failures"], [
            "OFFSTAGE_TEST_SILENT_SOUND=1: the app played its silent sound (sound id 4097), but the sound server logged no "
            "request from an Offstage process over the run, so this run does not show the sound invariant failing"])
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            summarize.print_report(report)
        self.assertIn("over the run: 0", printed.getvalue())
        self.assertIn("so this run does not show the sound invariant failing", printed.getvalue())
        self.assertIn("RESULT: RED", printed.getvalue())

    def test_results_from_before_the_invariant_are_not_judged_on_it(self):
        cells = {"offscreen/nsevent-key": [summarize.evaluate_trial(nsevent_trial(), True)]}
        report = summarize.build_report({"mode": "quick"}, cells)
        self.assertTrue(report["ok"])
        self.assertEqual(report["sound_request_failures"], [])


if __name__ == "__main__":
    unittest.main()
