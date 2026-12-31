"""The app bench's idle scenarios (ofs-3jg.1): wake, restore, unload_floor, idle_windowless, idle_offscreen,
five_idle_persistent and three_ctx_persistent.

A mixin of `AppBench` (bench_app.py): it uses the bench's helpers, pauses (which watch for a window on a display),
measurements and status reads, and plays Claude Code's side of MCP through the real helper like every app scenario.
The statistics and verdicts are in latency.py. See harness/bench.md, "Wake, restore and the unload floor".

Every persistent store here is a dev store made for the run (`offstage-mcp --dev-store` with a new identifier), never a
profile's: the bench quits the app at the end of the scenario and deletes exactly those stores' folders.
"""

from __future__ import annotations

import statistics
import time
import uuid

import host_probe as probe
import latency
import mcp_relay_scenarios as relay

# The hard-unload SPI the network-kept variant treats as missing (with it the whole hardUnload feature: WebContent
# processes then end through the release fallback, and the network process is never asked to end).
TERMINATE_NETWORK_SYMBOL = "-[WKWebsiteDataStore _terminateNetworkProcess]"
UNLOAD_VARIANTS = ("network-ended", "network-kept")
UNLOAD_SAMPLES_S = (2, 8, 30, 65)  # after the hard unload; the floor is judged at 8 s, the GPU process ends near 60 s
POLL_MS = 2000  # how often the wake scenario reads the processes' states while pages dwell
CLOCK_PROBES = 10


def session_entry(status: dict | None, session_id: str) -> dict:
    return next((entry for entry in (status or {}).get("sessions", []) if entry.get("claude_session_id") == session_id), {})


def web_content_processes(status: dict | None, session_id: str) -> list[dict]:
    browser = session_entry(status, session_id).get("browser") or {}
    return [process for process in browser.get("processes", []) if process.get("role") == "web-content"]


def networking_pids(status: dict | None) -> list[int]:
    return [process["pid"] for process in (status or {}).get("app", {}).get("shared_processes", [])
            if process.get("role") == "networking"]


