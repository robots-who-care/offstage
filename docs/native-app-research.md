# playnice as an entirely native Mac app: research report

Date: 2026-12-17. Machine: Apple Silicon M4, macOS 27.0.1, Safari 27.0.1 (system WebKit 22625.1.29.11.28), Command Line Tools only (MacOSX27.0.sdk, Swift 6.4, no Xcode), with 1Password for Safari installed.

**This is research only. Nothing was built, compiled or run.** No prototype exists. Every statement about runtime behavior is either read from source or inferred, and section 9 lists what only a prototype can settle.

Evidence labels:

- **[VERIFIED: source]** a research run read it in a primary source: an SDK header, WebKit or Playwright source, Apple or 1Password documentation, or a read-only inspection of a bundle or binary on this Mac. "Verified" means "read", not "exercised".
- **[INFERRED]** reasoned from sources, taken from a community report, or this report's own synthesis. Not tested.
- **[M]** measured in the earlier Playwright study (`docs/feasibility.md`). No new measurements were taken.

Five research runs fed this report: public WebKit API, private WebKit SPI, the agent layer, credentials and extensions, and prior art. Where they disagree, the text says so and says which one this report follows. Short source names (`WKWebView.h`, `WebPageProxy.cpp`) are expanded in section 11.

## 1. Verdict

An entirely native app (AppKit, one `WKWebView` per tab, one `WKWebsiteDataStore` per Claude session, system WebKit) can meet all six requirements for passwords and TOTP, and it needs no Apple approval for personal use. It is clearly better than the Playwright hub plan on the menubar and handoff requirement: the session is a real `WKWebView`, so "show the window" is ordinary AppKit window ordering on the live page, with native paste, IME and file pickers, where the hub plan needs a screencast viewer in v1 and a `DYLD_INSERT_LIBRARIES` hack for a real window in v2. It is about equal on persistence and on 1Password (the same SDK DesktopAuth design, with better frame-bound filling on macOS 27), and it does not unlock the things that were blocked before: the user's 1Password passkeys, system Password AutoFill, and 1Password Agentic Autofill all stay out of reach.

The cost is the agent layer. Everything `@playwright/mcp` gives for free (snapshots, refs, trusted input, waits, tools) must be rebuilt or vendored, which this report estimates at 11 to 16 weeks to v1 against 6 to 9 for the hub [INFERRED]. Three capabilities have no public API: trusted input into a page the user cannot see, hover, and per-request network observation. Each has a private-SPI answer on macOS 27, so the practical native design is "public API core plus a thin guarded SPI layer", macOS 27 only.

Efficiency is unknown. Native WKWebView memory and CPU have not been measured. The closest data is the Playwright WebKit measurement, which was not a memory win over Chromium headless-shell [M]. Do not choose native for efficiency until a measurement spike says so.

## 2. Requirement by requirement

| # | Requirement | Native approach (API, minimum macOS) | Public or SPI | Confidence | Gaps |
|---|---|---|---|---|---|
| 1 | CPU and memory efficient engine | System WebKit via `WKWebView`. Background pages can be suspended with `WKPreferences.inactiveSchedulingPolicy` (14.0); default is `.suspend` for apps linked against the macOS 15+ SDK [VERIFIED: WKPreferences.h:89-99; WKPreferences.mm:183-209]. No Node hub and no bundled browser | Public. Per-process footprint and CPU via `+[WKProcessPool _webContentProcessInfo]` is SPI (14.5) [VERIFIED: WKProcessPoolPrivate.h:55-71] | Low: **not measured** | No numbers at all. Playwright WebKit was 285 MB at 1 page and 954 MB at 5 tabs, 25% above headless-shell, with 2.8x lower idle CPU [M]. Whether system WebKit with one data store per session is better or worse is unknown |
| 2 | 1Password passwords and TOTP | 1Password SDK DesktopAuth hosted in the menubar process; playnice fills the page itself with `callAsyncJavaScript(_:arguments:in:in:)` (11.0) into a specific frame and private world. Go SDK linked as a cgo c-archive, since there is no Swift SDK [VERIFIED: 1password.dev/sdks.md; onepassword-sdk-go shared_lib_core_unix.go:19-100] | Public WebKit. 1Password SDK is supported; calling its dylib directly is not | Medium | DesktopAuth prompt and the macOS 27 "Data shared by 1Password" permission are untested from a signed app. Hardened runtime needs `com.apple.security.cs.disable-library-validation`. Authorization is per process, so one approval covers every session |
| 2b | Passkeys (secondary) | User's own passkeys: only with the managed entitlement `com.apple.developer.web-browser.public-key-credential` (13.3), and then only with a human at the system sheet. Agent-owned passkeys: a page-world `navigator.credentials` shim plus a CryptoKit authenticator, origin taken from `WKScriptMessage.frameInfo.securityOrigin` | Public, but entitlement is Apple-approved | High that it is gated; medium on the shim | Entitlement needs a paid developer account, Apple review against browser criteria, and a provisioning profile. Agent never gets the user's passkeys on any route |
| 3 | Menubar list, background sessions, click to show a real window | `LSUIElement` AppKit app with `NSStatusItem` [INFERRED: standard AppKit, header not re-read]. Each session's `WKWebView` lives in an ordered-out or offscreen `NSWindow`; clicking the menu item orders that window front. Reparenting and reveal do not reload the page [VERIFIED: WebPageProxy.cpp:4191-4196,4295-4300] | Public | High for reveal; medium for background operation | A hidden, minimized, occluded or window-less view is always "not visible": `visibilityState` hidden, rAF and rendering paused, timers throttled. Only SPI overrides this [VERIFIED: PageClientImplMac.mm:211-260]. Trusted agent input into a non-key or hidden window is untested |
| 4 | Logins carried across sessions, opt-out flag | `WKWebsiteDataStore(forIdentifier:)` (14.0) per session or per shared profile; `.nonPersistent()` (10.11) for opt-out. `WKHTTPCookieStore` export and import, batch `setCookies` (26.0), `cookies(for:)` (27.0); `fetchData`/`restoreData` for localStorage (26.0) [VERIFIED: WKWebsiteDataStore.h:53,90,96,102,109-123; WKHTTPCookieStore.h:34-99] | Public | High for cookies; medium overall | IndexedDB, Cache Storage and service workers cannot be exported [VERIFIED: WKWebsiteDataStore.mm:642-658]. ITP is always on and may expire script-written storage [VERIFIED: webkit.org/blog/10882; WebsiteDataStoreCocoa.mm:167-181]. Third-party cookies blocked as in Safari. Session cookies die when the store object is released [VERIFIED: WebsiteDataStore.cpp:197-213] |
| 5 | Unload after idle timeout | App timer. Tier 1: let the page suspend (`.suspend`). Tier 2: export session cookies, record tab URLs, release the `WKWebView`s. Tier 3: release the store. Restore by recreating the view on the same store identifier | Public. `_killWebContentProcess`, `_terminateNetworkProcess` are SPI extras | High | In-page state lost on tier 2, as in the hub plan. `interactionState` (12.0) restores back/forward and form state only |
| 6 | Browsing history for reports | `WKNavigationDelegate` callbacks plus KVO on `url` and `title`; `mainFrameNavigation` and `willSubmitForm` (27.0); SQLite via the system library [VERIFIED: WKNavigationDelegate.h:84-216] | Public. `_historyDelegate` and `_resourceLoadDelegate` are SPI alternatives | High | `WKFormInfo.formValues` contains clear-text passwords and must never be logged [VERIFIED: WKFormInfo.h:39-59]. One project reports `willSubmitForm` not firing on two 27.0 builds [INFERRED: lowrisk75/webkitui-mcp README] |
| - | Concurrent isolated sessions | One app process; one data store UUID per `CLAUDE_CODE_SESSION_ID`; one MCP `Server` per helper connection | Public | High | Two sessions sharing one profile store share a live cookie jar. A crash of the app takes every session, as a hub crash would |
| - | Agent layer (read, click, type, wait) | Vendored Playwright injected script in a private `WKContentWorld`; `WKJSHandle` refs (27.0); native input and waits rebuilt | Mixed: reading is public, background trusted input is not | Medium | See section 4. This is where the effort and risk are |

