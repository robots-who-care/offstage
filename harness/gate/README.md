# Input-and-invisibility gate

The gate answers one question, quickly and repeatably: **can a web view the user cannot see still take trusted input, without stealing focus or putting a window on screen?** It is grown from spike 1 (which stays untouched in the development repository as the historical record). It is the post-macOS-update check: the design rests on private WebKit and AppKit SPI, so every OS update can break it.

## Run it

The gate has two targets. `--target app` drives **the product**: the shipped engine, input router and SPI input driver (with `--with-nsevent`, also the NSEvent input driver) inside the signed app. The default binary target drives **spike 1's own drivers** in a bare process: it is the regression check for the hosting modes and routes the product does not use.

```zsh
# The product, inside the signed app (ofs-vhe.21). Hold the app lock: the run restarts the app and stops it after.
scripts/swiftpm.zsh build && SKIP_BUILD=1 lockf -t 1800 build/offstage-app.lock scripts/bundle.zsh dev
lockf -t 1800 build/offstage-app.lock harness/gate.zsh --target app --quick        # about 30 s, budget 300 s
lockf -t 1800 build/offstage-app.lock harness/gate.zsh --target app --repeat 10    # about 280 s, fails on flaky cells
lockf -t 1800 build/offstage-app.lock harness/gate.zsh --target app --quick --with-nsevent  # adds the NSEvent route cells, about 52 s
OFFSTAGE_SPI_DISABLE=_performInteraction: lockf -t 1800 build/offstage-app.lock harness/gate.zsh --target app --quick  # red proof

# The binary target: spike 1's drivers in a bare process.
harness/gate.zsh --quick           # 1 rep, about 80 s, hard budget 300 s (build included)
harness/gate.zsh --repeat 10       # N reps, no time limit, fails on flaky cells
OFFSTAGE_SPI_DISABLE=_performInteraction: harness/gate.zsh --quick   # prove the gate can go red
```

`--bundle` is the old name for `--target app` and still works.

### Inside the signed app (`--target app`)

