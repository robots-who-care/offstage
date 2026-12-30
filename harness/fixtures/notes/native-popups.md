# Native popups in hidden sessions (ofs-vhe.24, for native-ui-surfaces-hidden)

A click on a `<select>` in a hidden view showed WebKit's native popup menu on the user's real screen, at about (6,831), 206x114, even though the web view's window was offscreen (`select-change.md`, "Native popup menus"). This note records where WebKit opens its native pickers, the suppression now in the product, its fallback, and what the fixture suite measured.

Product code: `Sources/WebKitEngine/NativePopupSuppression.swift` (entry point and page guard), `Sources/SPIGuard/PopupMenuGate.swift`, `Sources/SPIGuard/PopoverGate.swift`. The fixture driver compiles these three files unchanged (`build-driver.zsh`).

## Where WebKit opens a native picker

Read from WebKit tag `WebKit-7625.1.29.11.27` (the system WebKit is 22625.1.29.11.28, macOS 27.0.1).

| Picker | Web process trigger | App-process (UI) path |
|---|---|---|
| `<select>` menu | Trusted events only (`menuListDefaultEventHandler` returns early for untrusted ones): left `mousedown`; `keydown` Up or Down (`popsMenuByArrowKeys` is true on macOS); `keypress` Space. Enter does not open it on macOS. `select.showPicker()` does not exist in this build. | `WebPopupMenuProxyMac::showPopupMenu` calls `PAL::popUpMenu`, which sends `popUpMenu:atLocation:width:forView:withSelectedItem:withFont:withFlags:withOptions:` to `[menu _menuImpl]` (an `NSContextMenuImpl`, inheriting the method from `NSCocoaMenuImpl`). AppKit keeps menus on a screen, which is why an offscreen or absent window still puts the menu at the lower left. |
| date, time | `DOMActivate` from a click (needs a user gesture); a Space key event in any date field, keyup included (`DateTimeEditElement::defaultEventHandler`); `input.showPicker()` | `WebDateTimePickerMac`: a borderless window placed at the field's screen rect and attached with `addChildWindow:` to the web view's window |
| color | `DOMActivate` from a click, Enter, or Space (keyup simulates a click); `input.showPicker()` | `WKPopoverColorWell`, an invisible color well added to the window's content view (or to nothing, when the web view has no window), then `-[NSPopover showRelativeToRect:ofView:preferredEdge:]` |
| datalist | click on a focused field, click on the indicator, `showPicker()`, and **any text change** in a focused field (`TextChanged` needs no gesture) | `WebDataListSuggestionsDropdownMac`: a window sized from the intersection of the field and the window's screen, attached with `addChildWindow:` |

Why the earlier `NSPopUpButtonCell` swizzle did not help: `attachPopUpWithFrame:inView:` only prepares the cell. The menu is displayed by the menu implementation call above, which the trap never covered.

## The suppression

`NativePopupSuppression.install(on: webView)`, called before the web view's first load, installs everything:

1. **Page guard** (public API). A document-start `WKUserScript` in its own content world (`offstage-popup-guard`), all frames. Capture listeners on the window, registered before any page script, cancel the default action of:
   - a trusted left `mousedown` on a menu-style select, which then focuses the select itself, as the click would have;
   - trusted `keydown`, `keypress` and `keyup` of ArrowUp, ArrowDown or Space on a menu-style select, and of Space in a date-type input;
   - `DOMActivate` on date, time, datetime-local, month, week and color inputs;
   - `click` on an input with a datalist.

   WebKit then never asks the app for the picker. Listboxes (`size` > 1, `multiple`) and `appearance: base-select` selects are left alone. Choosing an option stays as in `select-change.md`: SPI `selectMenuItem`, then `input` and `change` dispatched from an isolated world.