## 3. Architecture sketch

```
 Claude Code session A                 Claude Code session B
        | stdio (MCP JSON-RPC)                | stdio
 +----------------------+              +----------------------+
 | playnice-mcp         |              | playnice-mcp         |   Swift CLI inside the bundle
 | (relay helper)       |              | (relay helper)       |   (Playnice.app/Contents/MacOS/).
 | no MCP SDK, no WebKit|              |                      |   Newline-JSON relay only.
 +----------+-----------+              +-----------+----------+   Exits on SIGINT / stdin EOF /
            | hello {CLAUDE_CODE_SESSION_ID,       |              parent death (kqueue NOTE_EXIT).
            |        CLAUDE_PROJECT_DIR, cwd, ppid}|
            +------------------+   +---------------+
                               v   v   XPCSession(machService:requirement:)  [macOS 14 / peer check 26]
                                       fallback: unix socket, mode 0600
 +------------------------------------------------------------------------------------+
 | Playnice.app  (AppKit, LSUIElement, hardened runtime, NOT sandboxed)                |
 | launched on demand by launchd: SMAppService.agent + MachServices  [macOS 13]        |
 |                                                                                    |
 |  XPC listener ── peer requirement: same team + helper signing identifier           |
 |  MCP host ────── one swift-sdk Server per helper connection, custom XPC Transport  |
 |  Session registry: session id -> profile, tabs, state, idle timer, reattach        |
 |                                                                                    |
 |  +-- Session A --------------------------+   +-- Session B ---------------------+  |
 |  | WKWebsiteDataStore(forIdentifier: A)  |   | WKWebsiteDataStore(forId: B)     |  |
 |  | NSWindow (ordered out until handoff)  |   | NSWindow                         |  |
 |  |   WKWebView tab 1, tab 2 (popups)     |   |   WKWebView tab 1                |  |
 |  |   private WKContentWorld:             |   |                                  |  |
 |  |     vendored Playwright injected      |   |                                  |  |
 |  |     script (snapshot, refs, checks)   |   |                                  |  |
 |  +---------------------------------------+   +----------------------------------+  |
 |                                                                                    |
 |  Agent layer (native): input, frames, navigation waits, settle, dialogs, uploads,  |
 |                        downloads, popups, snapshot budgets and diffs               |
 |  Optional SPI layer (ObjC shim, respondsToSelector-guarded): text extraction,      |
 |                        process info, occlusion/throttling prefs, resource-load log |
 |  Credential broker: 1Password Go SDK (c-archive) -> DesktopAuth; fill by handle;   |
 |                     domain binding; fill lock; redaction                           |
 |  History store: SQLite (sessions, tool calls, visits, credential and handoff       |
 |                 events; never values)                                              |
 |  Menubar: NSStatusItem -> session list, state badges, "Show window",               |
 |           "Hand back to Claude", unload, opt-out                                   |
 +------------------+-----------------------------------+-----------------------------+
                    | system XPC                        | dlopen
                    v                                   v
   com.apple.WebKit.WebContent / Networking / GPU   /Applications/1Password.app/.../
   (system WebKit, patched with the OS)             libop_sdk_ipc_client.dylib
```

Design notes:

- **Use `WKWebView` with AppKit, not the SwiftUI `WebPage`.** `WebPage` (macOS 26) has no `window.open` handler, no download delegate, and no access to `WKPreferences`, so `inactiveSchedulingPolicy` cannot be set [VERIFIED: WebKit.swiftmodule swiftinterface; WKUIDelegateAdapter.swift:54-140; WebPage.swift:398-410]. Dia's authors also moved to AppKit only for performance [INFERRED: mjtsai.com quoting The Browser Company]. With Command Line Tools only, SwiftUI's `@State` macro is unavailable anyway (earlier measurement).
- **The MCP logic lives in the app; the helper is a relay.** This mirrors the hub plan's decision and for the same reason: the session must outlive `/mcp` reconnects. The app treats a helper disconnect as detach, not as session end. Claude Code stops a stdio server with SIGINT, then SIGTERM after 100 ms, then SIGKILL after a further 400 ms [VERIFIED: code.claude.com/docs/en/mcp], so the app must never depend on the helper for cleanup.
- **MCP layer.** The official Swift SDK reached 1.0.0 on 2026-12-16. It serves protocol revisions 2024-11-05 through 2026-07-28, needs Swift 6.2.3+ and macOS 15+, uses no macros, and its `Transport` is a 5-method actor protocol, so an XPC transport is small [VERIFIED: modelcontextprotocol/swift-sdk release 1.0.0, Package.swift, Transport.swift]. It is one day old. The alternative is a hand-written JSON-RPC server, which for about 15 tools is a few days of work [INFERRED].
- **Launch.** Whether an `SMAppService` LaunchAgent can itself be the GUI menubar app that owns the web views is not verified. Fallback: login item, `NSWorkspace` launch from the helper, unix socket [INFERRED].
- **Peer authentication** with `XPCPeerRequirement.isFromSameTeam(andMatchesSigningIdentifier:)` (macOS 26) needs a real Team ID, so ad-hoc signing is not enough [VERIFIED: XPC.swiftmodule swiftinterface]. An Apple Development identity exists on this Mac.
- **Build without Xcode.** SwiftPM builds the binaries; the `.app` bundle, nested helper, LaunchAgent plist and signing are assembled by script. SPI calls go through a small Objective-C target with vendored headers, because some private methods do not import into Swift [INFERRED: WebKit bug 290084] and every call needs a `respondsToSelector:` guard.
- **Keep the store object alive across view unloads**, or export cookies first. Releasing the `WKWebsiteDataStore` removes its network session and in-memory session cookies with it [VERIFIED: WebsiteDataStore.cpp:212-213].
- **Hold a `ProcessInfo.beginActivity` assertion while any call is in flight** so App Nap does not slow the host's timers and IPC [VERIFIED: NSProcessInfo.h:313-382].

## 4. The agent layer

This is the part Playwright provides and a native app must supply. It splits into a page-side script, which can be reused, and a native protocol layer, which must be rebuilt.

### Reusable

- **Playwright's injected script** (aria snapshot in `ai` mode, `_ariaRef` refs, role and accessible name, selectors, `elementState`, hit-target check, DOM-side `fill`, `selectOptions`, `highlight`). It imports only `@isomorphic/**`, its constructor needs only `(window, options)`, and it is Apache-2.0 [VERIFIED: microsoft/playwright@d4b2d94 packages/injected/src/DEPS.list; injectedScript.ts:17-47,79-89; ariaSnapshot.ts:249-254]. It is not published standalone, so reuse means a one-time esbuild step over about 300 KB of injected TypeScript plus 138 KB of isomorphic TypeScript. Node is a build-time dependency only. Running it unmodified in a `WKContentWorld` is untested [INFERRED].
- **Public delegates that replace protocol features outright** [VERIFIED: WKUIDelegate.h:84-154,295,302; WKDownloadDelegate.h:70-106]: JS dialogs, popups (`createWebViewWith`, which makes OAuth popups extra tabs), silent file upload (`runOpenPanel` returning URLs, 10.12), downloads (`WKDownload`, 11.3), camera/mic (12.0) and geolocation (27.0) permission, crash notification.
- **macOS 27 additions built for this job** [VERIFIED: WKContentWorldConfiguration.h:41-67; WKJSHandle.h:33-76; WKDOMNodeSnapshot.h:30-55]:
  - `WKJSHandle`: a GC-protected handle to a JS object that can be passed back into `callAsyncJavaScript`. It is bound to its frame and world and reads as `undefined` after that frame navigates.
  - `WKJSHandle.windowProxyFrame`: turns `iframe.contentWindow` into a `WKFrameInfo`, a public route to scripting any iframe. Whether it resolves cross-origin iframes in practice is untested [INFERRED].
  - `allowAccessingClosedShadowRoots`: goes beyond Playwright's open-shadow-only piercing.
  - `autofillScriptingEnabled`: exposes `input.autofilled`, `lastChangeWasUserEdit` and `window.convertRectToMainFrameCoordinates` for mapping iframe element rects to click coordinates [VERIFIED: HTMLInputElement.idl:112-120; DOMWindow.idl:125-127, read on WebKit main; presence in 27.0.1 is INFERRED].
