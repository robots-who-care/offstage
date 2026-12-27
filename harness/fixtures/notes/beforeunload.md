# beforeunload-navigate: handler left no trace (ofs-5uz.20)

Evidence: `harness/results/fixtures/beforeunload-explore-20261217.json` (probe matrix b01-b13, offscreen-noocclusion, `.suspend`, b13 `.none`, macOS 27.0.1) and the suite result `harness/results/fixtures/20261217T171052.json` (48/48). Probe page: `pages/beforeunload-probe.html`, which leaves marks on the server (`/api/mark`) so a trace survives the page.

## Cause

The handler never ran because the driver's WKUIDelegate did not implement the private `_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:` (it is declared in WKUIDelegatePrivate; confirmed present in the runtime). Case b05 (selector hidden) shows it: with the method absent, no `beforeunload` mark, navigation still completes (pagehide fires). With the method implemented (b01) the handler runs and the panel arrives.

## Findings

| Case | beforeunload fired | panel at delegate | result |
|---|---|---|---|
| b01 link click | yes | yes (main frame, empty message) | navigates when delegate answers true |
| b03 native `load` with no prior user activation | yes (activation=false) | **no** (WebKit suppresses it) | navigates |
| b04 native `load` after a click | yes (activation=true) | yes | navigates |
| b05 delegate method absent | **no** | no | navigates |
| b06, b12 delegate answers false | yes | yes | navigation cancelled, page stays |
| b07 reload | yes, then pagehide and unload | yes | reloads |
| b08 `_tryClose` | yes | yes | delegate answered leave; page was still loaded afterwards (an unattached view has no close to act on); not investigated further |
| b10, b11 handler without preventDefault/returnValue | yes | no | navigates |
| b13 `.none` policy | same as b01 | yes | same |
| b09 synchronous XHR mark inside the handler | no mark at all | no | sync XHR is not usable at unload, use sendBeacon |

Sticky activation is needed only for the panel, not for the handler to run.

Storage traces: with the delegate method in place the original `beforeunload.html` handler's `sessionStorage`, `localStorage` and `window.name` writes all survive into the next page (`beforeunload-navigate` now expects `bu_fired_session` "1", `bu_fired_local` "1" and `bu_fired_name` "bu_fired"). So the original "no trace" was entirely the missing delegate method.

Hidden vs visible: the same cases were run in `offscreen-noocclusion` (page `visible`), in `windowless` and in occluded `offscreen` (both `visibilityState` hidden). Panels, marks and navigation outcomes were identical in all three (`20261217T170939.json`, `20261217T171002.json` against the default-mode run). No visible control was run, by rule, and none is needed: the default mode is already the visible-page case.

## Recommendation for native-ui-surfaces-hidden

1. Implement the private beforeunload panel method on the UI delegate, guarded by `respondsToSelector:` so a macOS that drops it degrades: without it WebKit does not even fire `beforeunload`.
2. Never show it. Answer synchronously by policy: "leave" for agent-driven navigation and tab close (match what a user pressing Leave does), "stay" only if the agent asked to keep unsaved work, and log message and frame in the session history so the agent can be told that a page asked to confirm.
3. Treat a panel as expected only after user activation; with no prior click, expect none and a silent navigation.
4. Case coverage: `beforeunload-navigate`, `beforeunload-link-click`, `beforeunload-native-navigate-no-activation`, `beforeunload-panel-absent` (limitation), `beforeunload-panel-stay`.