class IdleScenarios:
    """Scenario methods for AppBench. The host class sets `trials`, `routes`, `dwell_s`, `variant`, `stores` and
    `persistent_sessions` and provides `helpers`, `pages`, `idle_ms`, `steps`, `errors`, `extras`, `last_status`,
    `pause`, `status`, `measure`, `step`, `start_session`, `open_page`, `call` and `call_response`."""

    # MARK: Dev stores

    def new_store(self) -> str:
        """A new identifier for a persistent store made for this run, deleted after the app quits (`delete_stores`)."""
        store = str(uuid.uuid4()).upper()
        self.stores.append(store)
        return store

    def use_store(self, helper, store: str) -> None:
        """Gives the helper's session, before its browser exists, the persistent store `store`."""
        answer = relay.dev_session_hook(helper.session, "--dev-store", store)
        if answer.get("store", "").upper() != store:
            raise SystemExit(f"bench_app: --dev-store was refused: {str(answer.get('error', answer))[:200]}")

    def delete_stores(self) -> None:
        """Quits the app (it holds every store it opened) and deletes the folders of this run's stores, and only those.
        Records how many were made and whether all are gone, never an identifier."""
        if not self.stores:
            return
        for helper in self.helpers:
            helper.stop()
        self.helpers = []
        quit_ok = probe.quit_app()
        if quit_ok:
            for store in self.stores:
                relay.delete_store(store)
        left = [store for store in self.stores if relay.store_folders(store)] if quit_ok else self.stores
        self.extras["storesMade"] = len(self.stores)
        self.extras["storesDeleted"] = not left
        if left:
            self.errors.append(f"{len(left)} dev store(s) of this run could not be deleted"
                               + ("" if quit_ok else ": the app did not quit"))
        self.stores = []

    def check_saved_logins(self, label: str) -> None:
        """Every session with a browser at step `label` must be on a persistent store (status `saved_logins`)."""
        step = next((step for step in self.steps if step["label"] == label), None)
        if step is None or not step["savedLogins"] or not all(value is True for value in step["savedLogins"]):
            self.errors.append(f"step {label}: not every browser is on a persistent store ({step and step['savedLogins']})")

    # MARK: Persistent-store rows

    def scenario_five_idle_persistent(self) -> None:
        """five_idle with its one session on a new persistent store."""
        self.persistent_sessions = True
        self.extras["stores"] = "persistent"
        self.use_store(self.helpers[0], self.new_store())
        self.scenario_five_idle()
        self.check_saved_logins("5tabs")

    def scenario_three_ctx_persistent(self) -> None:
        """three_ctx with each of its three sessions on a new persistent store of its own."""
        self.persistent_sessions = True
        self.extras["stores"] = "persistent"
        self.use_store(self.helpers[0], self.new_store())
        self.scenario_three_ctx()
        self.check_saved_logins("3ctx_x2")

    # MARK: Hosting rows

    def scenario_idle_windowless(self) -> None:
        self.idle_sessions(live=False)

    def scenario_idle_offscreen(self) -> None:
        self.idle_sessions(live=True)

    def idle_sessions(self, live: bool) -> None:
        """Five sessions of one page each, hidden (no window) or live (each page in its session's parked, alpha 0
        window, through `offstage-mcp --dev-hosting live`), then five_idle's untouched idle window."""
        sessions = [self.helpers[0]] + [self.start_session() for _ in range(len(self.pages) - 1)]
        switches = []
        for url, helper in zip(self.pages, sessions):
            self.open_page(helper, url, first=True)
            if live:
                answer = relay.dev_hosting(helper.session, "live")
                if "error" in answer:
                    self.errors.append(f"dev-hosting live: {str(answer['error'])[:200]}")
                switches += [{key: report.get(key) for key in ("method", "to", "visibility", "framesPerSecond", "elapsedMilliseconds")}
                             for report in answer.get("switches", [])]
                self.check_windows()
            self.pause(1000)
        pages = self.step("5pages")
        expected = "live" if live else "hidden"
        if pages["hosting"].count(expected) != len(sessions):
            self.errors.append(f"hosting {pages['hosting']}: expected {expected} for each of {len(sessions)} sessions")
        idle_start = self.measure("idle_start")
        self.pause(self.idle_ms)
        idle_end = self.measure("idle_end", cpu_before_status=True)
        self.extras.update(idleCpuSec=idle_end["cpuSec"] - idle_start["cpuSec"], idleSecs=self.idle_ms // 1000,
                           hostingMode=expected, hostingSwitches=switches, fivePagesKinds=pages["kinds"])

    # MARK: Unload floor

    def scenario_unload_floor(self) -> None:
        """Five corpus pages in one session on a new persistent store (as a profile's sessions are), then a hard unload
        (`offstage-mcp --dev-end-session`, as close will), sampled at UNLOAD_SAMPLES_S. A persistent store stays open
        after the unload, so the network process lives on unless the unload ends it: `network-ended` is the product's
        path, `network-kept` the same with the hard-unload SPI treated as missing (`--dev-spi-disable`)."""
        helper = self.helpers[0]
        self.use_store(helper, self.new_store())
        self.extras["variant"] = self.variant
        if self.variant == "network-kept":
            answer = relay.dev_spi_disable([TERMINATE_NETWORK_SYMBOL])
            if "error" in answer:
                raise SystemExit(f"bench_app: --dev-spi-disable was refused: {str(answer['error'])[:200]}")
            self.extras["spiUnusable"] = answer.get("unusable")
        for index, url in enumerate(self.pages):
            self.open_page(helper, url, first=index == 0)
            self.pause(1000)
        self.step("loaded")
        self.check_saved_logins("loaded")
        self.extras["networkingBefore"] = len(networking_pids(self.last_status))
        unloaded = time.monotonic()
        answer = relay.dev_session_hook(helper.session, "--dev-end-session")
        self.extras["unloadCallMs"] = int((time.monotonic() - unloaded) * 1000)
        if answer.get("ended") is not True:
            self.errors.append(f"--dev-end-session: {str(answer.get('error', answer))[:200]}")
        for seconds in UNLOAD_SAMPLES_S:
            remaining = unloaded + seconds - time.monotonic()
            if remaining > 0:
                self.pause(remaining * 1000)
            sample = self.measure(f"unload+{seconds}s")
            if seconds == 8:
                self.extras.update(floorMB8s=sample["fpMB"], webContentAt8s=sample["kinds"].get("WebContent", 0),
                                   networkingAt8s=sample["kinds"].get("Networking", 0))

    # MARK: Restore

    def scenario_restore(self) -> None:
        """Each corpus page loaded once on one new persistent store (the store's warm-up, kept as `initial`), then
        `trials` rounds over the five pages: a new session's view on the same store loads the page, then its first
        action (a read), then the session ends with a hard unload. The engine keeps a persistent store open after the
        unload, so each restore recreates the views, never the store. latency.summarize_restore says what each time
        covers; the navigate tool's settle wait is taken off the load and kept apart."""
        store = self.new_store()
        initial = [self.restore_trial(store, index, url, 0) for index, url in enumerate(self.pages)]
        trials = []
        for number in range(1, self.trials + 1):
            for offset in range(len(self.pages)):
                index = (offset + number - 1) % len(self.pages)
                trials.append(self.restore_trial(store, index, self.pages[index], number))
        self.extras["restore"] = {"trialsWanted": self.trials, "firstAction": "read", "initial": initial, "trials": trials}

    def restore_trial(self, store: str, index: int, url: str, number: int) -> dict:
        helper = self.start_session(store=store)
        trial = {"trial": number, "pageIndex": index, "page": url}
        trial["networkRunningBefore"] = bool(networking_pids(self.status()))
        started = time.monotonic()
        navigate_ms, response = self.call_response(helper, "navigate", {"url": url})
        navigate = latency.Reply(response)
        if navigate.is_error:
            trial["error"] = "navigate: " + (navigate.text[:200] if navigate.answered else "no reply")
        else:
            wait, capped, still_loading = latency.settle_wait(navigate.text)
            load_ms = None if wait is None else navigate_ms - wait
            trial.update(navigateMs=round(navigate_ms, 1), settleWaitMs=wait, settleCapped=capped, stillLoading=still_loading,
                         loadMs=None if load_ms is None else round(load_ms, 1))
            read_ms, response = self.call_response(helper, "read", {})
            trial["wallFirstActionMs"] = round((time.monotonic() - started) * 1000, 1)
            trial["readMs"] = round(read_ms, 1)
            trial["firstActionMs"] = None if load_ms is None else round(load_ms + read_ms, 1)
            read = latency.Reply(response)
            if read.is_error:
                trial["error"] = "read: " + (read.text[:200] if read.answered else "no reply")
        trial["savedLogins"] = session_entry(self.status(), helper.session).get("saved_logins")
        if trial["savedLogins"] is not True and "error" not in trial:
            trial["error"] = "the session's browser was not on the persistent store"
        ended = relay.dev_session_hook(helper.session, "--dev-end-session")
        if ended.get("ended") is not True and "error" not in trial:
            trial["error"] = f"--dev-end-session: {str(ended.get('error', ended))[:200]}"
        if "error" in trial:
            self.errors.append(f"restore trial {number} page {index}: {trial['error']}")
        helper.stop()
        self.helpers.remove(helper)
        self.pause(1000)
        return trial

    # MARK: Wake

    def scenario_wake(self) -> None:
        """One session per route and page (`routes` x the five pages), each pinned to its route
        (`offstage-mcp --dev-input-route`), with a button added to the page in the isolated world and a capture listener
        that keeps the page clock of the first pointer and key events. Pages dwell until each has read suspended without
        a break for `dwell_s` (a live page: left alone that long); then each ready page gets one click on that button, and
        the page's clock at its first pointer, mouse or click event, less the click call's start, is the trial's
        effectMs (pointerdownMs: the same for the first pointerdown). Repeats until every cell has `trials` valid
        trials (latency.wake_verdict) or runs out of attempts."""
        cells = [latency.WakeCell(route, index, url) for route in self.routes for index, url in enumerate(self.pages)]
        clock = None
        for position, cell in enumerate(cells):
            cell.helper = self.helpers[0] if position == 0 else self.start_session()
            self.setup_wake_cell(cell)
            if cell.dropped is None and clock is None:
                clock = self.clock_check(cell.helper)
            if cell.dropped is None:
                self.collect_effects(cell)
                cell.touch(time.monotonic())
            else:
                self.errors.append(f"wake {cell.key}: {cell.dropped}")
        self.step("loaded")
        started = time.monotonic()
        deadline = started + (latency.max_attempts(self.trials) + 2) * (self.dwell_s + 60) + 600
        trials: list[dict] = []
        while any(cell.is_pending(self.trials) for cell in cells):
            if time.monotonic() > deadline:
                self.errors.append("wake: the scenario's time ran out before every cell had its trials")
                break
            status = self.status()
            polled = time.monotonic()
            for cell in cells:
                if cell.is_pending(self.trials):
                    cell.tracker.observe(polled, [process["state"] for process in web_content_processes(status, cell.helper.session)])
            for cell in latency.ready_order(cells, polled, self.dwell_s, self.trials):
                trial = self.wake_trial(cell, len(trials) + 1)
                if trial is not None:
                    trials.append(trial)
            now = time.monotonic()
            for cell in cells:
                if cell.is_pending(self.trials) and cell.is_overdue(now, self.dwell_s):
                    cell.dropped = (f"not ready within {self.dwell_s + latency.WAKE_PATIENCE_SECONDS} s of its last touch "
                                    f"(states {cell.tracker.states})")
                    self.errors.append(f"wake {cell.key}: {cell.dropped}")
            self.pause(POLL_MS)
        self.extras["wake"] = {
            "dwellS": self.dwell_s, "routes": list(self.routes), "trialsWanted": self.trials, "pollMs": POLL_MS,
            "clock": clock, "elapsedS": int(time.monotonic() - started),
            "cells": [{"route": cell.route, "pageIndex": cell.page_index, "url": cell.url, "hosting": cell.hosting,
                       "target": cell.target_form, "valid": cell.valid, "attempts": cell.attempts, "dropped": cell.dropped,
                       "switch": cell.switch} for cell in cells],
            "trials": trials,
        }

    def setup_wake_cell(self, cell: latency.WakeCell) -> None:
        """Pins the route, loads the page, makes a live cell live, adds the target and clicks it once (the route's first
        use on the page, so a broken route or target drops the cell here rather than spoiling a trial)."""
        pin = relay.dev_input_route(cell.helper.session, cell.route)
        if "error" in pin:
            cell.dropped = f"the route pin was refused: {str(pin['error'])[:160]}"
            return
        _, response = self.call_response(cell.helper, "navigate", {"url": cell.url})
        if latency.Reply(response).is_error:
            cell.dropped = f"navigate failed: {latency.Reply(response).text[:160]}"
            return
        if cell.hosting == "live":
            answer = relay.dev_hosting(cell.helper.session, "live")
            if "error" in answer:
                cell.dropped = f"dev-hosting live: {str(answer['error'])[:160]}"
                return
            cell.switch = [{key: report.get(key) for key in ("method", "to", "visibility", "framesPerSecond")}
                           for report in answer.get("switches", [])]
            self.check_windows()
        if not self.prepare_wake_target(cell):
            cell.dropped = "the target could not be added to the page"
            return
        _, response = self.call_response(cell.helper, "click", cell.target)
        reply = latency.Reply(response)
        collected = self.collect_effects(cell)
        expected = latency.ROUTE_REPLY_NAMES[cell.route]
        if reply.is_error or latency.input_route(reply.facts) != expected or latency.effect_time(collected.get("first")) is None:
            cell.dropped = (f"the warm-up click did not land on route {expected} (route {latency.input_route(reply.facts)}, "
                            f"events {sorted((collected.get('first') or {}).keys())}): {reply.text[:120] if reply.is_error else ''}")

    def prepare_wake_target(self, cell: latency.WakeCell) -> bool:
        """Adds the button and the listener (again, if the page lost them) and finds the button's ref in a snapshot read;
        with no ref the click names the button by role and name, which costs a read per click."""
        _, response = self.call_response(cell.helper, "evaluate", {"script": latency.WAKE_INSTALL_SCRIPT})
        installed = latency.Reply(response)
        if installed.is_error or not isinstance(installed.json_body(), dict):
            return False
        _, response = self.call_response(cell.helper, "read", {"mode": "snapshot"})
        snapshot = latency.Reply(response)
        ref = None if snapshot.is_error else latency.target_ref(snapshot.body)
        cell.target = {"ref": ref} if ref else {"role": "button", "name": latency.WAKE_TARGET_NAME, "exact": True}
        cell.target_form = "ref" if ref else "role"
        return True

    def collect_effects(self, cell: latency.WakeCell) -> dict:
        """The page's first event times since the last collection, and resets them (one isolated-world evaluate)."""
        _, response = self.call_response(cell.helper, "evaluate", {"script": latency.WAKE_COLLECT_SCRIPT})
        reply = latency.Reply(response)
        value = None if reply.is_error else reply.json_body()
        return value if isinstance(value, dict) else {"missing": True, "error": reply.text[:200]}

    def clock_check(self, helper) -> dict:
        """The page clock (Date.now()) against this process's clock (time.time()), from evaluate round trips: both read
        the same system clock, so the offset should be within the trip; it is recorded, never subtracted."""
        offsets, trips = [], []
        for _ in range(CLOCK_PROBES):
            sent = time.time() * 1000
            _, response = self.call_response(helper, "evaluate", {"script": latency.CLOCK_SCRIPT})
            received = time.time() * 1000
            value = latency.Reply(response).json_body()
            if isinstance(value, (int, float)):
                offsets.append(value - (sent + received) / 2)
                trips.append(received - sent)
        if not offsets:
            return {"probes": 0}
        fastest = min(range(len(trips)), key=trips.__getitem__)
        return {"probes": len(offsets), "offsetMsAtFastestTrip": round(offsets[fastest], 2),
                "fastestTripMs": round(trips[fastest], 2), "offsetMsMedian": round(statistics.median(offsets), 2)}

    def wake_trial(self, cell: latency.WakeCell, number: int) -> dict | None:
        """One click on a ready cell. The processes' states are read again just before; a page woken since the poll
        (another cell's click on a process they share) runs no trial and waits for its next dwell."""
        status = self.status()
        now = time.monotonic()
        processes = web_content_processes(status, cell.helper.session)
        cell.tracker.observe(now, [process["state"] for process in processes])
        if not cell.is_ready(now, self.dwell_s):
            return None
        cell.attempts += 1
        trial = {"number": number, "route": cell.route, "pageIndex": cell.page_index, "hosting": cell.hosting,
                 "target": cell.target_form, "statesBefore": cell.tracker.states,
                 "suspendedForS": round(cell.tracker.suspended_for(now), 1), "idleForS": round(cell.idle_for(now), 1),
                 "webkitSuspendedS": [process.get("suspended_seconds") for process in processes]}
        started_wall = time.time()
        call_ms, response = self.call_response(cell.helper, "click", cell.target)
        reply = latency.Reply(response)
        trial.update(callMs=round(call_ms, 1), settledMs=latency.settled_ms(reply.text), routeUsed=latency.input_route(reply.facts))
        if reply.is_error:
            trial["clickError"] = reply.text[:300] if reply.answered else "no reply"
            self.errors.append(f"wake {cell.key} trial {number}: {trial['clickError'][:200]}")
        collected = self.collect_effects(cell)
        first = collected.get("first") or {}
        effect = latency.effect_time(first)
        pointerdown = latency.effect_time(first, ("pointerdown",))
        trial.update(effectMs=None if effect is None else round(effect - started_wall * 1000, 1),
                     pointerdownMs=None if pointerdown is None else round(pointerdown - started_wall * 1000, 1), events=sorted(first),
                     trusted=sorted({bool(entry.get("trusted")) for entry in first.values() if isinstance(entry, dict)}))
        valid, reason = latency.wake_verdict(trial, self.dwell_s)
        trial["valid"] = valid
        if reason:
            trial["reason"] = reason
        if valid:
            cell.valid += 1
        if reply.is_error or collected.get("missing") or collected.get("target") is False:
            # The page is awake anyway: put the target back and find its ref again.
            if self.prepare_wake_target(cell):
                self.collect_effects(cell)
            else:
                cell.dropped = "the target could not be added again after a failed trial"
                self.errors.append(f"wake {cell.key}: {cell.dropped}")
        cell.touch(time.monotonic())
        return trial