- **Tool design conventions** from Safari MCP, Playwright MCP, browser-use and agent-browser: batched actions with one diff, a 4,000-character diff cap, a one-line outcome per action, viewport-scoped snapshots, spill to file above a size threshold.

### Must be rebuilt natively

These go through Playwright's wire protocol, not its injected script [VERIFIED: playwright server/dom.ts:236-289,395-482,553-583; server/page.ts:1137-1210; tools/backend/utils.ts:20-57]:

- **Trusted mouse, keyboard and wheel input.** There is no public `WKWebView` input API. Three routes exist:
  1. *Text Extraction `_performInteraction:`* (SPI, macOS 26.4+; scroll and hover from 27.0). Dispatches inside the WebContent process through `EventHandler`, so events are trusted and no `NSWindow` is involved [VERIFIED: TextExtraction.cpp:1908-2050 at tag WebKit-7625.1.29.11.27]. Text goes in as one `pasteAsPlainText` insertion, not per-key events, and `keyPress` accepts only 8-bit strings [VERIFIED: TextExtraction.cpp:2801-3016 on main]. That it works on hidden views is inferred from the existence of `_backgroundTextExtractionEnabled` (27.0).
  2. *Synthesized `NSEvent`s sent with `window.sendEvent`* (public AppKit). This is what Apple's own WebDriver does on macOS, and the resulting DOM events are trusted [VERIFIED: WebAutomationSessionMac.mm:127-175,870-1011]. Apple's code calls `makeKeyAndOrderFront` and `makeFirstResponder` before every event [VERIFIED: WebAutomationSessionMac.mm:80-114], and WebKit's MiniBrowser overrides the AppKit SPI `-[NSApplication _isActiveApp]` to make it work behind other apps. Whether it works in a non-key or ordered-out window is untested. `insertText(_:)` commits Unicode with trusted input events but no `keydown` [VERIFIED: WKWebViewMac.mm:1688-1696].
  3. *Untrusted JS events.* Playwright's own stock-WebKit "webview" backend does this and skips 773 failing tests in 16 categories, including native drag, iframe input and out-of-process iframes [VERIFIED: playwright tests/webview/expectations/webkit-webview-page.txt]. This is the floor, not a design.
- **Hover.** No public route: mouse moves arrive only through a tracking area owned by a private class, so a synthesized `mouseMoved` never reaches the page [VERIFIED: WebViewImpl.mm:247-283]. Options: SPI `_simulateMouseMove:` (13.0), text-extraction hover (27.0), or untrusted `mouseover` events.
- **Frame tree and snapshot stitching.** No public frame enumeration (`_frames` is SPI). Discover frames with an all-frames user script and `WKScriptMessage.frameInfo`, or `windowProxyFrame` on 27; re-run the snapshot per frame with a ref prefix, as `page.ts` does.
- **Scroll into view, content quads, iframe offsets.** Computed by the injected script plus `convertRectToMainFrameCoordinates`.
- **Actionability loop and "stable".** Playwright's stable check counts `requestAnimationFrame` frames, and a hidden WebKit view nearly stops rendering: 38 frames in 2 s fell to 1 in the earlier measurement [M, feasibility.md section 7]. Background sessions need a timer-based check.
- **Navigation waits and context-loss retry.** `WKNavigationDelegate` covers navigations. `evaluateJavaScript` calls that fail because the page navigated must be retried.
- **Network idle and request log.** No public per-request API; `WKURLSchemeHandler` cannot claim http or https [VERIFIED: WKWebViewConfiguration.mm:615-623]. Options: `_resourceLoadDelegate` SPI (11.0, no bodies), a bundled `WKWebExtension` using `webRequest` (15.4, public, observe-only, no response bodies) [VERIFIED: WebExtensionAPIWebRequest.h:45-62; WebExtensionAPIWebRequestEventCocoa.mm:83-86], a per-session local proxy through `proxyConfigurations` (14.0), or a DOM-quiet probe that ignores the network.
- **User activation.** The public `evaluateJavaScript` and `callAsyncJavaScript` always run with a user gesture, but for apps linked against the macOS 14+ SDK the activation is removed when the script returns, so gated actions must happen synchronously inside the call [VERIFIED: WKWebView.mm:1308-1325,1623]. Clipboard reads still need a human click on the system Paste callout [VERIFIED: Clipboard.cpp:127-150].
- **Screenshots.** `takeSnapshot` is a software paint in the WebContent process, so it works without a visible window, but it misses WebGL and video and captures the view rect, not the full page [VERIFIED: WKSnapshotConfiguration.h:41-55; WebPageProxy.cpp:21299-21308]. `createPDF` exists, which Playwright WebKit lacked [M].

### Apple's own agent engine, as SPI

Safari 27's MCP tools `get_page_content` and `page_interactions` sit on WebKit's text-extraction SPI, and the same selectors are present in this Mac's dyld shared cache [VERIFIED: _WKTextExtraction.h; WKWebViewPrivate.h; strings in the Cryptex dyld cache; WebDriver.framework tool strings]. `_extractDebugTextWithConfiguration:` returns a text tree, HTML, Markdown, JSON or plain text with `uid=` identifiers, roles, aria attributes and states; `_performInteraction:` acts on those identifiers and returns a natural-language summary. `requestHandleForNodeIdentifier:` maps a uid to a public `WKJSHandle`.

Two points where the research runs differ:

- *Whether it must be switched on.* One run reads `TextExtractionEnabled` as default-true on Mac [VERIFIED: UnifiedWebPreferences.yaml:8424-8432]; another says the `_textExtractionEnabled` preference SPI is required. Both agree the preference exists. Set it explicitly and the question is moot.
- *What the default filter does.* `filterOptions` defaults to All, which runs an on-device CoreML classifier. One run quotes the source describing it as filtering "non-AutoFill-related" text; the other calls its purpose undocumented and guesses at prompt-injection filtering. This report follows the source quote. Either way an agent must set the filter to None or it silently gets partial pages.

The SPI is young and moving: 59 commits to `_WKTextExtraction.h` since August 2025, with a designated initializer changed and an action renamed between 26.4 and 27.0, and 27.3 additions already on main [VERIFIED: GitHub commits API; tag-to-main diff].

### Effort

Agent layer only, one developer, from the agent-layer research run [INFERRED: estimates]:

| Component | Approach | Reuse | Days |
|---|---|---|---|
| stdio helper | Swift CLI relay, hello, signals, EOF, parent watch | none | 1.5-2 |
| App MCP host | SDK `Server` per session, XPC `Transport`, registry, reattach | swift-sdk 1.0 | 2-3 |
| Packaging | SwiftPM plus bundle script, codesign, `SMAppService` agent, peer requirement | none | 1.5-2.5 |
| Page script | Vendored Playwright injected bundle in a world, bridge API, timer-based stable | Playwright injected | 3-4 |
| Frames | Per-frame install, `WKFrameInfo` discovery, snapshot stitching, offsets | Playwright `page.ts` logic | 3-4 |
| Trusted input | `NSEvent` mouse, key, wheel, text; offscreen host windows; SPI fallback | WebKit WebDriver pattern | 4-6 |
| Actionability | Port the `_retryPointerAction` loop | Playwright `dom.ts` | 2-3 |
| Navigation and settle | Delegates, quiet probe, `_resourceLoadDelegate`, context-loss retry | browser-use probe | 2-3 |
| Snapshot output | Budgets, viewport scope, native diff, `find`, file spill | Playwright MCP, Safari | 2-3 |
| Tools | About 15 tools including dialogs, upload, popups, screenshots | Playwright MCP schemas | 4-5 |
| Handoff tool (agent side) | Blocking, progress, cancel | none | 1-1.5 |
| Tests and measurement | Fixture pages, 5 baseline sites, token counts | none | 3-4 |
| **Agent layer total** | | | **29-41** |
| Optional | `_WKTextExtraction` reader and actor behind a flag | WebKit SPI | +2-3 |

