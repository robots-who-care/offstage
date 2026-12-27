# Decisions

A running log of direction-setting decisions, newest first. Each entry gives the decision, who made it, and the evidence it rests on.

## 2026-12-27

### First push of the public repos: copyright line and commit identity (`ofs-7cz.2`, `ofs-7cz.3`)
- **Decided by the user** (interview, 2026-12-27), as the source-repo decision below asked at the first push:
  - The LICENSE copyright line names the user, not the org account, which is not a legal entity.
  - Public commits are authored and committed under the user's name with GitHub's no-reply address for the user's account, never the local git email. The exact identity is in bead `ofs-7cz.2`.
- **Done 2026-12-27, with the user's approval to create and push both:**
  - github.com/robots-who-care/offstage: the first filtered export (`scripts/public-export.zsh`), one commit with no private history.
  - github.com/robots-who-care/homebrew-offstage: a README and the LICENSE only; the formula follows with `ofs-7cz.4`.
- **Coordinator defaults, which the user may change:**
  - `CLAUDE.md`, `AGENTS.md` and `.claude/` stay out: they hold this workspace's agent workflow.
  - Fixtures that lived under `spikes/` moved into `harness/`, so the public tests run.
  - An unconfirmed third-party security finding stays out of the public docs until `ofs-0y0.29` decides on private disclosure.

## 2026-12-26

