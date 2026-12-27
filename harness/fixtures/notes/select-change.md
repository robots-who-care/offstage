# select-option: the page sees no change event (ofs-vhe.23)

Evidence: `harness/results/fixtures/select-explore-20261217.json` (scratch matrix, git sha `uncommitted-*`, macOS 27.0.1, offscreen-noocclusion, `.suspend`), and the passing suite results `harness/results/fixtures/20261217T171052.json` (48/48). Page: `pages/select.html` (a dependent dropdown that only reacts to `change`).

## Recommendation for tool-fill

Default route, safe everywhere (offscreen-noocclusion and windowless):

1. Pick the option with SPI `selectMenuItem`, addressed by node identifier, with the option's **value** as the text.
2. Then dispatch bubbling `input` and `change` from an isolated content world (a page-world dispatch is identical to the page).

Measured (cases `select-spi-dispatch-page`, `select-spi-dispatch-isolated`): value is Bravo, the page's input and change handlers each fire exactly once, the dependent dropdown enables with the new options, nothing opens, no window is visible, the app never activates. Limits: the events are `isTrusted: false`, and `selectMenuItem` alone fires nothing (`select-spi-only-no-change`).

Option matching: the text matches the option's value, not its label. With `<option value="b2">Banana</option>`, "Banana" fails (WKErrorDomain 1) and "b2" works; options without a `value` attribute work by label only because value equals label. So tool-fill must resolve the label to the value from the DOM first.

Optional trusted upgrade (`select-typeahead-single-key`): script `focus()` on the select, then one SPI key press of the target's first letter. The page sees real `keydown`, `input` and `change`, all trusted, and nothing opens. Use it only when the target is exactly the next enabled option after the current one that starts with that letter, then confirm `select.value`; otherwise use the default route. Reasons (all measured, one fresh process, no window sighted):

- a word typed key by key fires a change per intermediate match: "Beaver" from Bat gave Bear then Beaver, two changes, the first wrong (`select-typeahead-intermediate-changes`);
- a single letter moves to the next match after the current option, so "Pen" from Pencil landed on "Pencil case" (`select-typeahead-wrong-option`);
- disabled options are skipped (`select-typeahead-skips-disabled`);
- ArrowDown, Space and Enter open the native popup, so only letters may be sent.

Evidence: `harness/results/fixtures/20261217T171052.json` (48/48, offscreen-noocclusion, `.suspend`); the same typeahead case passes in windowless (`20261217T170939.json`) and in occluded `offscreen` (`20261217T171002.json`). The first exploratory matrix is `harness/results/fixtures/select-explore-20261217.json`.

## Routes measured

| Route | Result |
|---|---|
| SPI `selectMenuItem` (by id) | value set, no `input`/`change`, nothing opens |
| SPI `selectMenuItem` by location | WKErrorDomain error 1 |
| `selectMenuItem` + dispatched `input`,`change`, page world or isolated world | handlers fire once, untrusted, nothing opens (recommended default) |
| SPI click on the `<select>` | trusted mousedown/click/focusin, **native popup menu opened on the real screen** |
| script `focus()` then SPI key press ArrowDown | trusted keydown/keyup, no change, popup attach was triggered |
| script `focus()` then key press "c" or "Charlie" | trusted keydown, input, change; no popup (clean fresh-process run, `visibleDuringRun` false) |
| NSEvent click or arrow key with the `_isActiveApp` override | popup attach triggered by the arrow key; click delivered no event; type-ahead "c" gave trusted input and change (exploratory run only, not in the suite) |
| listbox (`size=3`) SPI click on an option | trusted input and change, no popup (an in-page list, no native menu); a safe trusted route for listboxes only |

Honesty note on the sightings: in the exploratory run, the window watch recorded a 206x114 window at the lower left in several cases after the first popup request. They shared one process, so the carry-over from earlier popups could not be separated there. A later fresh-process run of the key-press cases alone saw no window, which settles that the letter keys are not the cause.

## Native popup menus

Status (ofs-vhe.24): suppressed. The product now cancels the opening events in a page guard and swallows any menu that still reaches AppKit; the fixture suite's `popup-*` cases prove it. See `native-popups.md`. The route for choosing an option is unchanged: `selectMenuItem`, then `input` and `change` from an isolated world.

Finding: clicking a `<select>` in a hidden view shows the native popup menu on the user's real screen, even when the web view's window sits offscreen. A keyboard ArrowDown on a focused select also reached the popup attach path. That breaks the invisibility rule, and a tracking menu can capture the user's keys and clicks. tool-fill and native-ui-surfaces-hidden must therefore intercept or suppress `<select>` popups, and must never click or arrow-key a select.

Interception, from reading the runtime (no further menu was opened):
- `WKUIDelegate` (public) and `WKUIDelegatePrivate` have no select-popup or form-control hook. The private protocol lists only context-menu hooks (`_webView:contextMenu:forElement:`, `...getContextMenuFromProposedMenu...`), `_showWebView:`/`_focusWebView:`, and `_webView:runBeforeUnloadConfirmPanelWithMessage:...`.
- `WKWebView` has `_activePopupButtonCell` and `_activeNativeMenuItemTitles`, which look like test hooks that expose a popup once it is open. They do not prevent it.
- The popup is an `NSPopUpButtonCell` (WebKit's popup menu proxy). I tried swizzling `-[NSPopUpButtonCell attachPopUpWithFrame:inView:]` and `performClickWithFrame:inView:` in-process; the call was recorded but a window was still sighted, so that swizzle is not proven sufficient. I removed it from the driver.
- Untested options, in order: (a) never send a real click or arrow key to a select, use `selectMenuItem` plus dispatched events (works today); (b) inject a content-world script that turns `mousedown` on `<select>` into `preventDefault()` (suppresses the native menu in WebKit for page script); needs a separate, guarded test with an abort-on-visible watch; (c) the driver now aborts the whole process (exit 5) the moment any window of ours is visible to the user.

## Driver additions

Actions `focus`, `press`, `dispatch` (page or isolated world), `select` with `by: location`, `extract`, `navigate`, `reload`, `try_close`; every run now polls the window server every 10 ms and exits 5 if a window is visible to the user, and expects `visibleDuringRun == false`.