The rest of v1, this report's own estimates [INFERRED]:

| Component | Notes | Days |
|---|---|---|
| Spikes (section 9, top items) | Before committing | 5-7 |
| Persistence | Store-per-profile, cookie export on unload, opt-out; add 3-5 days for vault seeding with merge | 4-7 |
| Idle unload and restore | Three tiers, tab restore | 2-3 |
| 1Password passwords and TOTP | Go c-archive, matcher, frame-bound fill, fill lock, redaction, audit | 6-9 |
| Menubar, session windows, handoff UI | Far simpler than the hub plan's screencast viewer, since the window is the real page | 5-8 |
| History database and report tool | SQLite, redaction, CLI | 3-5 |
| **Whole v1** | | **54-80 days, about 11 to 16 weeks** |

For comparison, the hub plan is about 1 week of spikes plus 6 to 9 weeks [feasibility.md section 10]. The difference is almost entirely the agent layer, partly offset by a cheaper handoff UI.

## 5. 1Password and passkeys in a native app

### Routes

| Route | Serves | Status |
|---|---|---|
| **A. 1Password SDK DesktopAuth in the signed menubar app; playnice fills the page** | Agent | **Recommended default** |
| B. Service account with a dedicated vault | Unattended agent | Fallback. No Personal or Private vaults; 1,000 reads per hour on non-Business plans [VERIFIED: 1password.dev/service-accounts] |
| C. 1Password Chrome-package extension in `WKWebExtension`, bridged to `1Password-BrowserSupport`, plus "Add Browser" | Human in the handoff window | Proven by DuckDuckGo, but weeks of work; defer |
| D. 1Password for Safari appex loaded from `/Applications` | Human | Loads, cannot reach the 1Password app; standalone sign-in only |
| E. macOS system Password AutoFill in `WKWebView` | Either | Blocked for arbitrary sites |
| F. 1Password Agentic Autofill | Agent | Blocked: Chromium, CDP and partner program only |

### Route A in detail

- SDKs exist for Go, JavaScript and Python; there is no Swift SDK. The Go SDK `dlopen`s `/Applications/1Password.app/Contents/Frameworks/libop_sdk_ipc_client.dylib` and exchanges JSON envelopes [VERIFIED: onepassword-sdk-go v0.5.0 shared_lib_core_unix.go:19-100; `nm -gU` on the dylib]. The supported way into Swift is to link the Go SDK as a cgo c-archive, or bundle a small Go, Python or Node helper. Calling the dylib directly from Swift is easy but uses an undocumented payload schema, and SDK terms section 5.3 forbids extending the SDKs beyond the documentation [VERIFIED: text of the terms; applicability INFERRED].
- DesktopAuth authorization is per process and per account, lapses after 10 minutes of inactivity and is revoked on lock. 1Password shows the caller's executable name and path and does not verify its signature [VERIFIED: 1password.dev/sdks/desktop-app-integrations]. A native app therefore gains a clear prompt name ("Playnice", not "node") and a stable TCC identity, not stronger verification [INFERRED].
- Host the SDK in the one long-lived app process. One approval then covers every Claude session, so playnice needs its own per-session, per-item approval.
- Under the hardened runtime the app needs `com.apple.security.cs.disable-library-validation` to load another team's dylib, and it must not be sandboxed [VERIFIED: Apple entitlement doc].
- Avoid the `op` CLI from a GUI app: its session is tied to a tty [VERIFIED: 1password.dev/cli/app-integration-security].

### What native adds to secret hygiene

- The value travels as a `callAsyncJavaScript` argument into one specific `WKFrameInfo` and private world, never interpolated into script source [VERIFIED: WKWebView.h:363].
- On macOS 27 the target field can be a `WKJSHandle`. If the frame navigates between resolve and fill, the handle becomes `undefined` and the fill fails, which gives stale-target protection for free [VERIFIED: WKJSHandle.h:33-80].
- Domain binding checks the native `WKFrameInfo.securityOrigin`, which the page cannot forge. The same property keeps the origin out of the page's hands for agent-owned passkeys [INFERRED].
- An `autofillScriptingEnabled` world can mark fields as autofilled and obscured, so the snapshot code can skip them [VERIFIED: IDL on main].
- Foundation has no registrable-domain API, so a public-suffix list must be bundled [INFERRED].

### Extension loading findings

The research runs disagreed here, and the disagreement resolves cleanly.

- The public-API run inferred that hosting the 1Password for Safari extension "is unlikely to work" because native messages would reach playnice's delegate. The prior-art run called it unverified.
- The credentials run read the WebKit source and a community test and is more specific, so this report follows it. `WKWebExtension(appExtensionBundle:)` (15.4) does not check that the bundle belongs to the host; on macOS it only validates resources against the bundle's own signature [VERIFIED: WebExtensionCocoa.mm:70-115,194-214]. A community test loaded 1Password's Safari appex unmodified, and its background page and content scripts ran [INFERRED: mshafir/coracle issue 24].
- Native messaging is where it stops. If the host's delegate does not handle the message, WebKit falls back to launching the appex's own handler [VERIFIED: WebExtensionContextAPIRuntimeCocoa.mm:285-384], and macOS refuses that for another vendor's Safari appex: Safari holds `com.apple.private.can-load-any-content-blocker`, `com.apple.private.extension-host.safari-extension` and `com.apple.private.can-interact-with-any-Safari-extension` [VERIFIED: `codesign -d --entitlements` on Safari.app], and the community test logged exactly that missing entitlement.
- Net: route D runs only standalone. The extension bundles its own 18.7 MB WASM core, and 1Password documents desktop-app integration as optional, so a human could sign in to the extension itself with the account password [INFERRED: not tested].
- Route C is real. DuckDuckGo for Mac merged 1Password extension support on 2026-10-22 behind a flag: the host implements the native-messaging delegate, spawns `1Password-BrowserSupport`, and speaks Chrome's length-prefixed stdio protocol [VERIFIED: duckduckgo/apple-browsers PR 7540]. It needs tab and window adapters, a popup, a compatibility layer for the MV3 package (DuckDuckGo's stub is about 1,800 lines), and the user adding playnice under 1Password > Settings > Browser > Add Browser, which requires "a browser that's code signed by Apple in the Applications folder" [VERIFIED: support.1password.com/additional-browsers]. Whether an Apple Development certificate satisfies that, or Developer ID is required, is unverified. 1Password warns that an added browser gets full access to everything in the unlocked app.
- If an extension is ever loaded, attach its controller only to views the human uses, so its content scripts do not run in every agent page.

### Blocked, with the reason

- **System Password AutoFill.** Apple recommends credentials "only for your app's associated domain"; Safari reads provider identities through the private entitlement `com.apple.authentication-services.access-credential-identities`; WebKit's macOS UI-process code has no AutoFill hook [VERIFIED: Apple Password AutoFill doc; Safari entitlements; absence in WebViewImpl.mm].
- **Agentic Autofill.** "Chromium builds" only, driven by evaluating `globalThis.api` in the extension's service worker over CDP; `WKWebExtensionContext` has no background-eval API [VERIFIED: 1password.dev/agentic-autofill/partners; WKWebExtensionContext.h].
- **Platform passkeys for arbitrary sites.** WebKit gates WebAuthn through a closed-source check, and a non-browser app gets passkeys only for its own associated domains [VERIFIED: Apple "Supporting passkeys"; WebAuthenticatorCoordinatorProxy.mm:346-463]. The managed entitlement `com.apple.developer.web-browser.public-key-credential` (13.3) lifts this. Apple's page says the requester must hold the Account Holder role "for an organization's" developer account and the app must meet browser criteria (http and https in Info.plist, a URL field at launch). The runs differ on how hard this is: Zen's provisioning profile carries a person's name, suggesting an individual membership was approved [INFERRED], while developer-forum threads report requests stuck pending and one grant that stopped working [INFERRED]. A free personal team cannot get it. With it, the system sheet lists 1Password's provider and a human approves; the view must stay in a window, because leaving the window cancels the request [VERIFIED: WebPageProxy.cpp:4344-4359].
- **The user's 1Password passkeys, used by the agent alone.** Not possible on any route, by design.