How it gets in: `build.zsh --dylib` builds the gate's sources (all but `main.swift`) into a dylib, `gate.zsh` signs it with the app's Apple Development identity and checks the team matches, restarts the app through launchd, and sends it `dev-gate-run=<json>` with `offstage-mcp --dev-gate`. The app (`Sources/Offstage/DevGateHook.swift`) answers only when `DevHooks` says it is Apple Development signed, then checks the dylib (absolute path, regular file, owned by the user, not group or world writable, signed by the app's own team) and loads it (`SPIGuard/DevGateLoader.swift`). It calls the dylib's `offstage_gate_run_with_product` with a **product link**: a block that takes one JSON request and answers with one JSON reply, on the main thread (`Sources/Offstage/DevGateProduct.swift`). (ofs-5uz.1's injection link, under `offstage_gate_run_with_links`, ran the gate's own nsevent cells in the app; ofs-5uz.3 removed it with them, and a dylib with only that entry point is refused as stale.) Inside the app only product cells run (`--product`); the gate's own drivers run in the binary target. `GateMatrix` then runs on the app's main thread; the results file gets a `host` block (pid, executable path, `XPC_SERVICE_NAME`) and the run's `bundle` block (launchd pid, signing facts, `bundle_same_process_at_end`).

**What the product link reaches.** One `WebKitEngine` made for the run (as the app makes the tools' engine), so nothing it changes reaches the rest of the app:

- sessions and tabs from `WebKitEngine` (ephemeral, `WebViewFactory` views, hosted `hidden` or `live` by `TabHost`), and pages loaded by the product's `navigate`. The fixture is served for the run by an in-process loopback server (`Sources/LoopbackFixtureServer.swift`, `127.0.0.1`, a free port), since the product loads pages only by URL;
- targets from the product's own read: the `snapshot` refs, looked up by accessible name. No page-script coordinates;
- every input through `WebKitEngine.perform`: the actionability checks, then the input router pinned to the SPI route for this engine (`pinInputRoute(.spi)`: no script fallback, so a gap fails the step), then the production `SPIInputDriver`. A `production-nsevent` cell opens with `route: "nsevent"`: its session is pinned to the NSEvent route with `_performInteraction:` treated as missing (`pinInputRoute(.nsevent, treatingAsMissing:for:)`), so its input is the production `NSEventInputDriver`;
- the dialog path (`openDialogs`, `answerDialog`, `takePageNotices`), the session diagnostics (the WebContent process state, for dwell), the hosting mode (`host`, for the NSEvent dwell cell), `evaluate` in the page world (the page probe below) and `unload`;
- three `@_spi(Check)` reads for the checks: the route pin, a tab's window (none when hidden), and the file choosers a tab refused.

**What the gate still does itself in a product cell**: it reads the fixture's own event log (`window.__spike.report()`, through the product's `evaluate`), audits windows (`CGWindowListCopyWindowInfo` and the `WindowSampler`, unchanged) and watches focus. It sends no input and makes no private call: `SPIGate` records every name asked of it, and each product trial reports `gateSPIUsed`, which must be empty or the cell fails. Each result file lists the gate's own SPI steps in `gate_own_spi_steps`: none for `--target app` (with or without `--with-nsevent`), every step for the binary target; `nsevent_driver` says who sent the nsevent cells' input (`production: NSEventInputDriver ...` in the app, spike 1's `NSEventDriver` in the binary).

- `--with-nsevent` adds the product's NSEvent route (ofs-5uz.3): `live/production-nsevent` and `live/production-nsevent/dwell` (loaded and dwelled hidden until the page suspends, then moved to live hosting by the product's own `setHostingMode`, then the input). Live only: the route needs the live host window, and a hidden tab is a route gap. Each cell records `injectionSpans` and `injectionRefusals`, the product's injection-scope counts over the cell (`InjectionScope.spanCounts`, read through the facts), and the run's `product_facts.injectionScope` (`activeAppOverride` in results before ofs-4uw) keeps the injection scope's facts: the scope, the span counts and the revealed sessions. The product installs no active-app override (ofs-5uz.27), so the facts no longer say where one is installed or how often AppKit asked it (`installedOn`, `notInstalledReason`, `answeredYes`, `answeredOriginal`, `feature` and the run's `activeAppOverrideBeforeCells` are gone; results before then keep them). `product_facts` are the first pass's, asked after its cells: in a `--with-nsevent` run that is the SPI pass, so its span counts (the app's since launch) read 0; each NSEvent cell's own counts are in its raw file and judged by its check. The cells need no override and judge none: their activation evidence is the per-cell focus checks and the app counters below.
- A bad request returns an error instead of ending the app. A pass that hangs is ended by stopping the app, and the next pass restarts it.
- Results go to `<ts>-<mode>-bundle.json` and `latest-bundle.json`, with `input_driver: "production"`, `production_driver_cells`, and `product_facts`: the router pin, the interaction features as the run's engine sees them, the menu gate and its route, the injection scope's facts (`injectionScope`; results before ofs-4uw carry the same facts under `activeAppOverride`, and the gate reads either; the bundle has no schema version field), the app's main menu items (`mainMenuItems`: 0, which the Meta chord step rests on), and any disable list.
- **App counters (ofs-5uz.1).** The run holds an `.agentAction` scope in the app's counters from start to finish, so the app's 10 ms active sampler runs throughout. `gate.zsh` reads `offstage-mcp status --json` before the first pass and after the last (raw `status-before.json`, `status-after.json`) and keeps `app.counters` and the pid in `app_counters`. The run goes red when `activations`, `deactivations`, `active_outside_injection` or `own_windows_on_display` rose, when a reading is missing, or when the app restarted in between (`app_counter_failures`). `frontmost_changes` is printed, not judged: the person may switch apps during a run, and each cell's frontmost check already judges Offstage.
- **Sound requests (ofs-285.15).** Both targets: after the run `gate.zsh` reads the system sound server's log since the run started (`harness/lib/python/sound_requests.py`, raw `sound-requests.json`, `sound_requests` in the results) and goes red on any request from an Offstage process (a name starting with "offstage", or the app's launchd pid or a gate pass's pid), naming its time, pid, name and actionID (`sound_request_failures`). The summary prints `sound-server requests from Offstage processes over the run: 0` after the app counters. `OFFSTAGE_TEST_SILENT_SOUND=1 harness/gate.zsh --target app --quick` makes the app play a system sound of all-zero samples before the first pass (`offstage-mcp --dev-silent-sound`, dev-signed apps only), one request nobody hears, so the run must go red on it. If the server's log holds no request from an Offstage process after the hook played, the run is red with a line saying it does not show the invariant failing (`silent_sound` in the results keeps the app's answer).
- **Red proof.** `OFFSTAGE_SPI_DISABLE` is not set on the app: launchd starts it with its own environment, and the user's configuration is never touched. `gate.zsh --target app` sends the list in the request instead (`spiDisable`). The run's engine treats those symbols as missing in its own capability record (`WebKitEngine.treatAsMissing`), and the process-wide registry is left alone. With `_performInteraction:` every step fails in the product's own words, for example `click: capability unavailable: no input route can click here, so nothing was sent (spi: input.interaction.click is unavailable)`. The next run without it is green again: nothing persists.

Exit codes: `0` green; `1` red (a failing or flaky cell, a focus steal, a visible window, or the quick budget exceeded); `2` usage error or not implemented.

## What it checks

Each **cell** is one hosting mode x one input route (x "after a dwell"). Cell ids read `mode/route` or `mode/route/dwell`; both targets print the same table through the same summarizer.

### The product cells (`--target app`)

| Pass | Cells |
|---|---|
| production-spi | `hidden`, `live` x `production-spi` |
| dwell-production-spi | `hidden/production-spi/dwell` |
| production-nsevent (`--with-nsevent`) | `live/production-nsevent` |
| dwell-production-nsevent (`--with-nsevent`) | `live/production-nsevent/dwell` |

The rows are the product's hosting modes for hidden sessions (`HostingMode`). `hidden` is the default: no window, WebKit's `.suspend` policy. `live` is a borderless window parked at (-30000, -30000), alpha 0, click-through, ordered back, with occlusion detection off. A live page reads itself visible and never suspends, so the SPI dwell cell is `hidden`, and the NSEvent dwell cell dwells hidden and goes live just before its input.

How they map to spike 1's modes, which the binary target keeps:

| Binary target (spike 1) | Product |
|---|---|
| `windowless` | `hidden` |
| `offscreen-noocclusion` | `live` |
| `offscreen` (occlusion on), and its dwell cell | none: the product never hosts a page in a window with occlusion on. Binary target only. |
| `nsevent-key` route (with `makeKey` and the gate's app-global override on its own NSApplication subclass) | `production-nsevent` (`--with-nsevent`): the product's `NSEventInputDriver` behind its router, live hosting only, no `makeKey`, no override |
| `spi` route | `production-spi`: the product's `SPIInputDriver` behind its router, not the gate's copy |

Every step goes through the product and passes on the product's policies (docs/architecture.md, "Page policies", "Text entry"), and only when its action ran on the cell's production route (SPI, or NSEvent) with nothing failed first:

| Step | Product action | Passes when |
|---|---|---|
| click | `click` at the button's ref (point route) | the page logged a trusted click on it |
| type | `fill` "Hi!" at the field's ref (focus then type is a fill) | the field holds `Hi!` and has focus |
| popup | `click` the `window.open` button | the page opened it and it became one tab of the session, hosted as the session is: no window when hidden, the product's own `NativePopupSuppression.HostWindow` when live (the product says so, `productHostWindow`) |
| file chooser | `click` the file input | the product refused it at once and counted it (`refusedFileChoosers` +1); no file reached the page |
| hover | `hover` at the hover target's ref | the page's `:hover` matched |
| one-time code | one `fill` "123456" at the first box | text entry typed it per key into a group of 6 boxes and verified it; the page shows `123456` |
| select | `select` "Bravo" at the select's ref | the select shows Bravo. The product picks the option by node id and announces `input`/`change`; it never clicks the select, so no menu opens (the menu gate is installed for the whole app) |
| confirm | `click` the `confirm()` button | the action came back with the confirm held, the gate answered it OK through `answerDialog`, and the page got `true` |
| alert | `click` the `alert()` button | the product accepted it at once (not held; an `acceptedAlert` notice) and the page went on |

Targets are looked up in the read by accessible name, or for the hover target (a plain `div`, whose role takes no name from its content) by its own text: the read shows it as `generic [ref=N]: SpikeHoverTarget`. The alert button is used only by the product cells.

A `production-nsevent` cell runs the same steps on the NSEvent route, with these differences (docs/architecture.md, "NSEvent input route"):

| Step | Passes when |
|---|---|
| type | as above, and text entry typed it per key (`per-key`, verified) and every `keydown` was trusted |
| press (added) | `press` `Backspace` at the field's ref: the field holds `Hi` and the page saw a trusted `Backspace` keydown |
| chord (added) | `press` `Shift+ArrowLeft` at the field's ref: the selection starts at 1 and the page saw a trusted `ArrowLeft` keydown |
| meta (added) | `press` `Meta+ArrowRight` at the field's ref: WebKit's key bindings moved the caret to the end (2), the field still holds `Hi`, and the page saw a trusted `ArrowRight` keydown with `metaKey` |
| metaUnbound (added) | `press` `Meta+k` at the field's ref, a chord nothing is bound to, which WebKit hands back to AppKit: the field still holds `Hi` with the caret at 2, no `beforeinput` or `input`, and the page saw a trusted `k` keydown with `metaKey`. The app has no main menu (`product_facts.mainMenuItems` 0) and no key window, so nothing in it acts on the key; the app counters below show it stayed inactive |
| hover | a route gap: the product refused it before sending anything (`capabilityUnavailable(noInputRoute)`, naming the NSEvent route's reason), `:hover` did not match and no pointer or mouse event reached the target |
| select | a route gap, likewise: the select still shows Alpha and nothing reached it (no menu: the window audit) |
| scroll (added, last) | `scroll` down at the click button's ref: the page saw a trusted `wheel` event |
| every step | the product's injection scope opened at least one span over the cell and refused none |

### The binary target's cells (spike 1's drivers)

| Pass | Cells |
|---|---|
| spi | `windowless`, `offscreen`, `offscreen-noocclusion` x `spi` (`_performInteraction:`), policy `none` |
| nsevent | `offscreen`, `offscreen-noocclusion` x `nsevent-key` (synthesized `NSEvent`s, `_isActiveApp` override: the gate binary's own, app-global on its NSApplication subclass, not the product's, which has none), policy `none` |
| dwell-spi | `windowless/spi/dwell`, `offscreen/spi/dwell`, policy `suspend` |
| dwell-nsevent | `offscreen/nsevent-key/dwell`, policy `suspend` |

`nsevent-key` needs a window, so it has no `windowless` cell. Occlusion-off windows never suspend, so they have no dwell cell.

Every cell runs the base fixture steps and the extended steps (one-time-code boxes, `<select>`, `confirm()`, click by node identifier). A cell passes only when **the page or a delegate saw the effect**:

- both routes: trusted click, focus then type (`Hi!` in the text field), popup granted, file chooser granted, hover, a six-digit code typed key by key, `confirm()` reaching the delegate;
- `spi` also: select option, click by node identifier;
- `nsevent-key` also: trusted per-key events (`keydown` is trusted) and the pasted code. Select is not attempted on this route (a click would open a native menu).

These are spike 1's pass criteria, kept as they were: they ask whether the route reaches the page, not what the product does with a chooser or a dialog.

### Every cell, both targets

Plus, for every cell: **0 focus steals** (the app never became active or resigned active, the frontmost app never changed to it) and **0 visible windows** (none of ours on a display with non-zero alpha). A resign counts since ofs-5uz.1: the app never becomes active, so AppKit announcing a resign would mean it was active after all.

**Dwell cells** hold the page hidden and untouched, polling the WebContent process state every 250 ms, and stop as soon as it reads `suspended` (cap 120 s). They pass on the recorded `processAfterDwell.state == "suspended"`, never on elapsed time; hitting the cap fails the cell. Input is then sent to the suspended page. In the product cell the state comes from the product's session diagnostics and the first input is the product's click, with no script call in between.

## Flags and environment

| | |
|---|---|
| `--quick` | One rep; fails if the run (including a stale-binary rebuild) passes 300 s. |
| `--repeat N` | N reps of the same matrix. A cell is **flaky** when its pass/fail differs between reps; any flaky cell exits 1. |
| `--target app` (`--bundle`) | The product cells inside the signed app; see above. |
| `--with-nsevent` | With `--target app`: also the product's NSEvent route cells (`production-nsevent`, ofs-5uz.3). |
| `OFFSTAGE_SPI_DISABLE=a,b` | Binary target: every SPI call goes through `Sources/SPIGate.swift`, which checks this variable, then `respondsToSelector:` / `NSClassFromString`. `--target app`: sent in the request, and the run's own engine treats the symbols as missing (`treatAsMissing`); the app's environment and its process-wide registry are not changed. A listed selector (or class) behaves as unavailable. An entry matches exactly, or up to the next colon: `_performInteraction:` covers `_performInteraction:completionHandler:`. Cells that need it FAIL; nothing falls back to another route inside a cell. |

## Window audit (ofs-faf.23)

Every trial samples the process's windows every 100 ms (`WindowSampler`). On the first window that a user could see (on a display, alpha above 0, below the status-bar level) it records, before taking every such window off screen at once: the step that was running and the time, each server window (number, bounds, alpha, layer) with the AppKit window behind it (class, title, frame, whether it is the host window), the display it overlaps (id, index, bounds), the displays then, and the display, sleep and wake events seen during the trial (`displayEventsDuringTrial`: screen-parameter changes, display sleep and wake, system wake, CoreGraphics reconfiguration). The run then stops: no cell goes on while a window is visible. `summarize.py` turns it into one line: window number and class, frame, display, step, and whether a display event explains it. A visible window is always red, whatever the explanation.

## Reading the results

Each run writes `harness/results/gate/<timestamp>-<quick|repeat>.json` and copies it to `harness/results/gate/latest.json`; `--target app` writes `<timestamp>-<quick|repeat>-bundle.json` and `latest-bundle.json`. The raw per-process output (every step the page saw, and in product cells the product's reply to each action) is in `build/harness/gate/raw/<timestamp>-<mode>[-bundle]/`, named in `raw_dir`. `latest-bundle.json` is the last app run, whatever its verdict.

**Experiments.** `harness/results/gate/experiments/` keeps the results of runs made with a temporary gate change, which the gate never writes there itself, each with a `trials.json` extract that names the change. `20261225T142614Z-acceptsfirstmouse/`: one `--target app --quick --with-nsevent` run, not confirmed, with the gate's fixture web view answering `acceptsFirstMouse(for:)` with true and no effective override; every nsevent check passed except hover, with the window never key and the app never active. A lead for ofs-5uz.3; in the product the click lands without it (the product's host window can never become key, and WebKit's own first-mouse answer is enough), so the product has no such subclass.

Header fields: `git_sha` (the commit, or `uncommitted-<hash of the sources>` if the harness paths differ from HEAD; for `--target app` the hash also covers `Sources/` and `Package.swift`), `macos_build` (`sw_vers -buildVersion`), `webkit_version` (WebKit framework `CFBundleVersion`), `timestamp`, `mode`, `reps`, `elapsed_seconds`, `spi_disable`, `target`, `input_driver` (`production` or `gate`), `gate_own_spi_steps`.

Verdict fields: `ok`, `focus_steals`, `visible_windows`, `failing_cells`, `flaky_cells`, `errored_cells`, `skipped_cells`, `production_driver_cells`, `product_facts`, and `cells`, which maps each cell id to `passes`/`reps`, `flaky`, per-rep `statuses` (`pass`, `fail`, `error`, `skipped`), the distinct `failures`, the dwell seconds actually needed, and the `driver` that sent the input.

The summarizer (`summarize.py`) is strict: errored, skipped and missing trials (a crashed or killed process) count as failures and are listed separately, never dropped.

If a **focus steal** shows up, the failure text names the frontmost app before and after. Check whether another app, or another hidden-web-view test running at the same time, became frontmost before blaming the gate. The gate never posts system events.

## When it goes red after a macOS update

1. Re-run once (`--quick`) to rule out a one-off. Then run `--repeat 3` to separate a broken route from a flaky one.
2. Read `failures` per cell. "SPI ... missing" means the selector is gone or renamed; in a product cell the product's own error names the gap ("no input route can click here ... input.interaction.click is unavailable"). The other checks name what the page did not see. Run both targets: when the binary target is green and the app target red, the break is in the product's path, not in WebKit.
3. **File a P0 bug** with `macos_build`, `webkit_version`, the failing cell ids and the results file.
4. **Hold Homebrew releases** until the gate is green on the new build. Do not ship a build whose gate is red.
5. If only one route is red, the other still works and is the fallback (SPI interaction and `NSEvent` use different SPI, so they rarely break together); the fix is to update the SPI header in `harness/lib/spi/OffstageSPI.h` (later the app's SPI module) against the new WebKit headers.

## Layout

- `gate.zsh` (in `harness/`): matrix, watchdog, metadata, summary.
- `Sources/`: Swift sources, copied from spike 1 and evolved here. `SPIGate.swift` is the one guarded wrapper for the gate's own SPI. `ProductTrialRunner.swift`, `ProductLink.swift` and `LoopbackFixtureServer.swift` are the product cells: the steps, the JSON link to `Sources/Offstage/DevGateProduct.swift`, and the fixture's loopback server.
- `OffstageGateSPI.h`: bridging header; it imports `harness/lib/spi/OffstageSPI.h` (read-only) and is where gate-local SPI declarations go.
- `fixture/input.html`: the fixture page.
- `build.zsh`: builds to `build/harness/gate/`, only when stale; `--dylib` builds the in-app form.
- `Sources/GateMatrix.swift`, `GateOptions.swift`: the matrix and flags both entry points share; `main.swift` is the standalone binary, `BundleEntry.swift` the in-app entry.
- `bundle-host.zsh`: what `gate.zsh --target app` does around the app (sign, restart, prove it is the launchd process, send with any `spiDisable`, poll).
- `summarize.py`: the strict summarizer; `test_summarize.py` its checks (`python3 -I harness/gate/test_summarize.py`).
- `harness/lib/common.zsh`: shared `git_sha`, `macos_build` and `webkit_version` helpers.