2. **App-side gates**, for routes the page guard cannot see: a select in a closed shadow root, `showPicker()` called by page script, text typed into a datalist field.
   - `SPIGuard.PopupMenuGate` (private API, feature `popups.menu-gate`) replaces the menu implementation method. For an anchor view inside, or in the same window as, a hidden session's web view, it returns at once. WebKit then reports the unchanged selection, and the page sees no change event. Every other menu passes through.
   - `SPIGuard.PopoverGate` replaces the public `showRelativeToRect:ofView:preferredEdge:`. A popover anchored in a hidden session's window, or to an `NSColorWell` in no window, is not shown, and its delegate is told it closed, so WebKit ends the color picker (`:open` goes false).
   - `NativePopupSuppression.HostWindow`, an `NSWindow` subclass for live hosting, refuses child windows while it hosts a hidden session. That covers the date picker and datalist suggestions. A windowless web view needs nothing: WebKit has no window to attach them to.
3. `setRevealed(_:for:)` lets pickers through for a session the user is looking at. It turns the page guard off only in the main frame's current document.

**Fallback when `popups.menu-gate` is unavailable:** `NSMenu.didBeginTrackingNotification` → `cancelTrackingWithoutAnimation()` for a menu with automatic enabling off while a hidden web view has WebKit's plain anchor subview (`plainSubviews` was 0 in every case without a menu). **Measured as not sufficient, see below.**

## Measurements

Suite results:

- `harness/results/fixtures/20261217T211041.json`: offscreen-noocclusion, 69/69, `selftest.zsh` exit 0.
- `harness/results/fixtures/20261217T211243.json`: windowless, 65/69. The 4 failures are the known windowless differences in the README: `animation-css-js`, `permission-geolocation`, `audio-playback`, `reveal-counter-idle`.

Every `popup-*` case passes in both modes. Each case was first run alone, one per process, before the batched suite.

| Case | Route | Stopped by | Measured |
|---|---|---|---|
| `popup-select-click`, `-click-name` | SPI click by location, by node id | page guard | blocked 1, menu unchanged, select focused, no gate call |
| `popup-select-arrowdown`, `-arrowup`, `-space` | script focus, SPI key press | page guard | blocked ≥1, no keypress, value unchanged |
| `popup-select-enter` | SPI key Enter | nothing needed | blocked 0, no menu |
| `popup-listbox-click` | SPI click on a `size=3` select | nothing needed (in-page list) | Blue selected, trusted change |
| `popup-select-gate-only-click` | SPI click, page guard off | PopupMenuGate | gate swallowed 1, both modes |
| `popup-select-closed-shadow` | SPI click on a select in a closed shadow root | PopupMenuGate | gate swallowed 1, both modes |
| `popup-select-showpicker` | page `select.showPicker()` | n/a | `unsupported` in this WebKit |
| `popup-date-click`, `-space`, `popup-time-click` | click; focus + Space | page guard | `:open` false. Before Space was cancelled on keyup too, date-space left `:open` true. |
| `popup-color-click`, `-enter`, `-space` | click; Enter; Space | page guard | blocked 1, `:open` false |
| `popup-datalist-click` | click | page guard | blocked 1, `:open` false |
| `popup-datalist-fill` | SPI text input | HostWindow (offscreen); no window (windowless) | 1 child window refused. Without HostWindow, a 10x10 window was listed at CG (0,1440): just below the 2560x1440 main display's bottom-left corner, so on screen for any display arranged below it. |
| `popup-datalist-showpicker`, `popup-date-showpicker` | page `showPicker()` | HostWindow / no window | 1 child window refused. Without HostWindow, the date picker was attached offscreen beside the host (139x148 at -29988,30898). |
| `popup-color-showpicker` | page `color.showPicker()` | PopoverGate | 1 popover swallowed, `:open` false, both modes. Before PopoverGate, the safety net aborted this case (exit 5) at `NSPopover` willShow. |

Every case report now carries `native.popupGuard`:

- `menuRoute`;
- `pageGuard.{enabled, blocked}`;
- `appSideSuppressed`, `popoversSuppressed`, `childWindowsRefused`;
- `safetyNetMenus`;
- `onScreenWindows`: every window of ours the window server lists, visible or not.

In both suite runs, no case listed any window of ours over either online display. The windows listed are the host windows near (-30000, 30840).