Compared with the hub plan: the same SDK model, a better prompt identity, better fill targeting, and one new option (a real system passkey sheet, if Apple grants the entitlement) that Playwright's WebKit could never offer.

## 6. Private SPI

No entitlement is needed for any SPI below, and ad-hoc or Developer ID signing both work. The headers are not in the SDK, but `WebKit.tbd` exports the classes, so vendored headers link [VERIFIED: MacOSX27.0.sdk WebKit.tbd]. The App Store forbids SPI under guideline 2.5.1; notarization does not check for it [VERIFIED: Apple review guidelines; notarization doc].

| Tier | SPI | Adds | Since | Risk |
|---|---|---|---|---|
| 1 | `+[WKProcessPool _webContentProcessInfo]`, `_webProcessIdentifier`, `_networkProcessIdentifier` | Per-session memory and CPU attribution. Solves the ppid-1 XPC attribution problem from feasibility.md section 11 | 14.5 / long-standing / 12.0 | Low |
| 1 | `_windowOcclusionDetectionEnabled`, `_hiddenPageDOMTimerThrottlingEnabled`, `_pageVisibilityBasedProcessSuppressionEnabled` | Lets a hidden page run more like a visible one. The settle wait turns timer throttling off while it runs (`ofs-vhe.14`): on 27.3 a hidden page's 100 ms interval otherwise ticks about once a second, which looks quiet to a 500 ms window | 10.13-era | Low |
| 1 | `_historyDelegate`, `_resourceLoadDelegate` | Redirect-accurate history; every subresource request (no bodies), which gives a real network-idle signal. Measured on 27.3 for the settle signals (`ofs-vhe.14`, docs/architecture.md "Settle signals"): documents, subframes, subresources, XHR, fetch, beacons and EventSource (kind `other`) are reported, a redirect chain is one load id, WebSocket is never reported, and a load the page aborts or leaves behind at a navigation gets no completion, so a main-frame commit ends the old page's open requests. `-[_WKResourceLoadInfo documentID]` and `parentFrame` (`network.resource-load-documents`) say which document and frame issued each load, and a document load carries the id of the document it becomes, so a commit spares the committed document's own loads, which can be reported before the commit (the two come from different processes); without them a commit ends every open request. The delegate's redirect callback (`network.resource-load-redirects`) gives each server redirect's response and the request sent next, so the hosting switch takes the method that produced a page's document after its redirects (a POST answered 303 reads GET, ofs-3jg.21) | long-standing / 11.0; `documentID` and `parentFrame` seen at runtime on 27.3 (WebKit 22626) | Low |
| 1 | `_killWebContentProcessAndResetState`, `_provisionalWebProcessIdentifier`, `_terminateNetworkProcess`, `_simulateMouseMove:` | Hard unload; hover. `_killWebContentProcess`, listed here first, does nothing on 27.3: the process keeps running and no callback comes (`ofs-vhe.28`, docs/architecture.md "Page policies") | long-standing / 13.0 | Low |
| 1 | `-[WKHTTPCookieStore _flushCookiesToDiskWithCompletionHandler:]` (`persistence.cookie-flush`) | Writes a store's cookies to disk at once, at unload and before quit. On macOS 27.3 the network process writes a cookie change about 2 s later, and a quit in that window loses it (`ofs-1t4.22`, spikes/07-persistence). Without it the quit waits up to 2.5 s instead | seen at runtime on 27.3 (WebKit 22626); checked at launch like the others | Low |
| 1 | `-[WKPreferences _mediaDevicesEnabled]` (`permissions.media-devices-off`) | Pins `navigator.mediaDevices` and the legacy `getUserMedia` off in every tab and popup. getUserMedia asks the system for camera or microphone access (a TCC prompt) before it asks the UI delegate, so the delegate's deny cannot keep the prompt away (`ofs-vhe.17`, docs/architecture.md "Page policies"). Without it WebKit's default, off outside Safari, stands | macOS 10.13; seen at runtime on 27.3 (WebKit 22626); checked at launch like the others | Low |
| 2 | Text Extraction: `_extractDebugTextWithConfiguration:`, `_performInteraction:` | Native snapshot with stable ids, and trusted input dispatched inside WebContent with no window. The one known answer to background input | 26.4, expanded 27.0 | Medium: changed in 26.4, 27.0 and 27.3 |
| 3 | In-process automation session (`_WKAutomationSession` testing category) plus `Automation.sendInspectorMessage` | Full WebDriver and BiDi command set, Inspector protocol (Network with response bodies and interception, Page, DOM, Runtime), virtual authenticator | 27.0 only | High: header says "Not intended for production clients"; WebKit expects to replace it; input needs a key window; one session per process pool |
| Avoid | Injected bundles, `_WKInspector` UI scripting | Native code in WebContent | long-standing | Highest; least documented |

The tier-1 selectors were present at every .0 release tag sampled from Safari 16 through Safari 27 (macOS 13 through 27), and the automation headers changed only additively from 2022 to 2026 [VERIFIED: headers at tags 7614, 7616, 7619, 7622, 7625]. The remote automation path that safaridriver uses is closed to third parties by `com.apple.private.webinspector.*` entitlements [VERIFIED: RemoteInspectorXPCConnection.mm:146], and Apple shipped no public automation API for `WKWebView` in the macOS 27 SDK [VERIFIED: SDK headers; webkit.org WWDC26 post]. System WebKit has no Input, Emulation or Screencast inspector domains; Playwright adds those with a 409-file patch, which is why Playwright cannot drive system WebKit [VERIFIED: playwright browser_patches/webkit].

**The runs disagree on policy.** The prior-art run says not to depend on SPI: Atlas can afford a private API, a personal tool that breaks on each macOS release cannot. The SPI run recommends public API plus a thin guarded SPI layer. This report sides with the SPI run, with a condition. The evidence shows the tier-1 SPI has been stable for five major releases, and for a personal build the failure mode can be made soft. The condition is that every SPI use has a public fallback and a `respondsToSelector:` guard, so a point update degrades a feature and does not break the app.

**Recommendation.** Public API is the foundation. Adopt tier 1. Treat tier 2 as an optional engine behind a capability check, with the vendored Playwright script as the always-available reader. Whether tier 2 becomes load-bearing depends on the first spike in section 9: if public `NSEvent` input cannot reach a hidden window, text extraction is the only way to get trusted background input, and the design then rests on fast-moving SPI. That is the single biggest risk in the native plan. Leave tier 3 out of v1.

## 7. Prior art and the "native shell, different engine" alternative

### What exists

| Project | Engine | Lesson for playnice |
|---|---|---|
| ChatGPT Atlas (OpenAI) | Chromium, out of process ("OWL") | Chromium's browser process runs outside the Swift/AppKit app; they talk over Mojo with custom Swift bindings, and pixels cross through the private `CALayerHost` API. Agent input goes straight to the renderer, not through the privileged browser layer [VERIFIED: openai.com/index/building-chatgpt-atlas, read through a summarizer]. A team-scale architecture |
| Dia / Arc | Chromium fork, native Swift shell | AppKit only on Mac because SwiftUI regressed performance [INFERRED: mjtsai.com] |
| Perplexity Comet | Chromium | Runs the stock 1Password extension; 1Password says it fills "on behalf of the AI browser" so the model does not see credentials [VERIFIED: blog.1password.com]. Same contract as route A |
| Orion (Kagi) | WebKit, Kagi-patched | The only mature WebKit browser with Chrome and Firefox extensions, and it needed a patched WebKit, reports about 70% API coverage, and is still beta [VERIFIED: help.kagi.com]. Closed source; no SPI use is documented |
| DuckDuckGo for Mac | System WebKit | The one shipped proof of the 1Password extension bridge on `WKWebExtension` (section 5) |
| brainfuel/mcp-browser | WKWebView | MIT, 2 stars. Loopback JSON-RPC with a per-launch bearer token and Host-header check. One shared window, no per-session stores, no password manager. Reference code only [VERIFIED: README] |
| MCPWebKit | SwiftUI `WebPage` (26+) | MIT, 0 stars, three tools. Not a base |
| Safari MCP (`safaridriver --mcp`) | Real Safari | Ruled out as a foundation in `docs/safari-evaluation.md`. Its reader engine is the text-extraction SPI a native app can call directly |
| Servo, Ladybird | Own engines | Servo is embeddable (0.1.0 on crates.io, April 2026) but too incompatible for real logins; Ladybird is an alpha and not designed for embedding. Watch only [INFERRED] |