### Logout and restart: look for an earlier cookie save rather than accept the crash window (`ofs-9q7`)
- **Decided by the user** (interview, 2026-12-26), declining the coordinator's default (accept and document).
- **Rests on** sitting step H (`ofs-285.12`, cbc71cb): at a real logout and a software-update restart, loginwindow quits UI element apps only after the point of no return, kills WebKit's helper processes (clean, killable) in Launch Services order, and sends Offstage its quit event after `Offstage Networking` was already killed (7 ms and 17 ms before). The quit's flush can then find no network process, so a cookie it had not yet written is lost, as in a crash.
- **Direction:** find a way for the cookie jar to be on disk before loginwindow kills the network process. Candidates for `ofs-9q7`: flush soon after every cookie change (a debounced `flushCookiesToDisk` from the cookie store's change observer), which would also close the crash window; an earlier signal at logout start; keeping the network process from being killable. Measured, with its cost in writes, before it ships.
- Not chosen: accepting the crash window at logout and restart.

### 1Password: the SDK inside the app, Offstage's own approval per session and login, no waiting on a locked Mac, 60 s for a re-approval (`ofs-1t4.11`)
- **Decided by the user** (interview, 2026-12-26), taking the four recommended answers. Already decided on 2026-12-17 ("Credentials scope, with room for other password managers"): route A, DesktopAuth over the whole account, no service accounts, 1Password behind a credential-provider interface.
- **Rests on** spike 4 (`spikes/04-1password/README.md`; ad hoc 2026-12-23, Apple Development 2026-12-26, 6b004d4): the Go SDK as a cgo c-archive loads 1Password's IPC library ad hoc and under Apple Development signing with hardened runtime plus only `disable-library-validation`, by hand and under launchd, and across a rebuild. 1Password shows one floating panel per process naming the app, takes no focus, and no macOS prompt appears. Approval lapses after 10 idle minutes and ends when 1Password or the screen locks. One approval lasted 30 minutes of reads 2 minutes apart. A read started while the screen was locked never returned.
- **Build form:** the 1Password Go SDK is compiled into the app as a c-archive, as tested. There is no helper process. 1Password approves the app itself and its panel names Offstage. Go stays a build-only dependency.
- **Offstage's own approval:** the first time a Claude session wants a given login item, Offstage asks the person, showing the site and the item. That session may then reuse the item; a new session asks again (`ofs-ml8.8`). Until that prompt exists, only items on the person's allowlist can be filled. Every fill stays bound to the domain of the frame being filled.
- **Locked Mac:** a fill fails at once with a clear error ("the Mac is locked; try again after unlocking") and never waits on 1Password.
- **Re-approval:** when 1Password asks again (after 10 idle minutes or a 1Password lock), the fill waits up to 60 seconds for the person's Touch ID, then fails with "approve Offstage in 1Password" (`ofs-ml8.7` reports the wait).
- **Every SDK call gets its own deadline**, so no 1Password call can hang a tool (spike 4's locked-screen read).
- Not chosen: a separate helper process (another program for 1Password to approve, untested); asking once per item for all time, or once per project folder; waiting on a locked Mac; failing a re-approval at once.

### An app-wide active-app override only as a last resort, with the user's consent and in view; the inert scoped override is removed (`ofs-5uz.2`)
- **Decided by the user** (interview, 2026-12-26). The user's words on the fallback: "Only as a last resort but notify the user so they can skip it and if they choose to proceed, bring the window forward so the user can see it stealing focus."
- **Rests on** `ofs-5uz.1`: the scoped `_isActiveApp` override cannot be scoped, because AppKit asks once and never again. And on `ofs-5uz.3` (e0e024a): the NSEvent route works with no override at all, with 0 activations, deactivations, `active_outside_injection` and focus steals over `gate --repeat 5`.
- **No app-wide override in normal operation.** Input goes SPI, then NSEvent (live tabs), then script, as today.
- **Last resort:** only when every other input route fails for a step that needs it.
  - Offstage first tells the user, and the user can skip it. A skip goes back to the agent as a refusal.
  - If the user proceeds, the session's window comes forward first, so the focus change happens in view. Only then may the app take focus for that input.
  - The design and placement are in a new bead. A revealed, frontmost window may take input through the normal path, with no override at all; that bead finds out.
- **The inert scoped override is removed from the product.** It is private API that does nothing, since AppKit never asks it. The spike's measurement stays on record, and the gate stops re-measuring `answerCounts`.

### The screenshot detour stays on for videos and blank canvases (`ofs-5uz.26`)
- **Decided by the user** (interview, 2026-12-26), keeping the coordinator's default from `ofs-5uz.11` (3c46acb).
- A screenshot of a hidden page goes live in the parked window and is captured again when the hidden capture holds a video with no frame or a canvas that came out one flat colour. The page then returns to hidden by a view replacement.
- **Rests on** loopback fixtures on macOS 27.3: a hidden page misses canvases drawn in animation frames (2D and WebGL) and videos, and the detour takes 699-714 ms.
- **Accepted cost:** the return to hidden reloads the page, so state it held only in memory is lost and earlier refs go stale. A canvas that is meant to be one flat colour triggers the detour for nothing.
- Not chosen: videos only, with canvases marked as possibly blank; keeping the page live after the detour (no reload, but no suspension).

### Markdown read mode's size bar is measured without link targets (`ofs-5uz.5`)
- **Decided by the user** (interview, 2026-12-26). The bar's size item now reads: the markup, not counting link targets, is at most 1.3x text mode. Headings at or above 95%, every rendered link target present, and the spill are unchanged.
- **Rests on** `harness/tokens.zsh --mode markdown --fidelity` at 53b1cda on the 5 corpus pages. With targets, size over text mode was 1.575 (bbc), 2.018 (github), 1.849 (wikipedia), 1.290 (react) and 2.097 (mdn). Even written in their shortest form, the targets alone keep github, wikipedia and mdn above 1.3x (minimum 1.622, 1.755, 1.765). Without targets the markup is 1.108-1.279x, which meets the bar on 5 of 5.
- Not chosen: dropping link targets to meet 1.3x as first written (the agent could not follow links from a Markdown read); accepting the measured sizes with no bar.

### A launchd SIGTERM saves the stores and says no goodbye; the crash window is accepted (`ofs-285.10`)
- **Decided by the user** (interview, 2026-12-26), confirming the coordinator's defaults as built in 9605afa.
- **No goodbye on SIGTERM.** A rebuild, `launchctl kill` or a Homebrew upgrade is not the user quitting. Attached helpers see the link drop and reconnect at once, and launchd starts the app (the new build) on demand.
- **Crash and SIGKILL stay an accepted window.** No handler can run then, and WebKit's own write delay (1.97-2.09 s) bounds the loss to cookie changes from the last 2 s. A save after every cookie change was not built: it would shorten the window, not close it.
- **Rests on** the `sigterm` cookie-quit variant against the dev-signed app. With the handler, 5 of 5 runs passed all 19 checks and kept the cookie, which was 0.018-0.033 s old at the signal. With the handler call commented out, the cookie was kept 2 of 4 times.

### A timed-out page call that cannot be ended reloads a hidden page after 10 s (`ofs-zrb`)
- **Decided by the user** (interview, 2026-12-26), confirming the coordinator's defaults as built in 5c0578e.
- An abandoned call is ended from inside the page after Offstage's timeout. If the page is too busy for that, a hidden tab's view is replaced through the hosting switch's replacement path 10 s later, with every refusal of that path in force, and the agent is told on its next reply. A live tab's call is only recorded, never replaced.
- **Rests on** measurements on macOS 27.3: before the fix, a hidden page with a never-settling call held its process in the foreground for the whole 15 s watched. After it, the page was suspended 2.05-2.17 s after a 2 s timeout, in both worlds.
- **Accepted cost:** the reload loses state the page held only in memory.
- Not chosen: never reloading, which leaves the page awake until idle unload or close; a longer grace period.

## 2026-12-25

### One offstage window per session; defaults set by the coordinator (`ofs-ml8.2`)
- **Rests on** engine tests (`SessionWindowTests`, 9 tests) and the e2e case `invisibility/live-session-one-window` (3 of 3 in two rounds), on macOS 27.3. The user may change any default below.
- **One window per session.** It holds the session's live tab and that tab's live popups. An all-hidden session has no window, and hidden tabs stay windowless, since they must be to suspend.
  - The window keeps today's policy: a borderless `HostWindow` parked at (-30000, -30000), alpha 0 and click-through under `ParkedWindowGuard`, never key, sharing none, transient and ignoresCycle, ordered back only.
  - It is made by the first live view, kept open across a live-tab change, and closed with the last live view, when a tab closes, on unload and at quit.
  - Measured: 20 live-tab changes made 1 window; two live sessions list 2 windows, none on a display.
- **One view is shown: the frontmost.** A new view (a popup) enters at the front.
  - `showTab` and the NSEvent sender change the order by reordering subviews, which never navigates. The NSEvent sender brings its target to the front inside the injection scope, so a click on a covered opener lands on the opener.
  - Measured: covered views stay visible and render at about 60 fps, and showing one fires no `visibilitychange`. So a covered live popup or opener keeps rendering at full rate.
- **Changing the live tab never navigates the old tab.** The old tab and its popups leave the window in place: no navigation, page hidden, timers throttled, not suspended, with the reason given.
  - Cost: until replaced, such a page stays at the live footprint (about 70 MB against 14 MB suspended).
  - The replacement that lets it suspend comes from an explicit or session-level switch to hidden, which now also replaces hidden tabs whose view was live, or from tier 1 (`ofs-3jg.5`). Such a page is checked again on every switch to hidden until it is replaced, since what refused it may have ended.
  - This changes `ofs-3jg.3`'s session-level behaviour, which replaced the previous live tab, to meet this bead's acceptance (switching tabs leaves the navigation count unchanged).
- **Reparenting keeps the page.** 10 tab switches and 20 moves in and out of the window changed no navigation or load count, history, form value, JS state or scroll offset.
  - Spike 10's scroll loss on the first attach did not reproduce (26 of 26 attaches kept it). The position is still read before each attach and held while the rendering probe runs, as a guard that costs no time.
  - That read is Offstage's own script, not a page call: it opens no call and leaves the fill lock alone. It waits at most 1 s.
- **Credit in a shared window:** a child-window refusal or a window-level beep is credited to the page with the first responder, else to the view in front. Only counters and notices depend on it.
- **No reveal yet.** The reveal (`ofs-ml8.3`) changes only `SessionWindow.park`, and it must mark every view of the window revealed.

### Pages switch between hidden and live hosting at run time; defaults set by the coordinator (`ofs-3jg.3`)
- **Rests on** engine tests (`HostingSwitchTests`, 12 tests), the e2e case `idle-hosting-switch` (3 of 3 after the scroll fix below), the invisibility suite's two live cases and spikes/idle-transition, on macOS 27.3. The user may change any default below.
- **Hidden to live is in place.**
  - The same view moves into the parked `HostWindow`, with occlusion detection and hidden-page timer throttling off.
  - Measured: the page reports visible, at 59.8 to 62.5 fps by the switch's probe and 60 fps by the page's own count. The switch takes about 0.6 s, most of it the probe.
  - A probe below the bar (visible and 55 fps) is repeated after 400 ms. Only two short readings lead to a replacement made for live hosting.
  - Twice the first switch after a build read short. Once the retry passed in place (60.1 fps). Once the replacement read 0 fps too, and the page reached 38 fps a second later. A replacement has never been what fixed it, so the builder suggests replacing only when the page does not report visible. Left as built until a real page shows the need.
- **Live to hidden replaces the view.**
  - The new view has the same store and configuration and the same tab id. History comes back from `interactionState` (one navigation), then the scroll position.
  - The scroll position must hold for 500 ms, and it is applied again whenever it moves (up to 3 s). Found in my own verification: the e2e case failed 2 of 3 runs because WebKit put the restored page back at 0 about 50 to 60 ms after the switch read the position back right (4 of 5 engine runs, with or without `history.scrollRestoration = 'manual'`). With the hold the e2e case passed 3 of 3, and the switch takes 0.6 to 0.75 s instead of about 70 ms.
  - The old view is released and its process ends.
  - The new process was `suspended` 3.5 to 4.6 s after the switch. Web content footprint: 70 to 76 MB live, 13.5 to 13.9 MB hidden and suspended (WebKit's process snapshot, the status report's source).
  - Refs go stale as after a navigation. State a page holds only in memory (single-page-app state, edits the dirty-form check misses) is lost.
- **A replacement is refused, and the page goes hidden in place without suspension,** when:
  - a dialog is held, a file chooser is open, or the tab is a popup or has popups;
  - a navigation is running, or a fill waits for its submit;
  - the history holds a main-frame form POST (a POST that redirected to a GET counts), or any frame of the view posted a form (measured: a restored history sent an iframe's form again);
  - WebKit gives no state, or form fields changed and were not submitted.
  - Every check that does not read the page runs again right before the swap, with nothing awaited in between, together with a check that the page did not navigate or move in its history meanwhile. A dialog still held at the swap is dismissed with a fault log (`DialogDismissal.viewReplaced`); tests never reach it.
  - Cost: a page reached by post-redirect-get (a typical sign-in) is not suspended after it has been live. Whether a 303 target restores as a plain GET is not measured.
- **A switch is refused while a call into the page runs.** Calls that arrive during a switch wait for it.
- **At most one live page per session, with one exception:** a live page's popups are live with it, since they share its process and opener link (the gate's live popup cell needs this). They return to hidden with their opener, in place, so neither suspends until the popups close.
- **Session level:** live makes the named (or newest) tab live, and each later tab becomes the live one. Hidden returns every tab. `--dev-hosting live` names the session's current tab.
- **Nothing in the product goes live on its own yet.** The triggers are later beads.

### The NSEvent input route ships without an override; defaults set by the coordinator (`ofs-5uz.3`)
- **Rests on** engine tests (`NSEventInputTests`, 15 tests) and the in-app gate on macOS 27.3. Gate results: `20261225T171230Z-quick-bundle` and `20261225T171346Z-repeat-bundle` (`--with-nsevent`, 5 cells × 5 reps green, 0 flaky). The user may change any default below.
- **Order SPI, then NSEvent, then script, with NSEvent only for a tab hosted live.**
  - NSEvents go to the tab's own `HostWindow` through `sendEvent`, each send inside `ActiveAppOverride.injecting`.
  - A hidden-hosted tab has no window. That is a route gap before anything is sent, and automatic mode goes to script.
  - The sender checks again before each send. A tab rehosted hidden, or a web view marked revealed, is a route gap before any span opens.
  - No window is made, ordered in, revealed or made key for the route. A window per session stays `ofs-ml8.2`.
- **No override and no web view subclass.**
  - The host window can never become key.
  - A click lands with WebKit's own `acceptsFirstMouse` answer (no). Keys land with `makeFirstResponder` alone.
  - Over `--repeat 5`: the window was never key and the app never active. Activations, deactivations, active_outside_injection, own_windows_on_display, frontmost_changes and focus steals were all 0.
  - So `ofs-5uz.1`'s acceptsFirstMouse lead is not needed in the product.
- **The injection scope no longer refuses because the override is not installed.** It refuses only off the main thread and while a session is revealed. The router also rules NSEvent out during a reveal.
- **Actions:**
  - click: the point route's guards; a covered element is a miss; never a `<select>` or a control that opens a menu.
  - press: keys and chords through a US key map. Meta with c, x, v, q, w, h, m, `, comma, Tab or Space is refused.
  - fill: per key, printable ASCII only, read back and verified, one retry.
  - scroll: one wheel event at the target's point.
- **Meta chords (measured):**
  - The page sees each as a trusted key with `metaKey`. WebKit's key bindings act on line moves and deletes.
  - An unbound chord changes nothing in the page or the app. WebKit hands it back to AppKit, and Offstage has no main menu and no key window, so `Meta+A` selects nothing.
  - A main menu added later needs its key equivalents in the refused list.
- **Route gaps:**
  - hover: WebKit ignores mouse moves in a window that is not key (measured). Hover stays on SPI, then script.
  - select.
  - paste-style fills: declined to script's editing command. Offstage never uses the pasteboard.
  - date, time, colour and range fields; fields in frames; text outside printable ASCII.
- **SPI rules out chords,** which it used to type literally.
- **Wheel events** come from a copied mouse-moved `CGEvent` retyped as a scroll wheel event, never posted. `CGEventCreateScrollWheelEvent2` gave an event with no window.
- **Dev pin and gate.**
  - `offstage-mcp --dev-input-route` pins one Claude session's route, in dev builds only. `harness/e2e.zsh --route` uses it.
  - The in-app gate's injection link is removed. Its NSEvent cells now drive the product's route (`production-nsevent`), including a dwell variant that dwells hidden, then goes live.
- **Coordinator's call on the acceptance:**
  - `ofs-5uz.3` is closed with its acceptance narrowed.
  - The e2e run (`--suite act --route nsevent` with click, fill, press and scroll cases) waits for the MCP click, fill and press tools (`ofs-vhe.18`/`.19`/`.20`) and is filed as a follow-up.
  - Hover on this route is a measured gap, not a pass.
- **For `ofs-5uz.2`:**
  - The measurements support its default: no app-global override is needed.
  - "NSEvent only while no session is revealed" already holds, through the scope and the router.
  - The scoped override stays installed but inert. **Needs the user:** whether to remove that install.

### The active-app override cannot be scoped; coordinator's defaults until the user rules on `ofs-5uz.2` (`ofs-5uz.1`)
- **Rests on** measurements in the signed app on macOS 27.3: `harness/gate.zsh --target app --with-nsevent`, results `20261225T150143Z-quick-bundle` and `20261225T150243Z-repeat-bundle`. `ofs-5uz.2` stays the user's decision. **Needs the user:** the bead closure and the provisional default below.
- **AppKit asks `_isActiveApp` once per process, at launch, and keeps the answer.**
  - The product's override is added to `OffstageApplication` before the application object exists. It answers yes only inside `ActiveAppOverride.injecting`.
  - Before the gate sent any input, it had already been asked once and had given AppKit's own answer (`activeAppOverrideBeforeCells`).
  - It was never asked again over 475 injection spans. Those spans read `NSApp.isActive`, made the window key, made the web view first responder and sent mouse and key events (`answeredYes` 0, `answeredOriginal` 1).
  - `NSApp.isActive` read false inside every span, and no NSEvent click or key reached the page.
  - So an override takes effect only by answering yes at that one launch read, which makes the app active for the whole process.
- **`ofs-5uz.1`'s acceptance is not met as written, and cannot be on 27.3.**
  - The in-app nsevent cells (`offscreen/nsevent-key`, `offscreen-noocclusion/nsevent-key`, `offscreen/nsevent-key/dwell`) failed 5 of 5 in the repeat run, so the F2/G2-equivalent trials fail.
  - The rest held in every run: production-spi cells green, 0 focus steals, 0 visible windows, and `activations`, `deactivations` and `active_outside_injection` all 0.
  - **Coordinator's call:** close `ofs-5uz.1` as answered, since its question was whether scoping works. Move the green nsevent cells and the F2/G2 trials to `ofs-5uz.3`. Move "a revealed window becomes key only on the person's click" to a sitting bead.
- **What ships from `ofs-5uz.1`:**
  - The scoped override stays installed but inert. The in-app gate re-measures `answerCounts` on every run, so a macOS that asks again shows up.
  - `ActiveAppOverride.injecting` stays as the one gate around NSEvent injection. It runs only on the main thread, is depth-counted, and opens the counters' `.injection` attribution for exactly its span.
  - The scope refuses while any session is revealed, so an injection never makes a revealed window key.
  - New counter: `deactivations` (didResignActive), which the gate judges at 0.
- **Provisional default for `ofs-5uz.2` (the user may change it):**
  - No app-global override ships, which is the option the bead recommends.
  - Its fallback ("NSEvent only while no session window is revealed") cannot be built on the override, because AppKit never asks again. It can be built without one: the injection scope already refuses during a reveal.
  - The NSEvent route will use the lead below if `ofs-5uz.3` confirms it in the product with repeated runs. If the lead does not hold up, the NSEvent route stays off and input stays SPI, then script.
- **A lead for `ofs-5uz.3`, not a measurement anything rests on yet:**
  - It comes from one run of a gate-only change, since reverted. The results are kept in `harness/results/gate/experiments/20261225T142614Z-acceptsfirstmouse/`.
  - The change made the gate's web view answer the public `acceptsFirstMouse(for:)` with true, with no override in effect.
  - NSEvent clicks, typing, popups, file choosers, one-time codes and confirms all landed as trusted events in the app's offscreen window.
  - The window never became key and the app never became active.
  - Hover failed through both `mouseMoved` and `_simulateMouseMove:`, so hover stays on the SPI route.

### Native UI surfaces: answered by policy and reported, defaults set by the coordinator (`ofs-5uz.15`)
- **Rests on** measurements on macOS 27.3 (`NativeSurfaceTests`, which print `NATIVE-UI-RECORD`) and the existing page policies. No new user decision. Details and the full table are in `docs/architecture.md`, "Native UI surfaces (ofs-5uz.15)".
- **Every native surface a hidden page can raise reaches a delegate method, an SPI observer or a SPIGuard gate,** and each answer is reported.
  - It becomes a `surfaceRefused` page notice tied to its tab and frame, on the next reply that takes notices.
  - The notice is in Offstage's words. Page text (origins, realms, hosts, accepted types, the leave-warning message) goes only in the untrusted block.
  - Repeats before a reply merge into one notice with a count. Counters stay in `app.suppression`, which gains `print_operations`.
  - A refusal with no view to go by (WebKit's DOM paste context menu) is tied to the one tab with a page call open or ended within 2 s, and the notice says it was matched by timing. With no such tab or several, it is counted as unattributed and never guessed.
- **File choosers are cancelled and reported.** They are cancelled at once, as Cancel would, with no panel. The notice names several-file or folder selection and says uploads are not supported yet. `FileChooserPolicy.decide(isRevealed:)` is the seam for upload (`ofs-xqd.6`) and for a revealed session (`ofs-ml8.3`).
- **Pickers are refused, and the color picker before WebKit builds it.** Select menus, date and time pickers, color pickers and datalist suggestions stay hidden as before, and every refusal is now reported with what to use instead (fill).
  - In a hidden session, the color picker is refused before it is built, through the guarded `popups.picker-requests` gate. Measured: a color `showPicker()` made WebKit create the shared `NSColorPanel` before the popover gate could swallow the popover.
  - A missing menu gate stays a capability error (`ofs-b29`).
- **HTTP sign-in gets no credentials; the challenge is cancelled.** This covers Basic, Digest, NTLM, Negotiate and any other password scheme. The page shows the server's own 401. The notice says HTTP sign-in is not supported in v1 (feature-priorities: Later, through 1Password).
  - **Changed from the coordinator's first default** (continue without credentials): rejecting the protection space made the network stack send each request twice, a POST included. Cancel sends it once.
  - Offstage looks up no stored credential. A test fails if any Offstage source calls a keychain or credential-storage API, so a later feature that needs the keychain must lift that guard on purpose.
  - A closed tab's view keeps a stand-in delegate that answers the same way, so no challenge falls back to WebKit's default handling.
  - **Not measured:** whether WebKit's network process answers from a stored credential, or from one in the URL, before asking Offstage. Measuring it means seeding a credential, which is keychain work.
- **Client-certificate requests get no certificate** (the protection space is rejected). Offstage's own answer is measured with a constructed challenge. What the network stack does next is not measured: it needs a TLS identity. Until it is, cancel stays the alternative.
- **Server trust keeps default handling,** unchanged. Self-signed LAN hosts are `ofs-1t4.18`.
- **`window.print()` never prints.** The request is completed at once through WebKit's private print callback (`dialogs.print`) and reported.
  - Measured: with the callback withheld, WebKit completes the request itself and runs no print operation.
  - `PrintGate`, a public-API backstop that refuses every print operation and print panel in the process, is installed with the first web view. It refused nothing in any run.
  - This holds for a revealed session too, until the reveal work (`ofs-ml8.3`) decides whether a person may print there.
- **beforeunload still never blocks,** and each warning on an agent navigation or reload is reported, with the page's message in the untrusted block. Closing a tab detaches the UI delegate first, so the page's handler does not run there.
- **Also added:** form validation bubbles are kept off the screen and reported. Storage-access requests are refused without WebKit's prompt and reported. Element fullscreen is off by preference.
- **Not probed, by the user's safety rules:** fullscreen (the preference is only read), getUserMedia, geolocation, WebAuthn and passkeys, and notification prompts.

### Input gate on production code: defaults set by the coordinator (`ofs-vhe.21`)
- **Rests on** the bead's acceptance and the gate runs of 2026-12-25 on macOS 27.3 (`harness/results/gate/`). No new user decision. Details are in `harness/gate/README.md` and `docs/architecture.md`.
- **`harness/gate.zsh --target app` drives the product.** Each cell uses the app's own `WebKitEngine`, made for the run, through a dev-signed JSON link (`DevGateProduct`).
  - Sessions use the product's hosting modes, `hidden` and `live`.
  - Targets are refs from the product's own snapshot read.
  - Input goes through `WebKitEngine.perform`: the actionability checks, then the input router pinned to the SPI route for that engine only, then the production SPI driver. The gate's own SPI wrapper is used in no product cell, and any use fails the cell.
- **Steps pass on the product's policies, not the spike's.**
  - A file chooser is refused and counted.
  - A popup becomes one tab of the session, hosted like it (no window when hidden; the product's own host window when live).
  - A confirm is held and answered through the dialog path. An alert is accepted at once.
  - A one-time code is one per-key fill.
  - A select is chosen through the menu gate, with no menu opened.
  - Every cell also needs 0 focus steals and 0 visible windows.
- **The red proof stays inside the run.** `OFFSTAGE_SPI_DISABLE` travels in the request and applies to the run's engine only, never to the process-wide SPI registry or the app's launch environment.
- **The spike's `offscreen` mode (occlusion on) and the nsevent route have no product equivalent.** They stay in the binary target, which remains the regression check for spike 1's drivers. A live page never suspends, so only `hidden` has a dwell cell.
- **A hard unload ends the shared network process only when no engine in the process has a page loaded.** Before, an engine checked only its own sessions, so the gate's second engine (or a test's) could end the network process under another engine's pages. This is a bug fix in line with the existing rule.

### Text entry: defaults set by the coordinator, with measured changes (`ofs-vhe.11`)
- **Rests on** measurements on macOS 27.3 (`TextEntryMeasureTests`, `TextEntryTests`). Details are in `docs/architecture.md`, "Text entry (ofs-vhe.11)". The user confirmed all four points marked below (interview, 2026-12-26, `ofs-vhe.36`).
- **Modes.** A fill is automatic (the default), paste-style or per-key.
  - Paste-style is one insertion.
    - On the SPI route it is the SPI text input (`insertFromPaste`, with no paste event and no pasteboard).
    - On the script route it is `execCommand('insertText')` from the private world, with trusted input events. Its route label is `script-editing` (reply `js-edit`).
  - Per-key is one key press per character. The script route cannot type per key, so without the key press a per-key fill has no input route. It is never pasted instead.
- **Per-key text is printable ASCII only (U+0020 to U+007E), not Latin-1.** WebKit's key press refused all 96 Latin-1 characters from U+00A0 to U+00FF (é, ñ, ß) and typed nothing.
  - Other text is refused before anything is typed: invalidRequest "per-key entry unsupported for this text", with the field unchanged.
  - Accented text goes in paste-style.
  - Press uses the same range, plus a line break.
- **Per-key entry runs in the main frame only.** WebKit's key press goes to the main frame's document even when a frame's field has the focus (measured: the keys landed on the main page's body).
  - A per-key fill into a field inside a frame fails with no input route before anything is typed.
  - In automatic mode, inside a frame: a one-time-code field is pasted, a group has no input route, and nothing is retried per key.
- **Key guard.** The focus is checked before each key. While Offstage types per key, its private world cancels any of its keys that reaches another element.
  - Measured: without the guard, a page that moves the focus inside a key's keydown handler gets that key in the new element, a secret's character included.
  - Page window listeners added before the guard still see a key first.
  - A page's own `execCommand` edit of another element during the entry is cancelled too (accepted).
- **WebKit's text substitutions are off in Offstage's process (confirmed by the user, 2026-12-26).** With the Mac's smart quotes on, per-key `"` arrived as `”`, and the user's own text replacements could expand inside what the agent types.
  - Quote and dash substitution, text replacement and spelling correction are off for Offstage alone. This uses registered defaults plus in-process notifications; the user's own settings are untouched.
  - A person typing in a session they took over also gets no substitutions.
  - Guarded by the per-key ASCII test and a check that the switch is on. Untested on a text checker that started before the switch.
- **Automatic** is paste-style, except:
  - a one-time-code field (autocomplete=one-time-code, at most 12 characters) or group (4 or more adjacent one-character inputs of one form) in the main frame is typed per key from the first box;
  - an append to editable content is typed per key after the content.
- **Verification.** The value is read back in the private world: the text when replacing, or the old value plus the text when appending. A secret is compared there, and only match or no-match comes out.
- **A field that cannot be read back is unverified, not failed (confirmed by the user, 2026-12-26).** This covers a page that replaced the field, or that navigated or removed its frame right after the input.
  - The outcome gives the reason.
  - A secret fill reports "filled, not verified" instead of "filled".
  - Failing it instead was rejected: a one-time-code widget that submits itself after the last digit would then report an accepted code as a failure.
- **Retry.** In automatic mode, a paste-style mismatch is emptied and typed per key once.
  - Emptying is select, then `execCommand('delete')`, tried twice, with no paste and no clipboard.
  - No retry when:
    - the text cannot be typed per key;
    - the key press is missing;
    - the field is in a frame;
    - the fill ran on the script route;
    - maxlength explains the difference;
    - the field takes a fixed-form value;
    - the fill appends (emptying would lose the old value; confirmed by the user, 2026-12-26).
  - An explicit paste-style fill never retries. An explicit per-key fill retries once, unless the focus left.
- **A secret retries the same way (confirmed by the user, 2026-12-26).** Both entries go by the SPI route into the same field, so the secret reaches the page by one route only. A paste-blocking password field takes it on the retry.
- **Outcome.** The entry used, whether it was verified, the target, the no-retry reason and the unreadable reason.
  - An ordinary mismatch is not an error. It reports the shown value as page text, in the untrusted block only.
  - A secret mismatch fails with "fill failed: value not accepted".
  - A secret that maxlength would cut is refused before typing, except into a one-time-code group's boxes, where the group's size is the limit.

### Actionability checks: defaults set by the coordinator (`ofs-vhe.13`)
- **Rests on** docs/feature-priorities.md ("Actionability checks": v1, slimmed: visible, enabled and hit target, at most 5 s, naming the cover), Playwright's actionability table, and the stable check (`ofs-vhe.4`). No new user decision. Details are in `docs/architecture.md`, "Actionability (ofs-vhe.13)".
- **Checks per action.**
  - Click: visible, stable, enabled, receives events (the point route's hit test and guard).
  - Hover: visible, stable, receives events.
  - Fill: visible, enabled, editable.
  - Select: visible, enabled.
  - A key press at an element with a WebKit node id checks nothing beyond resolving. Without a node id, the route clicks first, so the press gets the click's checks.
  - Scroll: none.
  - No animation frames: a hidden page renders none.
- **How they are judged.** In Offstage's private world, on the element the ref names now, in one page call.
  - Visible: a box with area, and computed visibility not hidden. Opacity 0 counts as visible, and so does out of view (the point route scrolls).
  - Enabled: not `:disabled` (including a disabled fieldset, outside its first legend), and no `aria-disabled="true"` on the element or an ancestor. The reader's element state and the script route use the same definition.
  - Editable: enabled, and neither `readonly` nor `aria-readonly="true"` (on the element or its editing host). A fill at an element that can never take typing fails at once as an invalid request.
  - A uid line the read's join did not reach cannot be judged live. Offstage judges it from the read's JSON by the same rules. Such a finding fails at once ("as the read describes it"), because waiting cannot change the read.
- **Waiting.** Up to 5 s, or the action's timeout if that comes sooner. The 5 s is part of the timeout, never added to it.
  - Retried: not visible (no box, out of view, hidden), moving, disabled, read-only, covered, intercepted.
  - Failed at once:
    - clipped;
    - stale refs;
    - identity mismatch;
    - unreachable;
    - frame unmapped;
    - the menu gate;
    - capability errors;
    - invalid requests;
    - a stable check the page did not answer;
    - findings judged from the read.
  - Pauses: 0, 20, 100, 100 and 500 ms, then every 500 ms. Each pass checks again from the start.
  - Click and hover run the stable check inside the action, before the hit test. It gets what is left of the 5 s, but at least about 1 s. So a pass started just before the 5 s mark ends up to about 1 s after it (about 3.25 s without the timer lease), and never after the action's deadline.
- **Target resolution.** A role or text target resolves once per action, before the checks.
- **One implementation for both routes.** The checks and the wait sit in one place, before input.
  - The script route's disabled and read-only refusals use the same rules, and stay as a guard at dispatch.
  - A refusal never moves the action to another route.
  - Secret actions get the same checks and wait. Their failures are reduced to "target not actionable".
- **The failure.** `notActionable` names the check that failed last, how long the action waited, and the ref. For covered or intercepted, it also names the cover.
  - Offstage's own text (error descriptions, a reply's trusted lines) names a cover only by a WAI-ARIA role and an HTML tag from fixed lists, else "element" or "custom element". It never gives the cover's name or id, for example "covered by dialog (div)".
  - The cover's role, name and tag#id appear only in the reply's untrusted page block.
  - An action that waited and then landed says how long it waited.
- **Cost.** About 0.27 s per click on a still, uncovered element (median, both routes), nearly all of it the stable check's 250 ms span. On the corpus, the whole click went from 10–35 ms to 292–309 ms; hits are unchanged (spi 98/100, js 100/100).
- **The ref oracle** runs the checks once with no wait, so a covered sample costs one pass instead of 5 s and its numbers stay comparable with earlier runs.
- **Not taken:**
  - waiting for a role or text target to appear (that is the wait tool's job, `ofs-vhe.20`), or re-resolving it mid-wait;
  - a force option that skips the checks;
  - stability judged by animation frames;
  - moving to the script route after a refusal;
  - ending the last pass early to stay inside 5 s, which would cut the real wait for click and hover to about 4 s.

## 2026-12-24

### Targeting by role and name, or text: defaults set by the coordinator (`ofs-vhe.12`)
- **Rests on** docs/feature-priorities.md §5 (role or text locators in most scripts; accepted by `click` and `fill`). No new user decision. Details are in `docs/architecture.md`, "Targeting (ofs-vhe.12)".
- **Targets.** An action takes a ref, a role with an optional name, or text, and every action with a target accepts all three. Role and name follow Playwright's `getByRole` and text its `getByText`, which agents already know. They are matched against the same lines, roles and shown names the agent sees in a snapshot read.
- **Roles and names.**
  - The role is the snapshot's ARIA word, compared exactly. The snapshot already uses the ARIA names, so nothing is mapped except `image` for `img`.
  - Names and text match as case-insensitive substrings after collapsing whitespace. `exact` means the whole string, case-sensitive.
  - An empty name or text is refused (leave the name out to match every element with that role). `exact: false` is the default and is accepted anywhere.
  - The shown name is used, never the reader script's alternative name.
- **Text.** Matches text lines, names, and a clickable element's inline text.
  - Only the innermost of nested matches counts, as in `getByText`.
  - Text inside an element with a ref stands for that element. Text inside none fails and is never clicked at a bare point.
- **Freshness.** A role or text target resolves against a new read, which becomes the held read. Page changes since the agent's last read are seen, as with Playwright's live locators.
  - Cost measured on the local corpus (debug build): about 225 to 245 ms on Wikipedia (5,713 lines), under 50 ms on the other four pages.
  - Refs from earlier reads, uid and script refs alike, stay valid while their element is still in the page.
- **Strict.** More than one actionable match fails before anything is sent, listing up to 10 candidates with their refs and the total. Candidate names appear only inside the untrusted block. No match fails with its own error, which quotes only the agent's query. Content the read leaves out (hidden, clipped away entirely) cannot be matched.
- **Incomplete reads.** Frames the read could not reach and missing engine features do not block a unique match. The resolved target, the ambiguous error and the not-found error each say the read was incomplete. None of the five corpus pages leaves a frame out.
- **Resolution.** It happens once per action, before routing (`ofs-vhe.13` adds retries). The router sees a ref, and the outcome names it.
- **Not taken:**
  - regular-expression names;
  - an nth or first option (the agent targets a candidate by ref);
  - counting matches that cannot be acted on toward ambiguity;
  - refusing on an incomplete read.

### Input router: defaults set by the coordinator (`ofs-vhe.10`)
- **Rests on** native-app-research §4 (SPI, then NSEvent, then script events as the floor) and the script route's defaults (below). No new user decision. Details are in `docs/architecture.md`, "Input router (ofs-vhe.10)".
- **Order.** SPI, then script; NSEvent joins between them in M5 (`ofs-5uz.3`). A route the capability record rules out for the action (a missing interaction feature, text extraction off, a key press or node id on the script route) is skipped without being listed as a failure. With no route left the action fails before anything is sent, naming each route's reason.
- **When an action moves to the next route.** Only when the running route reported a typed gap and threw that very error (redaction aside), or timed out, and in either case had sent the page no input. The gaps are: a feature missing at run time, WebKit refusing the interaction call, and a target the route cannot address (the SPI route fills and selects only by WebKit node id). Scrolling the target into view does not count as input. The next route gets only what is left of the action's timeout.
- **Everything else is the answer.** `targetRefused` for any reason (a script click after "covered" would click through the cover), the menu gate's refusal, the script route's own refusals, `invalidRequest`, `actionFailed`, stale refs, dialogs, the fill lock, and any timeout after input was sent (no double clicks or double typing).
- **Secret-carrying actions never move to another route.** A secret reaches one route only. Alternative not taken: let them move when the secret never left Offstage.
- **Forced routes never fall through.** `harness/refs.zsh --route spi` and the reader bar pin the SPI route, so they measure it alone. `harness/e2e.zsh --route` is refused until it can reach the running app's router (`ofs-vhe.18`).
- **The SPI route's fill or select at an element with no node id** is now `capabilityUnavailable(gap: .notOnRoute(.spi))` instead of `invalidRequest`, so it can move to the script route.
- **Replies name the route that ran and any route that failed first,** for example `input: js (script events; the page sees them as untrusted input); spi failed first: WebKit refused the interaction before anything reached the page`.

### DOM paste: defaults set by the coordinator (`ofs-vhe.34`)
- **The hazard.** A page's `navigator.clipboard.read` or `readText` after any Offstage click, key press or evaluate call asks the app for paste access. On macOS WebKit answers by popping up a one-item native "Paste" menu at the pointer. No delegate is asked first. Measured with the guard off on macOS 27.3: one click made one menu call. Before this change nothing stopped such a menu reaching the user's screen.
- **Two layers; either one is enough.**
  - **Requests off.** WebKit's internal feature `DOMPasteAccessRequestsEnabled` is switched off on every web view through guarded SPI (`permissions.dom-paste-requests-off`). That covers tabs and popups in the engine's factory, and the launch probe's own web view. Both calls then reject with `NotAllowedError` before the app is asked, and no menu is built.
  - **Menu backstop.** A process-wide backstop on `+[NSMenu popUpContextMenu:withEvent:forView:]` and its `withFont:` variant refuses any context menu for a hidden session's view or for no view. The refusal looks to WebKit like a dismissal: the menu's delegate is told it closed, which is how WebKit denies. Each refusal is counted. Other menus, the menubar's included, pass untouched.
- **Context menus with no view are refused for every session.** WebKit gives no view for a windowless web view, and Offstage's own UI never shows a context menu without one.
- **Fails closed only with neither layer.** Offstage then makes no web view.
  - If the switch is missing, the backstop stands alone, and the missing feature shows in `--capabilities` and on the menubar icon.
  - A backstop refusal while the switch is on also marks the icon, since something got past the switch.
- **M7:** `ClipboardReadPolicy` has only `refuse` until a person can take a session over. A person's paste would need the switch on for that session's web views, and the session revealed. Any menu for a person that M7 adds must be popped up against a view, or be given an explicit exemption in the backstop.

### Reader bar: BBC's consent banner is cleared there too, and the census hit test sees into shadow roots
- **Decision (user), on `ofs-vhe.6` and `ofs-vhe.33`:** two follow-ups to "Reader bar: items 3 to 5 judged on reachable lines, matched by element" (below).
  - **BBC:** the reader bar clears BBC's Sourcepoint consent banner before measuring, as the ref-click oracle does ("Ref-click oracle: BBC's consent overlay is cleared before sampling", below). The rule about lines failing Playwright's own hit test then applies on BBC like on every other page, with no exception.
  - **Shadow roots:** the census hit test (item 2's, and the one that leaves lines out of items 3 to 5) looks inside open shadow roots instead of stopping at the shadow host.
- **Why it came up** (638d8c7, results ef72644):
  - Under the banner, no line of either reader passes a hit test on BBC: the banner covers the whole viewport. Read strictly, the rule would leave all 120 of BBC's lines out and judge nothing. The build had instead skipped the hit test on BBC, following the 116/116 the ruling quoted.
  - The document's `elementFromPoint` stops at a shadow host. 15 of MDN's lines on `mdn-*` components (and the fixture's `fx-*` lines) failed the hit test because of how it works, not because a pointer can't reach them. MDN passed items 3 to 5 at 141/141 either way.
- **Options offered:**
  - BBC: keep the exception (recommended); clear the banner in the reader bar too; leave BBC out of items 3 to 5. The user chose clearing the banner.
  - Shadow roots: look inside (recommended); accept as a known gap. The user chose looking inside.
- **Effect:**
  - BBC's prep step in `harness/corpus/pages.json` also applies to `harness/reader-bar.zsh`, on both the production and the Playwright side. The exception in `BarReachable.swift` goes.
  - The census hit test is shadow-aware. Item 2 and items 3 to 5 are rerun on the 5 corpus pages and the fixture, with the previous numbers reported beside the new ones.
  - `ofs-vhe.6` closes when the rerun meets the bar.

### Clipboard block: defaults set by the coordinator (`ofs-vhe.32`)
- **Where the block sits.** From WebKit's source, the web content process cannot reach the pasteboard: its sandbox denies the pasteboard service. Every page write is a synchronous message to `WebPasteboardProxy` in Offstage's own process, which writes through public `NSPasteboard` methods on a pasteboard it gets by name. So `SPIGuard.PasteboardGate` redirects the general, Find, font and ruler names to private pasteboards for the whole process, before the first web view and at launch. A backstop drops any write that still reaches a system pasteboard. The drag pasteboard is not redirected. The gate uses public API only.
- **What pages see:** the write goes through. Promises resolve and copy handlers commit, so page flows continue. The private pasteboards are emptied once read.
- **Attribution is by timing,** because WebKit doesn't say which page wrote.
  - A session is a possible writer while it has a page call open, for 15 s after one ends, and for 2 s after its last page closes. Live sessions always count.
  - A write that only one session could have made goes to it. A write several could have made is withheld from all of them, and each is told. A write no session could have made is logged and dropped.
  - Sessions working in turn may therefore lose each other's copies: a known limitation (`ofs-vhe.35` measures whether reads can be narrowed).
- **Delivery and limits:**
  - Writes made during an action come back on its outcome. Others come on the session's next reply.
  - Text is redacted whole, then cut at 100,000 characters. Other types are named and sized only: at most 20 per write, with names cut at 120 characters.
  - Over 2,000 characters in one reply, the text spills to a file, with a 200-character preview.
  - At most 20 held writes per reply. Undelivered writes are kept for 600 s.
- **Fails closed:** when the gate is not protecting, Offstage opens no page and refuses every page call, and the menubar icon shows the problem.
- **M7:** `ClipboardPolicy` has only `captureForAgent` until a person can take a session over. A deliberate copy from Offstage's own UI must go through a named gate entry, never by relaxing the redirect.
- **Reads are unchanged.** Pages read the private, empty pasteboard. WebKit's native Paste menu for DOM paste requests is a separate hazard (`ofs-vhe.34`; see "DOM paste: defaults set by the coordinator").

### Clipboard: hidden pages never change the system clipboard; what they tried to copy goes to the agent
- **Decision (user):** a hidden session's pages are blocked from modifying the system clipboard. What a page tried to put there is sent back to the agent for review instead.
- **Why it came up** (`ofs-vhe.9`'s analysis): every Offstage click carries a user gesture, by any route (SPI, script, and `evaluate`'s call). A gesture is what lets a page's code write the clipboard: a "copy" button, or a hostile page replacing what the person last copied. Nothing blocked it, and it was never probed, because a probe would overwrite the user's real clipboard.
- **Options offered:**
  - block while hidden, allowing copy when the person takes a session over in its window (recommended);
  - allow, with the reply saying so;
  - allow as today.
  
  The user chose blocking with the contents returned to the agent.
- **Effect:** a new task blocks clipboard writes from hidden pages on every route. The attempted contents go into the reply's untrusted page-content block, under the response contract: redacted, and spilled to a file when large. Tests must never write the real clipboard.

### Script input route: defaults set by the coordinator (`ofs-vhe.9`)
- **Rests on** native-app-research §4 (route 3, untrusted script events as the floor). No new user decision. Measurements are in `docs/architecture.md`, "Script input route".
- **Defaults:**
  - **Text: the element's own value setter plus untrusted events, not `execCommand('insertText')`.** `execCommand` produces trusted `beforeinput` and `input`, so it would mix trusted events into a route labelled untrusted. It is noted for `ofs-vhe.11` as the paste-style candidate, under its own route label.
  - **Press is refused on the script route** (`capabilityUnavailable`), because synthetic keys type nothing and move no focus.
  - **The script route never clicks a select or a picker input** (file, color and the date and time types). Select goes by value or label; fill takes fixed-form values.
  - **maxlength:** ordinary text is cut as a keyboard would cut it, and the outcome says how much was left out. A secret that would be cut is refused.
  - **Disabled targets** (`:disabled`, or `aria-disabled` on the element or an ancestor) are refused for click, fill and select. Hover is allowed.
  - **Until the router (`ofs-vhe.10`),** a missing interaction SPI quietly selects the script route, and every outcome names its route (`ActionRoute`). `targetRefused` and the menu gate's refusal are never retried by script. The router keeps both rules (see "Input router: defaults set by the coordinator").
  - **File choosers are cancelled explicitly and counted** (`TabUIDelegate`), with no agent notice until `ofs-5uz.15`.
  - **A fill at a ref inside a rich-text editor** edits that element's contents, while the editing host takes the focus and the events.

### Ref-click oracle: BBC's consent overlay is cleared before sampling
- **Decision (user), on `ofs-vhe.31`:** the ref-click oracle clears BBC's cookie-consent overlay before sampling. This is a preparation step listed for that corpus page, so BBC's 20 samples are real clicks and the 95% gate (`ref_hit_pages_below_95`) keeps its meaning: refs that click the right element.
  - Refusals of covered elements stay tested by the fixture pages: the covered button, the parent overlay over a frame, and the guards.
  - The run with the overlay left up is still made and reported for information, but not gated.
- **Evidence** (`harness/refs.zsh --corpus local --sample 20 --seed 1 --route spi`, at 157c076):
  - With clicks at refs on the point route (`ofs-vhe.8`), four pages pass: Wikipedia 20/20, React 20/20, GitHub 19/20 and MDN 19/20.
  - BBC is 2/20. All 18 other samples were refused as covered by the same element, the Sourcepoint consent iframe (fixed, z-index 2147483647, covering the whole viewport). Nothing clicked through it and no sample missed.
  - With refusals left out, BBC is 2/2 and the corpus is 80/82.
- **Not chosen:**
  - counting a refusal confirmed by the oracle's own hit test as correct (BBC would pass on 2 real clicks);
  - judging only the clicks that went out, with a floor;
  - keeping the rule with BBC as a known gap.
- **Effect:**
  - `harness/thresholds.json`'s description of `ref_hit_pages_below_95` is rewritten for the point route and this ruling.
  - `ofs-vhe.8` gets the preparation step and a rerun, then closes.

### Reader bar: items 3 to 5 judged on reachable lines, matched by element
- **Decision (user), on `ofs-vhe.30`:** amends the Reader bar (entry "Reader: WebKit text extraction…", 2026-12-23). Items 3 to 5 (coverage, names, roles) are judged on reachable lines, with lines matched by element.
  - Playwright lines that Playwright itself finds unrendered, or that fail its own hit test, are left out of those three items.
  - Items 1, 2 and 6 are unchanged.
- **Evidence** (`harness/reader-bar.zsh` on the production read, at 37cb8f2):
  - Wikipedia, React, MDN and the ARIA fixture pass every item.
  - **GitHub coverage was 277/289 (95.8%).** The 12 missing Playwright links are exactly 12 of Playwright's own 16 hit-test failures: 11 links clipped by an overflow ancestor (truncated commit messages) and a visually hidden "Skip to content". No pointer reaches any of them.
  - **BBC coverage and roles missed (96.7% and 94.0%).** Playwright lists 4 links it finds unrendered, production lists their images instead (item 1 forbids unrendered lines), and URL-fallback matching then mispaired the lines.
  - Judged on reachable lines and matched by element, GitHub is 277/277 and BBC 116/116 on coverage, names and roles.
- **Not chosen:**
  - keeping the bar with the misses as known gaps;
  - turning clipped content on, which reverses the user's setting and makes MDN miss instead.
- **Effect:** `harness/reader-bar.zsh` judges items 3 to 5 this way. `ofs-vhe.6` is rerun on the production read, then closes.
- **Amended, 2026-12-24 (`ofs-vhe.6`, `ofs-vhe.33`, user):** BBC's consent banner is cleared in the reader bar too, with no hit-test exception, and the census hit test sees into shadow roots. See "Reader bar: BBC's consent banner is cleared there too…" above.

### Stable check: judged inside one page call, with timers only
- **Rests on** feasibility §7 (a hidden page renders no animation frames) and the user's "hidden while driven" decision (2026-12-23). No new user decision; these are defaults set by the coordinator while building `ofs-vhe.4`. The measurements and outcomes are in `docs/architecture.md`, "Stable check".
- **Defaults set by the coordinator:**
  - **All samples inside one call into the page.** While a call is pending, the page's process stayed in the foreground in every reading, up to 10 s. Between calls it went to the background, then suspended about 1.1 s later. Right after a wake, two back-to-back host calls saw the same frozen box in 9 of 10 pairs (14 of 25 unthrottled), so a check spread across calls would call a moving element stable.
  - **Timers only, never an animation frame.** A hidden page ran 0 frames in 2 s. The page's own `setTimeout` samples every 50 ms, and 3 identical samples spanning at least 250 ms make a stable verdict.
  - **The check unthrottles the page's timers while it runs,** through the settle wait's lease. Throttled, a 50 ms mover moved only 2 to 3 times in 2 s, and runs of identical samples fell between its moves. Without the feature, the check still runs, with a 1.5 s span.
  - **One time limit, 5 s by default (ofs-vhe.13's cap), covers the whole check.** The in-page bound (default 2 s) ends 500 ms before the limit (1.5 s throttled), so a page busy in a long script costs the caller the limit and no more.
  - **Frozen CSS animations count as stable** on a hidden page, and the check reports how many are paused. The page's timeline stands still, so the hit test and the click see the same frozen layout, and the point route's guard backs that up. Calling them unstable would block every click under a running CSS animation on any ancestor. ofs-vhe.13's acceptance case "an animating element fails" therefore uses a script-driven mover.
- **Known limits:** a mover that steps less often than the span (250 ms, or 1.5 s throttled) can be called stable between its steps, and an element moving inside an iframe is not sampled. Either way, the point route's guard fails the click as `intercepted` rather than letting it land elsewhere. Visible pages are unmeasured.

### Profile selection: how a session's profile is chosen
- **Rests on** the user's persistence decision (2026-12-23, "Persistence model"): one store per profile, a profile per project folder by default. The precedence is the bead's (`ofs-5mq.1`): `--profile`, then `OFFSTAGE_PROFILE`, then a folder map, then the project folder. No new user decision; these are defaults set by the coordinator while building it (`df698d6`). Details are in `docs/architecture.md`, "Profile selection (ofs-5mq.1)".
- **Defaults set by the coordinator:**
  - **The app decides.** The relay forwards the flag and the variable unchecked, as optional hello fields; the app resolves precedence once, at attach, anonymous helpers included. An empty value counts as unset.
  - **Names:** 1 to 64 ASCII letters, digits, `-`, `_` and `.`, starting with a letter or digit, compared ignoring case. Names from the flag, the variable and the map share one namespace.
  - **No silent fall-through.** An invalid flag or variable, a map entry for this folder that names no valid profile, or a map file that cannot be read at all refuses the session's tool calls. The message names the source and the rule, and `status --json` shows the problem. A typo must never quietly put a session on another project's logins. A broken map file refuses only sessions that would have used the map (no valid flag or variable), because the person wrote it on purpose (the builder's choice).
  - **Folder profiles.** The identity is the folder's canonical path: symlinks and `..` resolved, Unicode normalized, case folded unless the volume is case-sensitive. A missing folder resolves from its cleaned path. The name shown is the folder's last component, then `~`, then 12 hex digits of a hash of the path (`site~5433322930a8`). A person cannot type `~` in a name, so a folder profile never collides with a named one. The full path never appears in the name. Per-profile state (stores, policies, the coming sharing notice) is keyed by identity, never by the shown name.
  - **The map** is `profiles.json` in Offstage's state folder, `{"version": 1, "folders": {"<path>": "<profile>"}}`. Keys may start with `~`, and an entry covers its folder's subfolders: the longest whole-component match wins. The file is re-read when it changes. Until the Settings window (`ofs-ml8.19`) edits it, the person edits it by hand; `offstage-mcp profile` shows what a session started here would get, and why.
  - **A changed profile on reattach** (the person changed the flag or variable and resumed the session) closes the old browser, ending its processes. The next reply says so once, so the old profile's logins are never kept in use without notice.
  - **Privacy.** The agent sees only a map key's last component in refusals. `status` shows full keys to the person; the log keeps them private.
  - Storage stays ephemeral until `ofs-5mq.2` maps each profile identity to a persistent store.

### evaluate: how "on, with guards" was built
- **Rests on** the user's decision "evaluate: on, with guards" (2026-12-23, "Agent policies"). No new user decision; these are defaults set by the coordinator while building `tool-evaluate` (`ofs-5uz.7`). Details are in `docs/architecture.md`, "The evaluate tool (ofs-5uz.7)".
- **Defaults set by the coordinator:**
  - **The isolated world is the agent's own.** `world: isolated` (the frozen schema's default) runs in one shared configured `WKContentWorld` that is separate from Offstage's agent world. Agent code therefore cannot read or replace the reader, the DOM-quiet observer or the click guards. Closed shadow roots are readable; legacy builtin overrides, JS handles and autofill scripting are off. Offstage's own callers keep the agent world through an internal (`@_spi(Check)`) path that the tools cannot reach.
  - **Timeout: 30 s per call, fixed.** No `timeoutMs` was added, so the frozen schema is unchanged (16 tools, 10,554 of 11,000 bytes). A timeout reply says the script may still be running and that closing the tab stops it.
  - **Fill lock: a seam in the engine, scoped to the opener family.** The engine checks the lock before the script runs and again after it, in both worlds. A lock engaged and released during the script still drops the result. Refusals start "fill-locked:". Nothing engages the lock until `ofs-57v.7` (M4); `ofs-5uz.12` extends the check to screenshot and fetch. Whether `BroadcastChannel`, storage events or same-site tabs widen the scope is left open for `ofs-57v.7`.
  - **The per-profile off switch lives in the tool layer.** A host-owned policy provider answers the switch, on by default. Any path that runs agent script must call `requireEvaluateAllowed` first, because the engine has no notion of profiles. Wired by `ofs-5mq.1` (profiles) and `ofs-ml8.19` (the Settings window).
  - **Offstage's own lines never quote the page.** The outcome line gives only the world and the result's type and size. An exception is named there only by a standard platform error name (ECMAScript, WebAssembly, Web IDL DOMException names). A page-chosen name and every message stay in the untrusted block.
  - **Results are redacted in the engine before JSON encoding.** This matters because encoding escapes quotes and control characters, so a registered secret would no longer match afterwards. It is a backstop only, because a script can transform a secret (`btoa`); the fill lock is the guard.
- **Measured gesture behaviour (macOS 27.3, hidden tabs):** an evaluate call carries a user gesture.
  - `window.open` opens a hidden popup tab synchronously, after an await, after a fetch of 1.5 s, and from a timer the script set that fires 100 ms after the call returns.
  - It is gone for a timer 2 s after the call, and it never reaches the page's own scripts.
  - The research note expected the gesture to end when the call returns. That holds only for the page's own scripts. Both behaviours are asserted in `EvaluateTests`.

## 2026-12-23

### When a page goes live: hidden while driven, live on demand
- **Decision (user), on `ofs-1t4.7`:** pages stay hidden while the agent drives them. A page goes live only on demand: a screenshot that needs rendering, a settle that waits on an animation, or a site listed as stalling while hidden (recommended).
- **Evidence:**
  - Spike 3 (`spikes/03-real-sites/README.md`): GitHub, UniFi cloud and Azure Portal each passed in all three hosting configurations, (a) windowless, (b) offscreen and (c) live. So 9 of 9 flows passed, 3 of 3 per configuration; the rule needed at least 2 of 3 for (a) or (b).
  - Wake latency (`spikes/idle-transition/README.md`, `ofs-1t4.6`): a click on a page suspended for 90 s or more landed at 3 to 8 ms p50 and 6 to 16 ms p95 per input route. That is far under the 1 s line, so tier 1 needs no pre-wake and no longer live period.
- **Effect:** the plan's hidden-by-default branch stands. The M8 memory ceilings are not re-based.

### Persistence model: one store per profile, a profile per project folder, shared with notice
- **Decisions (user), on `ofs-1t4.19`, as an interview:**
  1. **Option A: one persistent store per named profile** (recommended). Sessions on one profile share its live store, IndexedDB logins included. The user accepts changing the v1 row "one isolated profile per Claude session" to "one isolated profile per named profile" (`docs/feature-priorities.md` §5).
  2. **Default profile: one per project folder** (recommended). A session with no profile named by flag, environment or map uses its project folder's profile (`session-profile-selection`, `ofs-5mq.1`), so different projects are isolated by default.
  3. **Same profile at once: shared, and each session is told about the others (user addition).** Both sessions run on the shared store. Offstage gives each session the ids, and session names when set, of the other sessions on its profile, so the agents can coordinate, for example not signing out while the other works. Planned as `profile-sharing-notice` (`ofs-5mq.17`, M6).
  4. **Session-only cookies are not carried in v1** (recommended). They are lost at tier 3 and at quit, as when Safari quits, and sites set them again. No cookie export or import runs. `persist-state-export` (`ofs-3jg.6`) and `persist-state-at-rest` (`ofs-3jg.7`) become conditional tasks in M11, undeferred only if a real site logs the user out because of this.
- **Evidence:** spike 7 (`spikes/07-persistence/README.md`).
  - One store is one live jar: sign-in, sign-out, rotation and storage writes in one session reach every other session on the store at once. Another store is fully isolated. 250 concurrent cookie writes from two sessions lost nothing.
  - Real GitHub, UniFi cloud and Azure Portal logins survived tiers 1, 2 and 3, a hard unload and a restart through their persistent cookies. No site kept its login in session-only cookies alone.
  - The export and import path is the one where bug `ofs-3jg.18` dropped a just-set cookie: export/import plus a shared store plus a hard unload, cause unknown. Without the carry (case R-nocarry) the cookie was kept 2 of 2 times.
- **Defaults set by the coordinator:**
  - The sharing notice comes in the first reply after a session attaches to a profile already in use, and in the next reply whenever the set changes. `tabs` and `status --json` list it.
  - **At rest:** WebKit's own store is protected by the macOS account (owner-only folders) and FileVault, like Safari's. Offstage adds no encryption of its own in v1, because it exports nothing. If the conditional export is ever built, its files are AES-256-GCM with a Keychain key, in 0600 files.
  - Cookies are still flushed to disk before a store release and at quit (`docs/architecture.md`, "Cookie durability").

### Agent policies: dialogs, evaluate and focus
- **Decisions (user), on `ofs-vhe.16`, as an interview:**
  1. **Dialogs: pause and ask the agent** (not the recommended "safe defaults").
     - A confirm or prompt is held open and reported; the agent answers it with a new `dialog` tool (next entry).
     - **Alerts are accepted at once** and their text goes into the next reply, because an alert has only OK (follow-up answer, recommended).
     - **click keeps `acceptDialogs`** as an answer in advance for that one action, so an expected "Are you sure?" never pauses; any dialog it does not cover is held (follow-up answer, recommended).
  2. **evaluate: on, with guards** (recommended): on by default, refused while a fill lock is held, with a per-profile off switch.
  3. **Page focus: research before v1** (not the recommended "accept it for v1"). The focus research (`hasfocus-tell-research`, bead `ofs-xqd.21`) moves from v1.x into M5 as a v1 task. Faking focus in the page stays forbidden.
- **Evidence:** spike 3 (`spikes/03-real-sites/README.md`): all 9 real sign-ins (GitHub, UniFi cloud, Azure Portal, three hosting configurations each) passed. `hasFocus()` was read once and was false (Azure a), and no site failed because of it.
- **Defaults set by the coordinator (`ofs-vhe.17`):**
  - While a dialog is held, the page's script is blocked, so other calls on that tab return at once and name the dialog instead of waiting (never hang).
  - An unanswered dialog is dismissed when its tab closes or unloads, or after 10 minutes, and the next reply says so.
  - `beforeunload` never blocks.
  - The focus research goes into M5, beside the input work it depends on (`scope-isactiveapp-override`), at P2.

### v1 tool surface: dialog added (16 tools)
- **Decision (user):** add a `dialog` tool to the frozen v1 list (entry "v1 tool surface: frozen at 15 tools", below). Its rule requires an entry like this one for any added tool.
- **Shape:** `dialog(action: accept | dismiss, prompt_text?)` answers the confirm or prompt held on the tab, then settles and reports like `click`. The dialog's message is page text, so it is labelled untrusted.
- **Why a tool:** the alternatives were Enter and Escape on `press`, or a `dialog` field on click, press and fill. The user chose the clearest shape for the model, the same shape as Playwright MCP's `browser_handle_dialog`. It costs roughly 60 to 80 tokens of tool definitions.
- **Plan:** `tool-dialog` (`ofs-vhe.27`) in M3, after `page-policies` (`ofs-vhe.17`).

### App icon: the Spotlight
- **Decision (user), on `ofs-ml8.20`:** "Let's go with the spotlight icon". This is option A of four: a stage lantern on its batten throws a beam onto a dark stage floor.
- **Why it was offered first:** it tells the same story as the menubar glyph chosen on 2026-12-17 ("calling a session into the spotlight") without stretching that glyph into an app icon, which the HIG advises against. Its two big shapes, lantern and beam, still read at 32 points.
- **The options:** A Spotlight, B Curtain, C In the wings, D On stage. Each had default, dark and mono variants and was shown at real sizes and in mock notifications. The sheet is `assets/appicon/options.html`.
- **Format:** v1 ships a plain `AppIcon.icns`, rendered from `assets/appicon/spotlight.svg` with rsvg-convert and packed with iconutil (`scripts/make-appicon.zsh`). Apple's layered Icon Composer format needs Xcode's `actool`, and this Mac has the Command Line Tools only. The dark and mono sources are kept for that later move.
- **Licence:** original artwork made for Offstage, under the project's licence. Nothing goes into the Acknowledgements.

### Native design: Apple's guidelines for every visible surface
- **Decision (user):** Offstage's visible surfaces follow the HIG rules collected in `docs/macos-design.md`. The user added all four proposed changes:
  1. **Icon and menu fixes (`ofs-ml8.17`, plus notes on `ofs-ml8.1`, `.3`, `.5`, `.13`):** the "needs you" icon gets a shape cue (a small dot or badge) as well as its orange colour, which changes the menubar icon entry below. Every icon state gets a VoiceOver description. The menu, notification and reveal-window rules are written into their tasks.
  2. **A second way in when the icon is hidden (`ofs-ml8.18`):** reopening Offstage from Finder or Spotlight shows its menu. A short, skippable first run explains the icon and how to restore it.
  3. **A Settings window (`ofs-ml8.19`):** standard panes, opened with ⌘, from the status menu.
  4. **An app icon (`ofs-ml8.20`; the user picks from options),** shown in notifications, Login Items and About.
- **Why:** research on 2026-12-23 of Apple's HIG pages and the 2024-2026 Apple Design Awards.
  - The HIG says not to show state by colour alone, but "needs you" and "acting" differed only in colour.
  - The HIG says not to rely on the menu bar icon being present: people can hide it, and macOS hides icons when the bar is crowded. With no Dock icon, Offstage would then be unreachable.

### Session names: the agent names its browser session, and the menu shows the name
- **Request and decisions (user):** the agent gives its browser session a short name, so the session is easier to find in the menubar.
  - **When:** on the agent's first call. `navigate` gets an optional `session_name` parameter, and its description asks the agent to set it on the first call and to set it again only to rename the session. This is a parameter on an existing tool, so the frozen 15-tool surface (below) is unchanged.
  - **Menu label:** a named session's row shows only the name, with the tab title beneath. This replaces "project folder · 6-character session id · profile" (host plumbing, item 7) for named sessions.
  - **Names are unique (user):** if another session already uses the name, it is not applied, and the reply asks the agent to choose a different one and set it again. The page still loads. Names are compared after trimming and ignoring case, and a session can always set its own current name again.
- **Defaults set by the coordinator (`ofs-ml8.16`):**
  - An unnamed session keeps the old label.
  - The folder, id and profile stay in the row's tooltip.
  - The name is single-line and at most 40 characters, with control and bidirectional-override characters removed.
  - Subagents share the session, so the parameter's description tells them to leave it unset.

### Reader gap: custom elements whose role comes from ElementInternals
- **Decision (user), on `ofs-vhe.26`:** accept this as a known gap for now, and keep tracking it (`ofs-xqd.38`). Bar item 6 of the reader decision (below) does not apply to widgets whose role comes only from ElementInternals. The v1 limitations list it (`ofs-7cz.10`).
- **Why:** some custom elements tell the browser their role and label privately, with no role attribute in the page. In the confirming bake-off (`ofs-odm`) both WebKit's extraction and Playwright's snapshot showed the fixture's 2 such widgets as `generic`. No page script can read another element's internals. Only WebKit's accessibility code knows the role, and reading it needs the Accessibility grant and a window, which the reader decision ruled out. Claude can still target these elements by their text.
- **Revisit:** if v1 history shows Claude failing on such a control, or a macOS update exposes the role through a route that needs no grant.

## 2026-12-22

### Invisibility check: test what can be seen and captured, not ScreenCaptureKit's window list
- **Decision (user), on `ofs-faf.28`:** M1 exit criterion 3 no longer requires that ScreenCaptureKit list no Offstage window. With a live-mode session open on a page of one marker colour, it requires:
  - nothing of Offstage on screen, in Mission Control or in App Exposé (the person's check, as before);
  - no other process can capture a hidden page's content: a capture of each Offstage window by id fails or holds no marker pixels, and a capture of each display holds no marker pixels, with a positive control that proves captures work (display awake, a display capture not blank);
  - no Offstage window that ScreenCaptureKit lists as on screen has a frame on a display.
  The full listing is printed for information only.
- **Why:** measured on macOS 27.3 (`spikes/capture-exclusion/RESULTS.md`):
  - The listing holds every window an app creates, shown or not, including one AppKit creates by itself for text input.
  - `sharingType = .none` does not change the listing, and five private switches tried did not either.
  - The content is protected by parking (origin -30000, -30000) and alpha 0: every capture of a parked window failed with -3811 ("does not intersect any display"), and alpha-0 windows on a display captured fully transparent.
  - The old wording could never pass, whatever Offstage did, short of having no windows, which breaks live pages.
- **Accepted:** a "share a window" picker may show an empty, untitled Offstage entry while a session is live. M9's window-surfaces audit (`ofs-285.2`) checks the real pickers.
- **Unchanged promise:** nothing of Offstage is visible to the user, and hidden pages never appear in a screen share or recording.

### Reader: WebKit text extraction, after a confirming bake-off; our own name filler as the fallback
- **Decision (user), on `ofs-1t4.2`:** the primary reader is WebKit's text extraction read as JSON (`_extractDebugTextWithConfiguration:`, `outputFormat` JSON, clipped content off), not Playwright's injected script. Offstage renders its own role, name and ref lines. A ref becomes a trusted input target by the point route: element, point with a fallback to the children's boxes, hit test, then `_performInteraction`. Text input and select use the node id.
- **Condition:** first, one confirming bake-off against the Playwright snapshot in the same process, on the 5 corpus pages plus an ARIA widget fixture. The bar:
  - 0 hidden interactive lines on 5 of 5 pages;
  - every hover whose hit test passes lands, with no fewer hit-test passes than Playwright on each page;
  - at least 97% of Playwright's named interactive lines have an extraction line;
  - at least 95% of matched names are equal or contained;
  - at least 99% of roles agree;
  - every ARIA widget on the fixture gets a role Claude can act on.
- **Fallback (user):** if names fall short, keep the WebKit reader and add a small first-party script that fills in missing names and widget roles. Do not fall back to Playwright.
- **Evidence:** `spikes/06-reader/NATIVE.md`.
  - The route covered 3,584 of 3,638 Playwright interactive lines, and 464 of 464 hovers landed where the hit test passed.
  - It worked hidden and suspended with no TCC grant.
  - Risks: names are DOM-literal, and the private interface changed between 27.0 and 27.3, so the gate needs a check page for it.
  - The accessibility tree needs the Accessibility grant and a window, and page JavaScript has no native role or name API.
- **Outcome, 2026-12-23 (`ofs-odm`):** the bake-off missed the bar (`spikes/06-reader/NATIVE.md`, "Confirming bake-off, 2026-12-23", with its per-page tables). Four items missed: GitHub coverage, GitHub hit-test passes in the 30-line sample, Wikipedia names, and 6 of the fixture's 35 widgets. Unrendered lines, hovers landing and roles passed. The fallback applies, and the coordinator re-scoped M3 under it (no new user decision):
  - **The first-party script** (`ofs-vhe.1`) fills names from CSS `::before`/`::after` content, full `aria-labelledby` text, `<select>` labels and visually hidden text, and leaves `aria-hidden` text out. It also gives refs to widgets that WebKit gives no uid: options with a delegated listener, a `role=tab` in a shadow root, `<summary>`. A widget role with no ref is not actionable, so this counts as filling widget roles.
  - **Extraction setting:** `skipNearlyTransparentContent` NO. With it, GitHub coverage was 99.3% and unrendered lines stayed at 0.
  - **Hit-test passes** are judged by the census, not the sample. With clipped content off the census passes: GitHub 98.4% against Playwright's 94.5%.
  - **Playwright's injected script is no longer vendored.** Its Apache-2.0 notice is dropped from the v1 docs.
  - **Routes:** text mode stays isolated-world `innerText` (`ofs-faf.17`). Markdown is the DOM converter (next entry). The public fallback when the extraction interface is missing is the first-party script walking the DOM (`ofs-xqd.23`, moved into M3 by its own rule).
  - **The bar moves to production code:** `ofs-vhe.6` must meet it with the production read.
  - **ElementInternals (`ofs-vhe.26`):** 2 fixture widgets take their role from ElementInternals. Neither reader sees it, and no page script can, so bar item 6 cannot be met for them without WebKit's accessibility code. The user accepted it as a known gap on 2026-12-23 (entry above).
- **Amended, 2026-12-24 (`ofs-vhe.30`, user):** items 3 to 5 are judged on reachable lines, matched by element: Playwright lines it finds unrendered or that fail its own hit test are left out ("Reader bar: items 3 to 5 judged on reachable lines", above).

### Markdown read mode: a DOM converter in v1
- **Decision (user):** `read` keeps a `markdown` mode in v1 (`ofs-5uz.5`, M5). It is built by converting the DOM to Markdown in the private isolated world, not taken from WebKit's text extraction.
- **Bar, unchanged:** on 5 of 5 corpus pages, at least 95% of h1-h3 texts and `a[href]` targets present, size at most 1.3x text mode, and spilled above the inline cap.
- **Evidence:** WebKit's Markdown output failed that bar on all 5 pages (`spikes/06-reader/README.md`, "Markdown fidelity"). It had no heading markup, full URLs made it 1.3 to 3.5 times the size of text mode, and some links were missing or empty. Text mode (`innerText`) drops link targets, which is the gap Markdown fills.
- **Still open:** the primary reader (`ofs-1t4.2`). The user asked for a deeper search for a macOS-native reader that does not need Playwright's injected script before deciding.

## 2026-12-17

The next two entries were decided by the user in a third walkthrough (evening).

### Source repo: public under robots-who-care, MIT, a filtered public tree
- **Decision (user):**
  - **Visibility:** public, so the Homebrew formula fetches the source with no token, and HEAD installs track main.
  - **Owner:** the GitHub org `robots-who-care`.
  - **License:** MIT. Confirm the copyright holder line (the user or the org) at the first push.
- **Scrub list (user chose the stricter option):**
  - These stay out of the public repo entirely: `research/` (raw evidence and scraped docs), `spikes/` and `harness/results/`.
  - Home-folder paths (the user's name under the macOS Users folder) are replaced in everything published.
  - Personal network and account specifics are generalized: the UniFi console details, the Azure tenant, and the transcript usage counts in `feature-priorities.md`.
  - Personal raw test data stays gitignored, as now.
- **Consequence:** this local repo stays the full private record. The public repo is a filtered export built from an allowlist, never a push of this history.
  - `pkg-source-remote` builds the export script.
  - It also builds a check that fails if any scrub item is found.
  - Nothing is pushed without the user's approval.

### Bundle id: io.github.robots-who-care.Offstage, switched now
- **Decision (user):** the final bundle id is `io.github.robots-who-care.Offstage`, under the org's GitHub Pages namespace, so no domain purchase is needed.
- **Derived names:** helper `io.github.robots-who-care.Offstage.mcp`; launch agent label `io.github.robots-who-care.Offstage.agent`; Mach service `io.github.robots-who-care.Offstage.xpc`.
  - The M1 code keeps the Mach service separate from the label, as spike 5 did. These names are mechanical derivations; the user chose only the bundle id.
- **Switch now, not at M10:** this happens before any session data exists, so no saved logins or privacy grants are ever lost.
  - The M1 foundation (wave 3) was already building on the placeholder `local.offstage.Offstage`.
  - The rename lands as soon as that wave finishes, before the web view factory creates the first data store.
  - The spike 5 app keeps its own `local.offstage.spike05` id.
- **Replaces** the placeholder entry below. `offstagebrowser.app` is no longer needed for the id; registering it for a website stays optional.

The next two entries were decided by the user in a second walkthrough, after spikes 5a and 5b (`spikes/05-launch/README.md`).

### Host plumbing: transport, launch, MCP layer, sessions and the menubar
- **Decision (user):** take the spike 5 design, with two changes the user asked for: detached sessions can be kept longer on request, and a pause-all switch ships in v1.
  1. **Transport and launch:** XPC through an SMAppService launch agent. launchd starts the LSUIElement app on demand, and the app is its own responsible process, so privacy prompts name Offstage. The unix-socket and login-item fallback stays deferred. Streamable HTTP is ruled out.
  2. **MCP layer:** swift-sdk pinned to exactly 1.0.0, over a custom XPC transport. It serves MCP 2026-07-28, which Claude Code 2.1.332 uses, and falls back to the older handshake.
  3. **Root:** the project directory in the helper's first message is the session's root. Roots are deprecated and arrive only through an extra round trip at 2026-07-28.
  4. **`/clear`:** it gives a fresh browser session. `offstage-mcp register` also installs a Claude Code SessionStart hook, which tells the app the new session id. The app matches it to the live helper through the Claude process id, which the hook and the helper share. The old session is detached, not closed. Saved logins live in the profile and are unaffected.
  5. **Subagents:** they share the parent's connection, so one browser session per Claude session and shared tabs. Tool descriptions tell subagents to open their own tab.
  6. **Detached sessions** are kept for 24 hours by default. The user can ask for longer: for example, before leaving a long research workflow running over a weekend, a session should survive Claude crashing early. A per-session "keep until" can be set by the agent when the user asks, and from the menubar. Idle unload frees memory long before expiry either way.
  7. **Menubar label:** project folder · 6-character session id · profile, with the tab title beneath.
  8. **Pause-all in v1 (user's change):** a menubar switch stops every agent from acting until the user resumes. The slashed icon means "paused by you" or an error: the input gate failing, a missing capability or a dead helper. About +1 day, in M7.
- **Evidence:** spike 5a showed on-demand launch, the responsible pid, prompt attribution and the 10-second crash throttle. Spike 5b showed the tools/list round trip, the forwarded environment, cancellation, reattach after the helper is killed, and the stale session id after `/clear`.

### Background sessions make no sound
- **Decision (user):** background sessions must never play system beeps. The user said: "Beeps without a visual indication are just confusing and annoying."
- **Why it came up:** hidden-view tests made bursts of the macOS alert beep. A key event nothing handles runs off the end of the responder chain, and `noResponderFor:` calls `NSBeep`. The same tests also opened a `<select>` popup menu on screen (bug `ofs-vhe.24`).
- **Consequence:**
  - The app suppresses `NSBeep` for every hidden session.
  - The test harness already does: `harness/lib/swift/AlertBeepSuppression.swift`.
  - Tracked as a bug that blocks the web view factory.
- **Page audio (user, same day):** sessions start with page audio muted, and it stays muted unless the user asks otherwise. The user can unmute from the menubar's per-session toggle, or by asking the agent. Revealing a session does not unmute it by itself.

### Dev-build signing and the helper peer check
- **Decision (user):** take the recommended defaults.
  1. **Dev builds** sign with the Apple Development identity. They run without hardened runtime until spike 4 (1Password) says otherwise. Evidence from spike 5a:
     - ad-hoc rebuilds break the on-demand launch (EX_CONFIG) until the agent is registered again, and they re-prompt for Files & Folders;
     - Apple Development rebuilds kept launching with no re-registration, and kept the Documents grant (the probe answered in 50 ms after builds 2-5).
  2. **The app's peer check** accepts only a helper signed with the helper's identifier and the user's team. Spike 5b rejected ad-hoc, unsigned and wrong-identifier helpers. Stage 1 formula builds get their check in `dec-signing-formula`, after spike 4 and the sandbox test. Stage 2 uses the team check.
  3. **An unauthenticated same-user process** can neither connect nor list sessions. Refusals are logged, because the check also refuses a legitimate helper that exits within milliseconds of connecting.

The seven entries after those were decided by the user in a walkthrough of `pending-decisions.md`.

### Gate G0: GO native
- **Decision (user):** GO. Recorded as **confirmed for hidden sessions, refuted for live pages**.
- **The rule** (`native-app-research.md` §9): GO only if native WKWebView with hidden, suspended pages has a lower median footprint than same-day Chromium headless-shell at both five tabs and three contexts of two pages.
- **Both inequalities hold:** 5 tabs 659 < 724 MB, and 3 contexts x 2 pages 763 < 884 MB (median footprint, native-suspend against same-day headless-shell). Results files: `spikes/02-memory-bench/results/native.jsonl`, `results/playwright/results.jsonl` and `results/summary.md`. Medians are over 3 reps, footprint shown with RSS.

  | Scenario | native-suspend | headless-shell | Holds |
  |---|---|---|---|
  | 5 tabs, 1 context | 659 / 975 MB | 724 / 1,435 MB | yes |
  | 3 contexts x 2 pages | 763 / 1,056 MB | 884 / 1,715 MB | yes |
  | 5 tabs after 120 s idle | 676 / 195 MB | 528 / 948 MB | headless-shell's footprint is lower |
  | Idle CPU over 120 s | 0.3 s | 7.2 s | - |

- **Against the bet:** a live native page costs the most, at 1,104 MB for five tabs. The next entry sets the policy that keeps pages hidden.
- **Consequence:** M1 starts on the native engine. `contingency-hub-replan` stays deferred.

### Memory metric, baselines and default hosting
- **Decision (user):** take the recommended defaults.
  1. **Metric:** physical footprint is the primary memory metric, reported with RSS beside it. After idle they disagree (676 MB footprint against 195 MB RSS), so neither is enough alone.
  2. **Baselines:** regression ceilings come from the real app's own five-rep baseline on the recorded local copy of the five pages. The ceiling is the median plus the larger of twice the spread or 5%. Comparisons between engines use same-day reruns on the same pages.
  3. **Hosting:** pages stay hidden under WebKit's default `.suspend` policy, including while an agent drives them, because spike 1 showed every input route works there. A page goes live (offscreen window, occlusion detection off) only for what needs rendering:
     - screenshots that require it;
     - settling that depends on animation;
     - sites that spike 3 shows stall while hidden.

     A session has at most one live page. A live page costs about twice as much: 336 against 175 MB for one page. `dec-hosting-mode` confirms or changes this after spike 3.

### v1 tool surface: frozen at 15 tools
- **Amended 2026-12-23:** `dialog` added, making 16 (entry "v1 tool surface: dialog added", above).
- **Decision (user):** take the list in `feature-priorities.md` §6, §8 and §9.
  - **v1:** navigate, read, click, fill, press, wait, evaluate, fetch, steps, tabs, screenshot, sign_in, fill_totp, request_human, close.
  - **v1.x:** requests, upload, hover, script, pdf, report.
  - **Parameters or policies, not tools:** downloads, the isolated tab, snapshot diffs and certificate exceptions.
  - **Never built:**
    - find, check/uncheck, run_code_unsafe, resize;
    - response mocking, header overrides, client certificates, storage tools, `--secrets`;
    - device emulation, fake clock, other engines;
    - test, trace and debug tools, init scripts, get_config;
    - HTTP transport, stealth.
  - **Rule:** adding any v1 tool needs its own entry in this file.

### Credentials scope, with room for other password managers
- **Decision (user):** take all three defaults.
  1. Go is a build-only dependency with vendored modules. The 1Password SDK needs it to build, and users never see it.
  2. The agent reads the whole 1Password account through desktop-app authorization (DesktopAuth). Every fill is bound to the domain of the frame being filled. Service accounts cannot reach Personal vaults, so they are not the route.
  3. There is no 1Password inside the window revealed during a handoff in v1.
- **Added by the user:** write it so later versions can support other password managers.
  - 1Password sits behind a credential-provider interface. The interface covers finding candidates by origin, resolving a secret for a bound fill, producing a one-time code, and approval state.
  - The tools (`sign_in`, `fill_totp`) and the fill lock talk only to that interface.
  - Nothing outside the provider module names 1Password types.
  - v1 ships one provider. A second provider would be a new module, with no change to tools or the fill path.

### Spike placement, evidence bar and update cadence
- **Decision (user):** take all six defaults.
  1. Spikes 3, 4, 6/8, 7, 9 and 10, plus the formula sandbox and upgrade tests, run in M2. Spike 11 folds into v1.x; spikes 12-14 stay later.
  2. Feasibility spike 0 is recorded as skipped. This closes research §10 Q11.
  3. Production input (`input-spi-actor`) waits for a clean 10-rep run of the input gate.
  4. Track macOS point releases only, no betas. Run `harness/gate.zsh --quick` after every macOS or WebKit change, and hold brew releases while it fails.
  5. Re-rank v1.x after two weeks of using v1.
  6. On the dev Mac, defer macOS point updates by at most 7 days, and never defer Rapid Security Responses. Installed builds on other Macs rely on the runtime capability fallback, not on release holds.

### Bundle id: a placeholder until v1 packaging
- **Decision (user):** use a placeholder bundle id for now: `local.offstage.Offstage`. Nobody can own a `.local` domain, so it cannot collide with a real id.
- **Accepted cost:** switching to the final id later moves `~/Library/WebKit/<bundle id>` and resets macOS privacy permissions. Sessions on this Mac then lose their saved logins once.
- **Follow-up:** a bead, "Choose the final bundle id", must close before the first install on another Mac (`pkg-tap-repo`). No domain is registered yet; `offstagebrowser.app` stays the candidate, pending a price check.
- **Name search (run 2026-12-17 with the user's approval, tmsearch.uspto.gov, wordmark search; not legal advice):** no live OFFSTAGE mark exists in Class 9 or 42, so the name stays.
  - **"offstage", 4 results.** Two are live, both outside software:
    - OFFSTAGE SESSIONS, Class 41, registered, serial 99171777, Offstage LLC;
    - OFFSTAGE MODE, Class 25, pending, serial 99630869.

    Two are dead: OFFSTAGE in Class 41 (Sirius XM, cancelled) and OFFSTAGE in Class 14 (abandoned).
  - **"off stage", fuzzy search.** The exact and near matches:
    - OFF STAGE, Class 41, live and registered, serial 99171790, Offstage LLC. This is the mark noted earlier.
    - OFF STAGE WITH DUBS AND REECE, Class 41, pending.
    - OFF-STAGE, Class 3, dead.
    - STAGE OFF: dead in Class 42 and Class 41.

    No live mark in Class 9 or 42 contains OFFSTAGE or OFF STAGE.
  - **Domain:** none registered yet. `offstagebrowser.app` stays the candidate, pending a price check before v1 packaging.

### Dogfood tasks and spike sites
- **Decision (user):** three real tasks, all read-only.
  1. **UniFi cloud console (M4):** reached only through the cloud console, never the gateway's LAN address. LAN access waits for v1.x certificate exceptions.
     - Steps:
       1. `navigate` to unifi.ui.com.
       2. `sign_in` with the 1Password item, declining "trust this browser".
       3. `fill_totp` into the six-box code.
       4. Open the console's WiFi settings and read the network list.
       5. Open the device list and read the access points.
     - **Success check:** the SSID count and the access-point count match the known values, which the user confirms. The values and names are kept out of this repo.
     - **Baseline N:** the only Playwright transcripts available are a handful of UniFi sessions from one day. They used a few hundred calls for sign-in plus a full network assessment, so that is an upper bound. `harness-dogfood-log` counts the sign-in-and-read portion as the baseline.
  2. **GitHub security audit (M10):**
     - Steps:
       1. `navigate` to github.com/login.
       2. `sign_in` (password) and `fill_totp`.
       3. Read Settings → SSH and GPG keys.
       4. Read Settings → Sessions.
       5. Read Settings → Applications → Authorized OAuth Apps.
     - **Success check:** the three lists match what the user confirms is there.
     - **Baseline N:** none; no Playwright transcript covers it. The first Offstage run is the baseline.
  3. **Azure Portal settings read (M10):** a real tenant the user signs in to. Nothing is ever changed; read only.
     - Steps:
       1. `navigate` to portal.azure.com.
       2. Sign in through Microsoft Entra single sign-on.
       3. Open a subscription's overview and read one known value, which the user names when M10 starts.
     - **Success check:** that value reads back exactly.
     - **Baseline N:** none, as for GitHub.
- **Spike sites (3, 7, 10):** GitHub, UniFi cloud and Azure Portal. The Microsoft single sign-on stands in for Google single sign-on. Banks are on a never-seed list. Each site's five flags are expected values; spike 3 confirms them.

  | Site | Iframe SSO | Third-party cookies | Single-device sessions | Cloudflare challenge | IndexedDB login |
  |---|---|---|---|---|---|
  | GitHub | no | no | no | no | no |
  | UniFi cloud | no (redirect via account.ui.com) | likely, across ui.com subdomains | device-trust prompt | unknown | unknown |
  | Azure Portal | yes (hidden iframes renew tokens from login.microsoftonline.com) | yes | Conditional Access may require a managed device | no | unknown |

- **Not covered:** no site reliably shows a CAPTCHA or bot wall. The user chose to skip one for now. Spike 3 records bot walls as untested, and one found on a real task becomes a bug with a handoff.

### Menubar icon: the stage spotlight
- **Decision (user):** use Lucide's `spotlight` (outline) and Lucide Extended's `spotlight-filled`, both ISC licensed. The user chose it over the recommended TDesign curtain, from a real-size comparison of nine candidates (a private page, not in this repository).
- **States:** dimmed outline for no sessions, outline while sessions wait, filled while an agent acts, filled in orange when a session needs the human, and outline with a slash when paused. Files, licenses and build notes are in `assets/menubar/README.md`.
- **Avoided and why:**
  - Theater masks: Playwright's logo.
  - Ghosts: Ghostty and Peekaboo.
  - Doors, dots and bars: menubar hiders.
  - SF Symbols: Apple's terms forbid them in logos or trademark use.
  - Iconoir's `cable-tag`: its bolt reads as power next to the battery icon. Its dashed-pane state idea informed the state design.

### Prototypes: authorized, starting with spikes 1 and 2
- **Decision (user):** build the first two spikes from `native-app-research.md` §9: input into an unseen web view, and the native memory and CPU benchmark. This supersedes "Prototypes: not yet" below.
- **Where:** `spikes/` (index in `spikes/README.md`). Results are in each spike's README.
- **Also requested:** a prioritized feature list, built from Playwright's documentation but questioning each feature rather than copying it. It is in `feature-priorities.md`.

### Project folder renamed; backed up
- **Decision (user):** the folder is now `offstage` (was `playnice`). It was added to the user's backup list the same day. Build output goes to `build/`, which the backup excludes.

### Name: Offstage (replaces Understudy)
- **Decision (user):** the product is called **Offstage**. Its sessions wait offstage, invisible, until the human calls one on. It replaces "Understudy", which was dropped after the conflict check below found a same-named Mac AI agent and a pending Class 9/42 trademark application.
- **Domains:** `offstagebrowser.com`, `.app` and `.dev` are all unregistered (registry RDAP, 2026-12-17). `offstage.com`, `.app` and `.dev` are registered.
- **Conflict check (2026-12-17, web research, not legal advice):**
  - No Homebrew formula or cask named `offstage` exists (verified).
  - No OFFSTAGE trademark was found in Class 9 or 42. The closest is OFF STAGE, Reg. 8085288, a Class 41 entertainment mark. The USPTO itself could not be queried, so run tmsearch.uspto.gov before investing in branding.
  - Closest product: `thesepehrm/offstage`, a 7-star macOS tool (also PyPI `offstage`) that lets Claude Code and Codex drive native Mac apps in the background. It is adjacent in concept but different in mechanism. It is a discoverability problem, not a legal one.
  - Others are minor: two zero-rating Mac App Store utilities and an unrelated npm `offstage` package. `offstage.app` appears to be for sale; `offstage.dev` is a WordPress staging service.
  - Recommendation: display name "Offstage", described as "Offstage Browser" where uniqueness matters; register `offstagebrowser.app`. Clearly safer than Understudy.

### Distribution: Homebrew only, no Mac App Store
- **Decision (user):** distribute through Homebrew for technical users; never through the Mac App Store.
- **Consequence:** private WebKit interfaces are acceptable. App Store review is where they get rejected; notarization is an automated malware and signing scan and does not check for them. That rests on secondary sources plus Homebrew's own docs. The cost that remains is re-testing them after each macOS update.
- **Plan (`distribution.md`):** Homebrew 7 quarantines every cask download, including casks from personal taps, and `--no-quarantine` was removed in 6.0.14. An un-notarized cask would therefore be blocked by Gatekeeper on first launch.
  - **Stage 1, now:** a formula in a personal tap that builds the app from source with the Command Line Tools. Nothing quarantined is downloaded, so there is no Gatekeeper prompt. Signing is ad hoc; test whether permissions and approvals reset on each `brew upgrade`.
  - **Stage 2, after the paid membership:** a Developer ID signed, notarized cask on GitHub Releases, with hardened runtime and only the `disable-library-validation` entitlement, which the 1Password SDK dylib needs.
  - **Both stages:** start the background agent with SMAppService, and register `/opt/homebrew/bin/offstage-mcp` with Claude Code.

### Direction: native Mac app, WebKit-first, with a hybrid fallback
- **Decision (user):** pursue an entirely native macOS app built on the system `WKWebView`. Keep a hybrid open, where the native app is the shell and handoff surface and the engine stays swappable. The user is betting that WebKit will prove more efficient.
- **Evidence status:** Playwright's patched WebKit used about 25% *more* memory than Chromium headless-shell once pages loaded, and about 2.8x *less* idle CPU (`feasibility.md` §3, measured). Native `WKWebView` has **not** been measured. It can suspend hidden pages, which Playwright's build did not, so idle CPU may improve further, but memory per page is unknown. Spike 2 in `native-app-research.md` §9 settles this.
- **Measured later the same day (spike 2, `spikes/02-memory-bench/README.md`):** the bet holds for hidden sessions, which is how Offstage runs.
  - **Hidden and suspended:** five native tabs used 659 MB, against 724 MB for headless-shell and 981 MB for Playwright WebKit, with 0.3 s of idle CPU over two minutes against 7.2 s and 3.1 s.
  - **Rendering as if visible:** native costs the most, at 1,104 MB.
  - **Consequence:** keep sessions hidden by default and make a page live only while something needs it to render.
- **Supersedes:** the Playwright-hub recommendation in `feasibility.md`, which stays as the fallback plan.

### Platform: macOS 27 only
- **Decision (user).** This unlocks `WKJSHandle`, content-world configuration, `willSubmitForm`, `cookies(for:)` and the macOS 27 private interfaces (`native-app-research.md` §2, §6).

### Background sessions: truly invisible until the human needs them
- **Decision (user).** Sessions must not be visible anywhere (no Dock icon, no on-screen window, no focus stealing) until the user opens one from the menubar.
- **Consequence:** with public API only, a hidden web view behaves like a background tab: rendering paused, timers throttled, `visibilityState` hidden (`native-app-research.md` §2, row 3). The likely design is the one Playwright's own headless WebKit uses: a borderless window placed off-screen with occlusion detection turned off through a private interface. Spike 1 (input into an unseen web view) is therefore decisive.

### Apple Developer Program: later
- **Decision (user):** join the paid program once the foundation works. Until then, builds are signed with the existing Apple Development identity, so there are no passkey entitlement requests and no Developer ID distribution.

### Prototypes: not yet (superseded the same day)
- **Decision (user):** research only until the user says otherwise. The spike list in `native-app-research.md` §9 is the queue.

### Passkeys: secondary
- **Decision (user):** passwords and TOTP from 1Password are primary; passkeys are a later add-on (`feasibility.md` §5).

### Name: Understudy (superseded by Offstage, same day)
- **Decision (user), later reversed:** rename from "playnice", which was a Playwright homage, to **Understudy**, with the domain `understudybrowser.app`. It performs the task and hands the stage back to the human.
- **Domain check (registry RDAP, 2026-12-17):**
  - Not registered: understudybrowser.com, .app and .dev; understudymac.com, .app and .dev.
  - Registered: understudy.com, .app and .dev; getunderstudy.com; useunderstudy.com; understudyhq.com.
- **Conflict check (2026-12-17, web research, not legal advice; raw results in `research/evidence/round5-name-check.json`):**
  - **Significant:** `understudy-ai/understudy` is an open-source, macOS-only AI agent that "operates your entire computer" and drives a browser. It has 470 GitHub stars, an MIT license, a Show HN with 120 points, and was last pushed 2026-12-07. It uses the same "understudy watches, then performs" metaphor.
  - **Significant:** a pending US trademark application for UNDERSTUDY, serial 99933915, by Tokenopti, Inc., filed 2026-07-10. It covers Class 9 and 42 AI developer software and was seen only through mirror-site snippets. Confirm at tmsearch.uspto.gov.
  - **Minor:** `understudy.app` belongs to an iOS rehearsal app for actors. Several other agent tools on GitHub, and PyPI's `understudy` package, use the name. The Class 35/41 marks are for theater and consulting.
  - **Read:** fine as a personal project name. If distribution is ever likely, the name carries real confusion and trademark risk, and "Understudy Browser" only partly reduces it. Decide before public release, ideally with a trademark attorney.
- **Theater-family alternatives with all three domains unregistered (.com, .app, .dev):** `offstagebrowser`, `greenroombrowser`, `stagedoorbrowser`. Also `waitinginthewings.app`/`.dev`.
- "Not registered" is not the same as purchasable at standard price; confirm at a registrar.