### The public fallback is not enough

One run, `FIXTURE_DISABLE_MENU_GATE=1 ... --only popup-select-gate-only-click`:

- the product's tracking cancellation fired (count 1);
- the page saw no change;
- but a 206x114 menu window was still listed on screen at CG (6,1315), the main display's lower left, 300 ms later.

The displays were asleep (`CGGetActiveDisplayList` returned 0 of 2 online displays), so nothing was seen. On an awake display, this would have been a sighting. It is counted as one, and on-screen testing of the fallback stopped there.

Consequence: without `popups.menu-gate`, only the page guard protects selects. A select in a closed shadow root, or a future `select.showPicker()`, could then show a menu. Done (ofs-b29): a missing gate is a capability error. `WebKitEngine.PickerRefusal` refuses a click or key press that targets a `<select>` menu in a hidden session with `capabilityUnavailable`, `--capabilities` and the menubar icon already show `popups.menu-gate` unavailable, and the tracking cancellation stays only as a counted safety net. The driver's net now aborts at the first menu sighting even under `FIXTURE_DISABLE_MENU_GATE=1`.

## Safety net (harness)

`driver/PopupSafetyNet.swift`, installed before any view exists. The product suppression is installed first; the net is the backstop:

- a menu that begins tracking is cancelled at once, and the run exits 5;
- a popover about to show is closed, and the run exits 5;
- a visible shared color panel is ordered out, and the run exits 5.

The 10 ms window-server poll also exits 5. It now counts windows over any online display, because spike 1's check uses active displays only and is blind while the displays sleep. `selftest.zsh` passes exit 5 through.

Sightings in this task: no window of ours was observed over a display. There was one would-be sighting, the fallback run above, while the displays slept. One case aborted at popover willShow, before the popover was shown. Whether the displays were awake during the earlier runs is not known. Those runs rest on the safety net, which never fired, and on the gate counters.

## Limits and follow-ups

- Hidden-but-open state: after a datalist fill or a page `showPicker()`, the suggestions or date picker is logically open (`:open` true) but never attached. A page can observe that. Keys sent to a field whose suggestion list is open (Enter, ArrowUp, ArrowDown) go to the unattached list; that was not measured.
- `setRevealed` switches the page guard in the main frame's current document at once; while a view is revealed, a document-start script in the guard's world keeps the guard off in every later document and frame, and the reveal (ofs-ml8.3) switches frames already loaded through the reader's frame enumeration (best effort; docs/architecture.md, "Reveal and hide").
- Not covered by measurement here:
  - context menus: no tool sends a right click;
  - form validation bubbles: an `NSPopover` anchored to the web view, which `PopoverGate` would claim, but no case was run;
  - `<input type=file>`: the UI delegate answers it.
- Since measured in the Swift tests (ofs-5uz.15, `Tests/WebKitEngineTests/NativeSurfaceTests.swift`, docs/architecture.md "Native UI surfaces"): a validation bubble is not asked for by a windowless view and is swallowed by `PopoverGate` for a live one; file inputs are cancelled by the UI delegate; a color `showPicker()` used to leave the shared `NSColorPanel` in the process (never ordered in) before `PopoverGate` swallowed the popover, so `PickerRequestGate` now refuses a hidden session's color picker before WebKit builds it. Every picker the layers stop is reported to the agent.
- Fixed (ofs-bls): the driver used to hang on page loads after 63 cases in one process. Cause: closing an ordered-in host window runs the window close animation, which keeps the window server's window listed (800x600 near -30000, marked on screen) after the NSWindow is deallocated; a standalone NSWindow with an empty view leaks the same way, and `animationBehavior = .none` stops it. The driver sets that, audits leftover host windows after every case (exit 6 on a leak) and `selftest.zsh` runs all cases in one process (`FIXTURE_BATCH=N` still splits).
- The web view factory (ofs-faf.12) must call `install(on:)` for every web view, popups from `createWebViewWith` included. It must also host live sessions in `NativePopupSuppression.HostWindow`.