Observations:

- No serious 2025-2026 agent browser is built on `WKWebView`; they are all Chromium behind a native shell, and their extension and password stories depend on Chromium [INFERRED: survey was web search only and is incomplete]. That is evidence about what teams with extension requirements chose, not evidence that WKWebView cannot do playnice's job. playnice does not need extensions if route A holds.
- The classic embedder complaints (no per-iframe messaging, injected JS visible to the page, no cookie-policy control) come from iOS-era write-ups [INFERRED: trac.webkit.org wiki]. Several are stale on macOS 27: frames are addressable through `callAsyncJavaScript(in:frame:)`, isolated worlds hide the agent's script from the page, and `setCookiePolicy` exists (14.0). Still true: no network-stack hooks, and Safe Browsing is not available to embedders [INFERRED].

### Native shell plus Chromium

Two forms:

- **CEF.** Extensions work only on the Chrome runtime, which requires the Views framework and has no off-screen rendering [INFERRED: CEF issue 1947 and announce list]. Whether the 1Password extension and passkeys work in CEF is undocumented. Bundle size, memory and a per-release security update treadmill come with it.
- **Atlas-style out-of-process Chromium.** Custom Mojo bindings and a private layer-hosting API. Not a one-person project.

A third, cheaper form is the existing hub plan run with Chromium: Playwright already is "our process plus an out-of-process Chromium", and it brings the agent layer with it.

Chromium would be the better choice when:

- the sites that matter depend on third-party cookies or silent iframe SSO, which WebKit blocks and ITP makes worse [M for Playwright WebKit; INFERRED same for system WebKit];
- a human-usable 1Password extension in the handoff window is a firm requirement, since Chromium runs the stock extension and "Add Browser" is the supported route;
- 1Password Agentic Autofill becomes available to personal accounts and custom clients;
- protocol-level input, network interception and response bodies are needed without private API, which CDP provides;
- measured memory matters most: headless-shell was the lightest engine once pages were loaded [M].

It would be the worse choice on engine upkeep (the user owns Chromium updates instead of getting them with macOS), bundle size, idle CPU [M], and the real-window handoff, which CEF makes possible but not simple.

## 8. Comparison

Native WKWebView figures are from source reading and inference. Playwright hub figures are from `docs/feasibility.md`. The middle column is the least researched of the three.

| | Native WKWebView | Native shell + Chromium (CEF) | Playwright hub (feasibility.md) |
|---|---|---|---|
| 1. Efficient engine | **Not measured.** Closest data is Playwright WebKit: 285 MB at 1 page, 954 MB at 5 tabs, 2.1 CPU-seconds idle per 120 s [M]. Structural differences that could move it either way: no Node hub or driver, system-shared frameworks, real process suspension for hidden pages, but one data store per session [INFERRED] | Not measured. Full Chromium, likely nearer the new-headless row (325 MB at 1 page) than headless-shell [INFERRED] | Measured. Headless-shell 174 MB at 1 page, 765 MB at 5 tabs, 5.8 CPU-seconds idle; WebKit 25% more memory, 2.8x less idle CPU [M] |
| 2. 1Password passwords + TOTP | SDK DesktopAuth via Go c-archive; frame-bound fill with `WKJSHandle`; prompt names "Playnice" | Same SDK route; stock extension possible for the human | SDK DesktopAuth from Node; fill through Playwright; wire-layer redaction needed |
| 2b. Passkeys | System sheet possible only with Apple's managed entitlement; agent-owned via shim with unforgeable origin | Chromium's own WebAuthn; behavior in CEF undocumented | No platform authenticator; agent-owned via `context.credentials`, one open question tracked privately |
| 3. Menubar + real-window handoff | Real window on the live page, no reload, native paste, IME, file pickers. Best of the three | Real window through CEF Views; more plumbing | v1 screencast viewer with known gaps; v2 real window is WebKit-only and needs a DYLD injection hack and Xcode |
| 4. Persistence + opt-out | Store per identifier; cookies and localStorage exportable; IndexedDB not; ITP always on | Chromium profiles or request contexts; no ITP [INFERRED] | `storageState({indexedDB:true})` round-trips cookies, localStorage and IndexedDB [M]; 3-way merge to build |
| 5. Idle unload | Suspend, drop views, drop store; all public | Close browsers and contexts | Close context, later the browser; clean teardown measured [M] |
| 6. History | Navigation delegates plus SQLite | CEF load and request handlers | Tool-call and `framenavigated` log to `node:sqlite` |
| Concurrency and isolation | One store per session, all in one app; isolation enforced by WebKit's data stores | One request context per session [INFERRED] | One browser context per session in one browser |
| Handoff quality | Native window; CAPTCHA and MFA see real human input [INFERRED] | Native window | Relayed input over a screencast; CAPTCHAs that inspect input are a risk |
| Background operation | Hidden pages behave as background tabs; trusted input into hidden pages unproven without SPI | Off-screen rendering not available on the Chrome runtime | Headless is first-class; pages behave as visible |
| Fidelity | The Safari engine itself, current with the OS. `navigator.webdriver` stays false. Default user agent lacks Safari's version token and needs setting [INFERRED] | Real Chromium | Patched WebKit (mac26 build on macOS 27, "best-effort") or Chromium headless-shell |
| Security | Engine patched with the OS, including rapid security responses [VERIFIED: WebKit.framework symlink into the OS cryptex]. No debugging port. XPC peer checks. Not sandboxed. No Safe Browsing | User owns Chromium updates; CDP port must be locked down | Pinned browser builds lag upstream; open WebKit bug #44801; `--secrets` leak on failed fills [M] |
| Effort to v1 | 11 to 16 weeks including spikes [INFERRED] | Not estimated; more than native, since CEF needs C++ glue and has no agent layer either [INFERRED] | About 1 week of spikes plus 6 to 9 weeks |
| 2-year maintenance | No engine to ship. Risk arrives with each macOS release: WebKit behavior changes, SPI churn in the tier-2 layer. Agent layer is yours to maintain | Chromium rebase and security release every few weeks | 0.5 to 1 day per Playwright bump, pinned; depends on an API the maintainer calls experimental; 116 commits per quarter upstream [M] |
| Minimum OS | macOS 27 for `WKJSHandle`, content-world configuration and the SPI worth having | macOS versions CEF supports | Whatever Playwright supports |
| Biggest unknown | Trusted input and normal page behavior in sessions the user cannot see | 1Password and passkeys in CEF | DesktopAuth and TCC under launchd; viewer input fidelity |

## 9. What only a prototype can settle

Not to be run now. Ranked by how much the answer changes the decision.

| # | Spike | Question it answers | Decision impact |
|---|---|---|---|
| 1 | Input into an unseen web view: `NSEvent` via `sendEvent` into a `WKWebView` in an ordered-out, offscreen and non-key window; then `_performInteraction` on the same | Are events trusted, do focus, caret and `document.hasFocus()` behave, do file choosers and `window.open` fire, without stealing focus from the user? | Decides whether a public-API background agent exists at all. If only the SPI route works, the design depends on text extraction. If neither works, sessions must be visible windows and requirement 3 changes shape, which would favor the hub |
| 2 | Memory and CPU: the feasibility.md benchmark (same 5 pages, `footprint`, 120 s idle) on `WKWebView` with 1 and 3 data stores, `.suspend` against `.none` | Is native WKWebView lighter than Playwright WebKit and headless-shell? What does a store per session cost? | Settles requirement 1, the original reason for wanting WebKit. If native is not lighter, the case for native rests on handoff and upkeep alone |
| 3 | Hidden-page behavior on real sites: three real login flows with MFA run in a hidden session, with and without the tier-1 occlusion and throttling prefs | Do SPAs, timers and redirects complete when the page reports `visibilityState: hidden`? Does `takeSnapshot` complete on a suspended view? | Whether background sessions are practical on public API, or need tier-1 SPI |
| 4 | 1Password DesktopAuth from a Go c-archive inside a signed `.app` | Prompt wording, the macOS 27 data-sharing TCC prompt, idle expiry, TOTP read, library validation | Route A or fall back to a service account. Needs the user present. The hub plan has the same open question |
| 5 | Launch and plumbing: `SMAppService` agent as the menubar app, `XPCSession` from the helper, Swift MCP SDK built with Command Line Tools, under a real Claude Code session | Can launchd start the GUI app on demand? Does the peer requirement work with the Apple Development identity? Do `/mcp` reconnect and reattach work? | XPC or unix-socket design; whether the Swift SDK is usable today |
| 6 | Vendored Playwright injected bundle in a `WKContentWorld` | Does it run unmodified? Does the snapshot match Playwright's own on the 5 baseline pages? Does a timer-based stable check hold up? | Whether the reuse plan holds, or the reader must be text extraction or hand-written |
| 7 | Persistence: session cookies across the three unload tiers; ITP expiry of script-written storage; two sessions on one shared store | Do logins survive unload? Do synthesized events count as ITP user interaction? Is a shared live jar safe under concurrency? | Profile reuse against vault seeding; whether requirement 4 is as strong as the hub's `storageState` |
| 8 | Text extraction on 27.0.1 with the filter set to None | Output size and quality on the 5 baseline pages against the Playwright snapshot; does it work on background views? | Whether tier 2 is worth carrying as the primary reader |
| 9 | Frames: `windowProxyFrame` on cross-origin iframes; click coordinates through `convertRectToMainFrameCoordinates` | Can the agent read and click inside cross-origin iframes with public API? | Scope of the frames work; whether embedded login and payment frames are reachable |
| 10 | Handoff: reveal, hide, human typing, then agent resumes; WebAuthn while revealed | Any flash, reload or lost state? Does human input coexist with agent input? | Confirms the main claimed advantage of native |
| 11 | `willSubmitForm` on 27.0.1 | Does it fire? | Whether a submit gate and save-credential prompts can rely on it |
| 12 | 1Password for Safari appex standalone in the handoff window; "Add Browser" with an Apple Development-signed app | Is route D usable for a human? Does 1Password accept the signature? | Whether any human-side 1Password exists without the route C bridge |
| 13 | `AXUIElement` on the app's own pid without Accessibility trust | Is the system accessibility tree readable in-process? | Low. Better routes exist; this only closes a question |
| 14 | Automation session alongside human input in one window | Is tier 3 usable as a power mode? | Low for v1 |

Stop conditions [INFERRED]: if spike 1 fails on both routes, do not build native as specified. If spike 2 shows native is no lighter than headless-shell and spike 1 only passes through SPI, the hub plan is the lower-risk path and native's remaining advantage is the handoff window.

## 10. Open questions for the user

1. **Is macOS 27 only acceptable?** The best public API (`WKJSHandle`, content-world configuration, `willSubmitForm`) and the useful SPI are 27.0 or later.
2. **How much private SPI are you willing to carry in a personal build?** None, tier 1 only, or tier 2 as a load-bearing part if spike 1 requires it.
3. **What does "running in the background" have to mean?** Truly invisible, or is a real window that sits behind others or off screen acceptable? This decides how much rides on spike 1.
4. **Is efficiency still the deciding factor?** Native is unmeasured, and the one WebKit measurement was not a memory win. Would a native app that matches Chromium on memory but wins on handoff still be worth the extra weeks?
5. **Will you install Xcode, and do you have a paid Apple Developer membership (individual or organization)?** Neither is required to build, but the passkey entitlement, Developer ID and possibly 1Password's "Add Browser" depend on them.
6. **Do you need 1Password available to you in the handoff window,** or is "agent fills from the SDK, you handle only CAPTCHA and MFA" enough? The first means the route C bridge or route D standalone sign-in.
7. **Persistence model.** One shared profile store reused by sessions (keeps IndexedDB logins, shares a live cookie jar), or a fresh store per session seeded from a vault (isolated, loses IndexedDB-held logins)?
8. **Which sites matter?** Any that rely on iframe SSO, third-party cookies, or logins held in IndexedDB (Firebase Auth, for example) weigh against WebKit on either plan.
9. **Is a Go toolchain acceptable as a build dependency** for the 1Password SDK, or would you prefer a small bundled helper process?
10. **Personal use only?** Distribution rules out SPI on the App Store and adds Developer ID and notarization.
11. **Has spike 0 from feasibility.md been run** (a day with `@playwright/cli` and its `show` dashboard)? Its answer still bounds how much of either build is needed.
12. **Hybrid?** Would you consider the native app as the shell and handoff surface from the start, with the engine choice deferred until spikes 1 and 2 report?

## 11. Sources

Nothing below was executed beyond read-only inspection. The sparse WebKit and Playwright clones live in the session scratchpad and may be cleared; the commits and tags are given so they can be fetched again.

### Installed SDK and system (read on this Mac)

- `/Library/Developer/CommandLineTools/SDKs/MacOSX27.0.sdk/System/Library/Frameworks/WebKit.framework/Headers/`: `WKWebView.h`, `WKWebsiteDataStore.h`, `WKHTTPCookieStore.h`, `WKPreferences.h`, `WKWebpagePreferences.h`, `WKContentWorld.h`, `WKContentWorldConfiguration.h`, `WKJSHandle.h`, `WKDOMNodeSnapshot.h`, `WKFormInfo.h`, `WKNavigationDelegate.h`, `WKNavigationAction.h`, `WKNavigationResponse.h`, `WKUIDelegate.h`, `WKDownload.h`, `WKDownloadDelegate.h`, `WKUserScript.h`, `WKUserContentController.h`, `WKScriptMessage.h`, `WKScriptMessageHandlerWithReply.h`, `WKSnapshotConfiguration.h`, `WKPDFConfiguration.h`, `WKFindResult.h`, `WKBackForwardList.h`, `WKWebExtension.h`, `WKWebExtensionController.h`, `WKWebExtensionControllerDelegate.h`, `WKWebExtensionContext.h`, `WKWebExtensionPermission.h`, `WKWebViewConfiguration.h`, `WKURLSchemeHandler.h`, `WKWebsiteDataRecord.h`
- Same SDK: `WebKit.framework/Versions/A/WebKit.tbd`; `Modules/WebKit.swiftmodule` and `_WebKit_SwiftUI` swiftinterfaces; AuthenticationServices headers and swiftinterface; `ServiceManagement/SMAppService.h`; `Foundation/NSXPCConnection.h`, `NSProcessInfo.h`, `NSHTTPCookie.h`; `AppKit/NSEvent.h`; `Network/proxy_config.h`; `usr/lib/swift/XPC.swiftmodule`
- String searches of `/System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld/dyld_shared_cache_arm64e*` for SPI selectors
- `codesign -d --entitlements -` on Safari, the WebKit WebContent XPC services, two other installed browsers, and both 1Password appexes; `nm -gU` on `libop_sdk_ipc_client.dylib`; manifest and Info.plist of `/Applications/1Password for Safari.app/Contents/PlugIns/1Password.appex`; the 1Password native-messaging host manifest

### WebKit source (github.com/WebKit/WebKit)

Tag `WebKit-7625.1.29.11.27` (Safari 27 branch, closest to the installed build) and main at `18f8e8d` / `5b572c617f` (2026-12-17). Line numbers for private headers differ between the tag and main; both are cited as the research runs gave them. Paths under `Source/WebKit/` unless noted.

- `UIProcess/API/Cocoa/`: `WKWebView.mm`, `WKPreferences.mm`, `WKWebsiteDataStore.mm`, `WKWebViewConfiguration.mm`, `WKWebpagePreferences.mm`, `WKWebViewPrivate.h`, `WKPreferencesPrivate.h`, `WKProcessPoolPrivate.h`, `WKWebsiteDataStorePrivate.h`, `WKWebViewConfigurationPrivate.h`, `_WKTextExtraction.h`, `_WKAutomationSessionPrivateForTesting.h`, `_WKAutomationSessionTesting.mm`, `_WKAutomationSessionDelegate.h`, `_WKInspector.h`, `_WKInspector.mm`, `_WKProcessPoolConfiguration.h`, `_WKResourceLoadDelegate.h`, `WKHistoryDelegatePrivate.h`
- `UIProcess/`: `WebPageProxy.cpp`, `WebProcessPool.cpp`, `mac/PageClientImplMac.mm`, `mac/WebViewImpl.mm`, `mac/WebProcessProxyMac.mm`, `API/mac/WKWebViewMac.mm`, `API/Swift/WebPage.swift`, `Cocoa/WKUIDelegateAdapter.swift`, `WebsiteData/WebsiteDataStore.cpp`, `WebsiteData/Cocoa/WebsiteDataStoreCocoa.mm`, `Automation/WebAutomationSession.cpp`, `Automation/mac/WebAutomationSessionMac.mm`, `Automation/Automation.json`, `Extensions/Cocoa/WebExtensionCocoa.mm`, `Extensions/Cocoa/WebExtensionContextCocoa.mm`, `Extensions/Cocoa/WebExtensionContextAPIRuntimeCocoa.mm`, `WebAuthentication/Cocoa/WebAuthenticatorCoordinatorProxy.mm`
- `WebProcess/Extensions/API/WebExtensionAPIWebRequest.h`, `Cocoa/WebExtensionAPIWebRequestEventCocoa.mm`, `WebProcess/InjectedBundle/InjectedBundleScriptWorld.cpp`, `Shared/Cocoa/DefaultWebBrowserChecks.mm`, `Platform/classifier/cocoa/TextExtractionFilter.mm`
- `Source/WebCore/`: `page/text-extraction/TextExtraction.cpp`, `html/HTMLInputElement.idl`, `html/FileInputType.cpp`, `page/DOMWindow.idl`, `page/WebKitNamespace.idl`, `Modules/async-clipboard/Clipboard.cpp`, `Modules/webdriver/NavigatorWebDriver.cpp`
- `Source/WTF/`: `Scripts/Preferences/UnifiedWebPreferences.yaml`, `wtf/cocoa/RuntimeApplicationChecksCocoa.mm`, `wtf/PlatformHave.h`
- `Source/JavaScriptCore/inspector/`: `remote/cocoa/RemoteInspectorXPCConnection.mm`, `protocol/{Network,Page,DOM,Runtime,Target,Console}.json`
- `Tools/MiniBrowser/mac/AppDelegate.m`; commits `1d4c2cda06` (2026-06-04), `823b7d3bac` (2026-10-27), `836aff4c88` (2025-08-17); `Tools/TestWebKitAPI` text-extraction tests

### Playwright (microsoft/playwright@d4b2d94)

- `packages/injected/src/`: `DEPS.list`, `injectedScript.ts`, `ariaSnapshot.ts`, `webview/webViewInput.ts`
- `packages/playwright-core/src/server/`: `dom.ts`, `page.ts`, `webkit/webview/wvInput.ts`; `tools/backend/{utils.ts,response.ts,find.ts}`
- `tests/webview/expectations/webkit-webview-page.txt`; `browser_patches/webkit` (`UPSTREAM_CONFIG.sh`, `patches/bootstrap.diff`); `utils/generate_injected.js`

### Apple and WebKit documentation

- https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.web-browser.public-key-credential
- https://developer.apple.com/documentation/authenticationservices/supporting-passkeys
- https://developer.apple.com/documentation/authenticationservices/authenticating-people-by-using-passkeys-in-browser-apps
- https://developer.apple.com/documentation/security/password-autofill
- https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.cs.disable-library-validation
- https://developer.apple.com/help/account/reference/provisioning-with-managed-capabilities
- https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution
- https://developer.apple.com/app-store/review/guidelines/ (2.5.1)
- https://developer.apple.com/videos/play/wwdc2025/231/ (Meet WebKit for SwiftUI)
- https://developer.apple.com/forums/thread/829169 and /thread/852550 (passkey entitlement reports)
- https://webkit.org/blog/17967/news-from-wwdc26-webkit-in-safari-27-beta/ ; https://webkit.org/blog/18325 ; https://webkit.org/blog/10882/app-bound-domains/ ; https://webkit.org/?p=14423 (Building Profiles)
- https://bugs.webkit.org/show_bug.cgi?id=280376 ; https://bugs.webkit.org/show_bug.cgi?id=290084
- https://trac.webkit.org/wiki/WKWebViewAnEmbeddersPerspective

### 1Password

- https://1password.dev/sdks.md ; /sdks/desktop-app-integrations.md ; /cli/app-integration-security.md ; /cli/use-biometric-unlock ; /service-accounts/get-started ; /service-accounts/rate-limits ; /agentic-autofill/partners
- https://support.1password.com/additional-browsers/ ; /connect-1password-browser-app/ ; /macos-autofill/
- https://1password.com/legal/api-sdk-terms-of-service
- https://github.com/1Password/onepassword-sdk-go (v0.5.0: `internal/shared_lib_core.go`, `shared_lib_core_unix.go`)
- https://blog.1password.com/1password-now-available-in-comet-the-ai-powered-browser-by-perplexity

### MCP and Claude Code

- https://github.com/modelcontextprotocol/swift-sdk (release 1.0.0, `Package.swift`, `Sources/MCP/Base/Transport.swift`, `Sources/MCP/Server/HandlerContext.swift`)
- https://code.claude.com/docs/en/mcp

### Prior art and community

- https://openai.com/index/building-chatgpt-atlas
- https://help.kagi.com/orion/browser-extensions/macos-extensions.html ; https://help.kagi.com/orion/faq/faq.html ; https://www.macrumors.com/2025/11/27/kagi-orion-webkit-based-privacy-browser-mac/
- https://mjtsai.com/blog/2025/05/30/arc-and-dia/
- https://github.com/duckduckgo/apple-browsers/pull/7540
- https://github.com/mshafir/coracle/issues/24 ; https://github.com/barto95100/ora-browser/pull/64 ; https://github.com/notnaki/vane/issues/483 ; https://github.com/lowrisk75/webkitui-mcp
- https://github.com/brainfuel/mcp-browser ; https://github.com/sunalamye/MCPWebKit ; https://github.com/epistates/mcpsafari
- https://github.com/chromiumembedded/cef/issues/1947 ; https://groups.google.com/g/cef-announce/c/s1WaovAopFo
- https://servo.org/blog/2026/04/30/march-in-servo ; https://www.ghacks.net/2026/11/27/ladybird-browser-enters-alpha-bringing-a-fourth-independent-engine-to-the-web/
- browser-use (`browser_use/ax.py`), browserbase/stagehand, ChromeDevTools/chrome-devtools-mcp, vercel-labs/agent-browser (`cli/src/native/webdriver/snapshot.rs`, `docs/content/docs/snapshots.mdx`)

### Local

- `docs/feasibility.md` (Playwright hub plan and all [M] measurements; written when this project was named playnice)
- `docs/safari-evaluation.md`
- `research/evidence/round*.json`; `research/evidence/1password/docs/`; `research/evidence/safari-eval-apple-docs-and-source/` (the development repository's `research/` folder, not published)
- Full findings from all five research runs (every capability, API, availability and citation): `research/evidence/round4-native-research.json`
- Scratch clones (temporary, since deleted): `native-public-webkit-api/`, `native-private-spi-automation/`, `native-agent-layer/`, `native-credentials-extensions/` in a session scratch folder
