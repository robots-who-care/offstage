# Offstage feature priorities

Date: 2026-12-17. A prioritized list of what Offstage needs in v1, soon after, later, and never. It starts from what Playwright and Playwright MCP offer, but asks of each feature whether an agent working in your logged-in accounts actually needs it.

Evidence labels:

- **[MEASURED: transcripts]** counted from your own Claude Code transcripts (section 2). The published version gives ranks and rounded shares, not the raw counts.
- **[VERIFIED: source]** read in Playwright's source, API reference or docs (section 10).
- **[INFERRED]** this document's own reasoning, not tested.

Native routes and costs come from `native-app-research.md` §2 and §4 unless marked otherwise. Tiers:

- **v1:** Offstage is not usable daily without it.
- **v1.x:** the first few weeks after v1.
- **Later:** worth doing once there is a reason.
- **Never:** cut, with the reason given.

## 1. Summary

**Offstage is not a Playwright replacement, and should not try to be one.** Playwright MCP serves two jobs: testing web apps, and operating websites. Offstage only needs the second, in your own logged-in accounts. Keep Playwright MCP installed for development, testing and Chromium-only sites. That single scoping decision cuts 36 of Playwright MCP's 83 tools outright and defers about 17 more [VERIFIED: source]:

- **Cut:** testing, tracing, video, network mocking, emulation, and the 15 storage tools.
- **Deferred:** coordinate mouse, drag and drop, console, highlight and annotate, action recording, WebMCP.

About 22 fold into Offstage's 15 v1 tools, and 6 come back in v1.x.

**Your real usage reshapes v1 more than Playwright's feature list does.** Three findings stand out [MEASURED: transcripts]:

1. **Agents read text, not accessibility snapshots.** About 85% of `browser_evaluate` calls returned the page's plain text, and plain-text reads outnumbered snapshot calls about five to one. Plain-text reading is not a Playwright tool. In Offstage it becomes a first-class v1 mode of `read`.
2. **Agents scripted rather than clicked, and they slept instead of waiting.** `browser_run_code_unsafe` was the most-used tool (over a quarter of all calls). About nine in ten of those scripts used fixed sleeps, and only about one in seven waited on a real condition. Two v1 features follow from that:
   - automatic settling after every action;
   - a `steps` batch tool, with app-side scripting soon after.
3. **The shortcut past screen-scraping is the site's own API.** The one real task found the web app's API calls in the network log, then pulled the whole configuration as JSON through the logged-in session. That puts session-authenticated HTTP in v1 and the request log first in v1.x.

**Tier counts:** 34 v1, 11 v1.x, 19 later and 18 never, out of 82 feature rows in section 5. Many of the v1 rows are policies or defaults, not tools: dialogs, permissions, user agent, redaction, untrusted labeling. The v1 tool surface is 16 tools (section 6): the 15 frozen on 2026-12-17, plus `dialog` (2026-12-23).

**Effect on the plan:** this list does not shorten v1. The 11 to 16 week estimate already assumed about 15 tools, so the cuts remove scope that was never costed. The additions take about what the slimmed items give back (section 8). What the list does is stop v1 from growing toward Playwright's 83 tools, and move effort onto what was actually used. It adds a few cases to spike 1, which is being built now (section 7).

## 2. Evidence: how you actually used Playwright

All of your local Claude Code transcript files (several hundred) were scanned for `mcp__playwright__*` tool calls. Only call names and argument shapes were counted, not content [MEASURED: transcripts].

**Sample caveat:** there were a few hundred Playwright tool calls, from a handful of sessions on one day, all on one task: signing in to a UniFi network console with the 1Password CLI and assessing the network. So a high count is strong evidence for a feature. A zero is weak evidence against it, not proof.

| Tool | Share of calls | Shape |
|---|---|---|
| `browser_run_code_unsafe` | about 28% (most used) | Median about 570 characters. Fixed sleeps in about 90% of scripts, role or text locators and clicks in about 80% each, text reads in about 75%, loops in about 55%, fills or keyboard in about a third, authenticated API calls and condition waits in about 15% each |
| `browser_evaluate` | about 24% | About 85% returned `document.body` text |
| `browser_navigate` | about 18% | URL only |
| `browser_tabs` | about 6% | More than half opened a tab in an isolated context |
| `browser_wait_for` | about 5% | Nearly all waited a fixed time |
| `browser_click` | about 5% | All by snapshot ref |
| `browser_snapshot` | about 4% | Most written to a file |
| `browser_close` | about 4% | - |
| `browser_network_request` / `_requests` | about 5% together | Request detail, mostly response bodies |
| `browser_find`, `browser_take_screenshot` | rare | - |
| Everything else (type, fill_form, press_key, select, hover, drag, upload, dialogs, console, storage, PDF, emulation, tracing) | none | - |

What happened in that task that bears on Offstage [MEASURED: transcripts]:

- **Bot detection:** the headless Chromium user agent said "HeadlessChrome", and the sign-in page appeared to refuse to enable submit.
- **MFA:** the one-time code went into six separate boxes, and the agent waited for a fresh 30-second window when the code was about to roll over.
- **Device trust:** the site asked whether to trust the browser, and the agent declined, because trusting a throwaway headless browser would add a device to your account.
- **Approval timeouts:** an approval timed out while nobody was at the Mac.
- **Token handling:** a login response held a device token, and the agent deleted it by hand.
- **Self-signed certificate:** a self-signed local API was reached on the LAN.

## 3. How each feature was judged

Five questions, in this order:

1. **Does an agent operating your accounts need it, or does it only serve testing?** Assertions, locator generation, fake clocks, response mocking, device emulation and trace files exist to make tests repeatable. An agent on real accounts wants the opposite: real time, real responses, your real locale.
2. **Was it used?** See section 2.
3. **What does it cost natively?** Free from a public `WKWebView` delegate, a rebuild, private SPI, or impossible.
4. **Is it safe on a logged-in profile?** Tools that put cookies, tokens or arbitrary storage into the model's context are a liability, whoever asks for them.
5. **What does it cost in tokens?** Tool count matters less than it did. Claude Code now defers MCP tool schemas until they are searched for; this session lists Playwright's tools that way. The real token cost is in responses: snapshots returned after every action. Tool count still affects how reliably the model picks the right tool, so overlapping tools are folded together [INFERRED].

## 4. What upstream already covers

Playwright has closed several of the gaps that motivated this project since `feasibility.md` §6 was written [VERIFIED: source, `mcp/program.ts` and `getting-started-cli.md` at main]:

- **Idle shutdown:** idle timeout is on by default, one hour for headless browsers.
- **Sessions:** named, persistent sessions in `playwright-cli`.
- **Dashboard:** `playwright-cli show` has live previews, and a human can take over the mouse and keyboard.
- **Isolated tabs:** a tab can open in its own isolated context.
- **Secrets:** `--secrets` substitution and `--redact-url-params`.
- **Snapshot cost:** snapshot diffs and `find`.
- **Page tools:** WebMCP pages can register their own tools.

What still separates Offstage:

- native WebKit sessions that are truly invisible but are real windows when you open one;
- 1Password fills bound to the frame's real origin;
- cross-session history;
- a menubar;
- persistence that one profile shares safely across sessions.

That matters if spike 1 fails: the Playwright fallback is stronger today than when the fallback was written.

## 5. Feature by feature

### Reading the page

| Feature | Agent need | Evidence | Native route | Tier |
|---|---|---|---|---|
| Accessibility snapshot with refs (`browser_snapshot`, aria "ai" mode) | Yes. Refs are the reliable way to target elements without coordinates | Used, mostly to a file; every tool click used a ref | Vendored injected script in a content world, or text-extraction SPI node ids (spikes 6, 8) | **v1.** Write the full snapshot to a file, return only a summary inline (title, URL, interactive elements in view) |
| Plain text or Markdown of the page (no Playwright tool) | Yes, the most common read | Most evaluates and most scripts | `innerText` in an isolated world (public), or text-extraction PlainText/Markdown (SPI) | **v1**, as `read` mode `text` or `markdown`, spilled to a file above a size cap |
| Snapshot diff after each action (`r1`, changes since) | Saves rereads after small changes | Not separable in the data | Diff two snapshot texts | **v1.x.** v1 actions return a one-line outcome, URL, title and a page-changed flag |
| `browser_find` | No, once snapshots are files: Claude Code's own Grep and Read do this, with no new tool | Rare | - | **Never** |
| Element-scoped or depth-limited snapshot | Marginal | Not used | Injected script option | **Later** |
| Bounding boxes in the snapshot | Only for coordinate clicking | Not used | Script rects | **Later**, with coordinate input |
| Screenshot (`browser_take_screenshot`) | Occasionally: charts, canvas, checking a page before handoff | Rare | `takeSnapshot`, public. Works without a visible window, misses WebGL and video | **v1**, viewport or element, to a file only |
| Full-page screenshot | Rarely | Not used | Scroll and stitch | **Later** |
| Console messages | Debugging a broken site, not doing a task | Not used | Page-world `console` wrapper, which the page can detect, or Web Inspector SPI | **Later** |
| Save as PDF (`browser_pdf_save`) | Plausible for receipts and statements headed to a document archive; unproven | Not used | `createPDF`, public, about half a day | **v1.x** |

### Acting on the page

| Feature | Agent need | Evidence | Native route | Tier |
|---|---|---|---|---|
| Click by ref (`browser_click`) | Yes | Used; clicks in about 80% of scripts | Trusted input: `NSEvent` or text-extraction SPI (spike 1) | **v1** |
| Target by role and name, or by text, as well as by ref | Yes. It is what the agent reached for whenever it scripted | Role or text locators in about 80% of scripts | Injected selector engine; SPI `searchText` | **v1**, accepted by `click` and `fill` |
| Fill fields (`browser_type`, `browser_fill_form`) | Yes | No tool calls; fills in about a third of scripts | DOM fill plus trusted text insertion, or SPI `textInput` | **v1**, one `fill` tool taking several fields |
| Select an option (`browser_select_option`) | Yes, forms | Not used | Injected `selectOptions`; SPI handles native popups | **v1**, folded into `fill` |
| Per-key typing (`press_sequentially`, `keydown`, `keyup`) | Yes for split one-time-code boxes and keydown-driven widgets | The UniFi MFA used six boxes | `NSEvent` key events (spike 1). SPI `keyPress` takes only 8-bit text | **v1**, as a `fill` option, not three tools |
| Press a key or chord (`browser_press_key`) | Yes: Enter, Escape, Tab, arrows | Keyboard in about a fifth of scripts | `NSEvent` | **v1** |
| Check and uncheck | Same as click | Not used | - | **Never** as separate tools |
| Double click, modifier clicks | Rarely | Not used | Click count and modifier flags on `NSEvent` | **v1.x**, as `click` parameters if spike 1's `NSEvent` route works |
| Hover (`browser_hover`) | Sometimes: hover menus, tooltips | Not used | No public route: SPI `_simulateMouseMove:` or text-extraction hover | **v1.x** (spike 1) |
| Drag and drop, dropping files on the page | Rare in account work | Not used | `NSEvent` drag sequence; file drop unclear | **Later** |
| Mouse by coordinates (`vision` capability) | Canvas apps, maps | Not used | `NSEvent` at a point; SPI click by location | **Later** |
| File upload (`browser_file_upload`) | Occasionally: upload a document | Not used | `runOpenPanelWith` delegate returns the files (public); needs a trusted click (spike 1) | **v1.x** |
| Downloads (Playwright's `Download` events) | Yes, occasionally: statements, backups, exports | No tool calls; the UniFi plan began with a config backup | `WKDownload`, public: save to a per-session folder and report the path | **v1.x** |
| Dialogs (`browser_handle_dialog`) | Must never hang; rarely a real decision | Not used | `WKUIDelegate` panels, public | **v1: a policy plus the `dialog` tool (user, 2026-12-23).** Accept alerts at once and report their text. Hold confirms and prompts and report them; the agent answers with `dialog`, or in advance with click's `acceptDialogs`, so a destructive "Are you sure?" is never confirmed by accident. Other calls on the tab return at once while a dialog is held |
| Run JavaScript (`browser_evaluate`) | Yes | Second most used | `callAsyncJavaScript`, page or isolated world | **v1**, result capped and spilled to a file |
| Run Playwright code (`browser_run_code_unsafe`) | The need is real; the form is wrong. It is remote code execution in the server process | Most used; loops in about half | Playwright code cannot run here. Equivalents below | **Never** as is |
| `steps`: a sequence of actions with one combined result | Covers most of what the scripts did: click, settle, read, in one call | See above | Built on the other tools | **v1** |
| App-side scripting: JavaScript in a JavaScriptCore context with an Offstage API (`goto`, `click`, `fill`, `read`, `wait`) that survives navigation | Covers the loops ("for each device, open it and read its settings") without code execution in the app | About half the scripts looped | `JSContext`, public; bridges to the same session | **v1.x** |

### Waiting and flow

| Feature | Agent need | Evidence | Native route | Tier |
|---|---|---|---|---|
| Settle after every action (`--timeout-settle`) | Yes. The biggest reliability and speed lever | Fixed sleeps in about 90% of scripts; nearly all `wait_for` calls were fixed times | Navigation delegate, a DOM-quiet probe, and an in-flight request count from SPI `_resourceLoadDelegate` (spike 3) | **v1** |
| Wait for a condition (`browser_wait_for`) | Yes | Used | Poll in an isolated world; URL by KVO | **v1**, plus a URL condition, which the agent needed through `waitForURL` |
| Actionability checks (visible, stable, receives events, enabled, editable) | Partly. The hit-target check stops a click landing on whatever covers the element, which matters on real accounts. The long retry loop matters less, because an agent can retry | - | Injected `elementState` and hit test. The animation-frame "stable" check fails in hidden views (`native-app-research.md` §4), so use a timer | **v1**, slimmed: visible, enabled and hit target, at most 5 s. On failure, name the covering element |
| Auto-dismiss overlays (`addLocatorHandler`) | Cookie banners and sign-up nags waste tokens and block clicks | Not used | Cookie-banner content rule lists, or per-site handlers | **Later** |

### Tabs and sessions

| Feature | Agent need | Evidence | Native route | Tier |
|---|---|---|---|---|
| Navigate, back, forward, reload | Yes | Third most used | `WKWebView` load and history, public | **v1**, one `navigate` tool |
| Tabs: list, new, select, close | Yes | Used | One `WKWebView` per tab | **v1** |
| Popups and OAuth windows become tabs | Yes, for logins | - | `createWebViewWith`, public | **v1** |
| Tab in a separate, signed-out context (`isolatedContext`) | Sometimes: a clean view next to the signed-in one | More than half of tab calls | Non-persistent data store | **v1.x** |
| Close (`browser_close`) | The agent wants to end. In Offstage this means "release this session's pages" | Used | Unload tiers 2 and 3 | **v1** |
| One isolated profile per named profile, running concurrently (was "per Claude session"; changed by the user on 2026-12-23, docs/decisions.md "Persistence model") | Yes, the core of Offstage | `feasibility.md` §6 rank 3 | One data store per profile; a profile per project folder by default; sessions sharing a profile are told about each other | **v1** |
| Reattach after `/mcp` reconnect (the CLI's named sessions) | Yes | - | Registry keyed by `CLAUDE_CODE_SESSION_ID` | **v1** |
| Resize, viewport size | Rarely; a fixed desktop size is fine | Not used | View frame | **Never** as a tool; fixed desktop default |

### Network

| Feature | Agent need | Evidence | Native route | Tier |
|---|---|---|---|---|
| Session-authenticated HTTP (`request.get` inside scripts; not a Playwright MCP tool) | Yes. Reading a site's JSON API beats scraping its pages | About 15% of scripts; the full configuration came back as JSON | Page-context `fetch` for same-origin with cookies. For cross-origin, `URLSession` with cookies copied from the store, values never shown to the model [INFERRED] | **v1**, a `fetch` tool with bodies to files and tokens redacted |
| Request list and detail (`browser_network_requests`, `_request`) | Yes, to find those API calls in the first place | Used | No public per-request API. List through SPI `_resourceLoadDelegate`: URL, method and status, no bodies. Bodies by re-fetching GETs through the session, which avoids patching `fetch` where the page can see it [INFERRED] | **v1.x**, first in line |
| Mock, abort or modify requests; offline; HAR replay; WebSocket routing | No. These are test features, and rewriting live responses on a real account is dangerous | Not used | Not possible without a proxy | **Never** |
| Blocked origins, ad and tracker blocking | For efficiency and fewer tokens; Playwright itself says its origin lists are not a security boundary | Not used | `WKContentRuleList`, public | **Later** |
| User agent | Yes. The headless Chrome user agent appeared to get the UniFi sign-in blocked | Section 2 | `customUserAgent` matching Safari; native `navigator.webdriver` is already false | **v1**, as a default, not a tool |
| Extra HTTP headers | No | Not used | - | **Never** |
| Accept self-signed certificates (`--ignore-https-errors`) | Yes for LAN devices: a gateway's local API, self-hosted services | Section 2 | Server-trust challenge in the navigation delegate, public | **v1.x**, per-host exceptions you approve from the menubar, never a global switch |
| Proxy | Rarely | Not used | `proxyConfigurations`, public | **Later** |
| HTTP basic auth (`httpCredentials`) | Rarely | Not used | Auth-challenge delegate, filled from 1Password | **Later** |
| Client certificates | No | Not used | - | **Never**, for now |

### Storage and persistence

| Feature | Agent need | Evidence | Native route | Tier |
|---|---|---|---|---|
| Cookie, localStorage and sessionStorage tools (15 tools in `storage`) | No. They put session secrets into the model's context, and persistence is Offstage's job, not the agent's | Not used | `WKHTTPCookieStore` | **Never** as agent tools. `evaluate` can still read storage that is not httpOnly |
| Save and restore storage state | Internal only, for seeding sessions from a vault | Not used | Cookie export plus `fetchData` and `restoreData` (spike 7) | **v1**, internal, per the persistence design |
| Persistent logins, with an opt-out | Yes (requirement 4) | Playwright's most-reported gap | Data store per identifier | **v1** |
| Device-trust prompts ("trust this browser?") | A policy: trusting makes sense in a persistent profile, not in an ephemeral one | The agent declined in the UniFi task | Agent guidance plus a per-session flag | **v1.x** |
| "Forget this site" for the human | Convenience | - | Remove its data records | **Later**, as a menubar action |

### Credentials and identity

| Feature | Agent need | Evidence | Native route | Tier |
|---|---|---|---|---|
| `--secrets` file substitution | Replaced by 1Password fill | - | - | **Never** (replaced) |
| Redacting tokens in URLs and responses (`--redact-url-params`) | Yes: OAuth codes, device tokens | The agent deleted a token-bearing response by hand | Response-layer redaction | **v1** |
| Virtual WebAuthn authenticator (`context.credentials`) | Only for passkeys the agent itself owns | Not used | Page-world shim plus CryptoKit | **Later** (passkeys are secondary, per `decisions.md`) |

### Emulation and environment

| Feature | Agent need | Evidence | Native route | Tier |
|---|---|---|---|---|
| Device descriptors, mobile, touch (`--device`, `--mobile`) | No. Playwright says mobile pages are lighter and save tokens, but mobile sites hide features and push app installs | Not used | User agent plus width | **Never** for v1; at most a later token experiment |
| Permissions and geolocation | A policy, not a tool: deny camera, microphone and location by default, and tell the human when a site insists | Not used | Permission delegates, public | **v1**, as a policy |
| Locale, timezone, color scheme, print media, reduced motion, forced colors | No. Your real settings are the right ones | Not used | - | **Never** |
| Fake clock | Test-only | Not used | - | **Never** |
| Other engines (Chromium, Firefox), CDP, extension mode | Out of scope by decision. Playwright MCP stays installed for Chromium-only sites | - | - | **Never** in Offstage |

### Developer and test tooling

| Feature | Agent need | Evidence | Native route | Tier |
|---|---|---|---|---|
| Testing tools (`verify_*`, `generate_locator`, test ids) | Test-only; an agent can simply read the page | Not used | - | **Never** |
| Tracing, video, screencast | Test debugging. Offstage's history covers the audit trail | Not used | - | **Never** as is |
| Action thumbnails in the history | A cheap visual audit trail of what the agent did | - | `takeSnapshot` per action | **Later** |
| Recording human actions as code (`browser_start_recording`) | Reframed: you demonstrate a task in the open window, and the agent gets the step log | Not used | Instrumentation in the revealed window | **Later** |
| Annotate (you draw on the page for the agent) | Reframed for handoff: point at the thing you mean | Not used | Overlay in the revealed window | **Later** |
| Highlight an element | Reframed: show what the agent is about to click when you are watching | Not used | CSS overlay in an isolated world | **Later** |
| Pause, debugger, pick locator, coverage, forced GC | Test-only | Not used | - | **Never** |
| WebMCP (page-registered tools) | Promising if sites adopt it. Page-provided tools are untrusted input | Not used | Unknown whether WebKit ships the API [INFERRED] | **Later**; watch |
| Init scripts and exposed bindings as agent tools | Internal plumbing. As agent tools they are persistent code injection into your profile | `addInitScript` in a few scripts | `WKUserScript`, script message handlers | **Never** as tools |
| `browser_get_config` | No | Not used | - | **Never** |

### Needs Playwright does not cover

| Feature | Why | Depends on | Tier |
|---|---|---|---|
| `request_human`: the agent asks you to step in (CAPTCHA, MFA approval, a judgment call), with a notification, a menubar badge and a real window; blocks until you hand back or it times out | Requirement 3. Playwright has only the dashboard takeover | Spike 10 | **v1** |
| 1Password sign-in and TOTP fill. Values never appear in responses, fills are bound to the frame's real origin, split code boxes are handled, and near rollover it waits for a fresh code | Requirement 2; this was the hardest part of the one real task | Spike 4; spike 1 for per-key typing | **v1** |
| Approval waits: while a 1Password approval is pending, notify you and report "waiting for approval" instead of failing | The Touch ID prompt timed out while you were away | Spike 4 | **v1** |
| Invisibility: no Dock icon, no visible window, no focus stealing | Your decision in `decisions.md` | Spike 1 | **v1** |
| Idle unload tiers | Requirement 5 | Spike 2 sets the defaults | **v1** |
| History logging: visits, tool calls with a human-readable description, handoffs; never values | Requirement 6. Data that is not logged in v1 cannot be reported later | - | **v1**; the report tool is **v1.x** |
| Labeling page content as untrusted in every response | Prompt-injection hygiene, almost free | - | **v1** |
| Submit gate for irreversible actions (payments, deletions) | Safety on real accounts | Spike 11 (`willSubmitForm`) | **Later** |
| Per-session domain allowlist | Limits where an agent can wander | - | **Later** |

## 6. Proposed v1 tool surface

Sixteen tools: the fifteen frozen on 2026-12-17, plus `dialog` added by the user on 2026-12-23 (docs/decisions.md). Playwright MCP's default set is 23 core tools, and its full set is 83 [VERIFIED: source].

| Offstage tool | What it does | Replaces in Playwright MCP |
|---|---|---|
| `navigate` | URL, back, forward, reload; settles before returning; optional `session_name` names the session in the menubar | `browser_navigate`, `_navigate_back`, `_navigate_forward`, `_reload` |
| `read` | `snapshot`, `text` or `markdown`; full page to a file, summary inline | `browser_snapshot`, `browser_find`, `evaluate` used for text |
| `click` | By ref, role and name, or text; `acceptDialogs` flag | `browser_click`, `_check`, `_uncheck` |
| `dialog` | Accept or dismiss the confirm or prompt held on the tab, with optional prompt text | `browser_handle_dialog` |
| `fill` | Several fields at once, including selects; per-key option; optional submit | `browser_type`, `_fill_form`, `_select_option`, `_press_sequentially` |
| `press` | A key or chord | `browser_press_key`, `_keydown`, `_keyup` |
| `wait` | Text appears or disappears, URL matches, or a fixed time | `browser_wait_for` |
| `evaluate` | JavaScript in the page or an isolated world; large results to a file | `browser_evaluate` |
| `fetch` | HTTP through the session's login; body to a file; tokens redacted | `request.*` inside `run_code` |
| `steps` | A sequence of the above, one combined result | Most uses of `browser_run_code_unsafe` |
| `tabs` | List, new, select, close | `browser_tabs` |
| `screenshot` | Viewport or element, to a file | `browser_take_screenshot` |
| `sign_in` | 1Password username and password for the current origin | `--secrets` |
| `fill_totp` | 1Password one-time code | - |
| `request_human` | Ask you to step in; blocks until you hand back | - |
| `close` | Release this session's pages | `browser_close` |

The v1.x additions are `requests` (the network log), `upload`, `hover`, `script` (JavaScriptCore scripting), `pdf` and a history `report`. Downloads, the isolated tab, snapshot diffs and certificate exceptions are parameters or policies, not new tools.

## 7. What this changes for the spikes

- **Spike 1, being built now:** add four cases to the input fixture, since v1 depends on each:
  - a six-box one-time-code input that moves focus on each keystroke, which `fill_totp` depends on;
  - a `<select>`;
  - a click targeted by role and name rather than coordinates;
  - a `confirm()` dialog, to check the dismiss-by-default policy.
- **Spike 3 grows a measurement:** run the same flows with a settle signal (load, DOM quiet, in-flight requests) against fixed sleeps. Settling is the single most valuable reliability feature, judging by how many scripts slept.
- **Spikes 6 and 8 become one reader bake-off.** Plain text is the most-used read, so text-extraction PlainText and Markdown on hidden views is worth testing alongside the vendored snapshot script. If the SPI output is good, the `text` mode costs half a day.
- **Spike 7 gains two small checks:**
  - session-authenticated `fetch`, from page context and through `URLSession` with copied cookies;
  - a self-signed LAN host behind a per-host trust exception.
- **Spike 2 gates no feature.** It sets the idle-unload defaults (how soon to suspend, when to drop views).

## 8. Effect on the estimate

Against the agent-layer table in `native-app-research.md` §4 (29 to 41 days):

| Change | Days |
|---|---|
| Actionability slimmed (no rAF stable loop, no long retry) | -0.5 to -1 |
| Snapshot output slimmed (file spill and viewport summary; diff and `find` moved out) | -1 to -1.5 |
| Tools: 15, several folded | -1 |
| `read` text and Markdown mode | +0.5 to 1 |
| `fetch` | +1 |
| `steps` | +1.5 |
| Page policies: dialogs, permissions, user agent | +0.5 to 1 |
| **Net agent layer** | **about 30 to 42 days, the same as before** |

History moves its report to v1.x, saving 1 to 2 days, and the rest of v1 is unchanged. **v1 stays at about 11 to 16 weeks.** The v1.x list adds about 11 to 16 days, roughly 2.5 to 3 weeks, led by the request log and scripting.

The estimate was already lean. This list's value is keeping it that way, and putting settle, text reading, `fetch` and `steps` into v1, where the evidence says the work is.

## 9. Summary table

| Tier | Feature | Rough days | Depends on |
|---|---|---|---|
| v1 | Session isolation, persistence with opt-out, reattach | 4-7 (+2-3 host) | Spikes 5, 7 |
| v1 | `navigate`, tabs, popups, `close` | 2-3 | - |
| v1 | Settle after actions; `wait` with URL | 2-3 | Spike 3 |
| v1 | `read`: snapshot with refs, to a file with a summary | 3-5 | Spikes 6, 8 |
| v1 | `read`: text and Markdown | 0.5-1 | Spike 8 (if SPI) |
| v1 | `click` and `fill` by ref, role or text; per-key typing; selects; `press` | 4-6 | Spike 1 |
| v1 | Slim actionability with hit-target check | 1.5-2 | Spike 1 |
| v1 | Frames: same-origin now, cross-origin per spike | 3-4 | Spike 9 |
| v1 | `evaluate`, `fetch`, `steps` | 3-3.5 | - |
| v1 | `screenshot` to a file | 0.5 | - |
| v1 | Page policies: dialogs, permissions, Safari user agent | 0.5-1 | - |
| v1 | Redaction of secrets, URL tokens and response tokens; untrusted labeling | Part of 1Password | - |
| v1 | 1Password sign-in, TOTP, approval waits | 6-9 | Spikes 4, 1 |
| v1 | `request_human`, menubar, real-window reveal | 5-8 | Spike 10 |
| v1 | Invisibility, no focus stealing | Part of input | Spike 1 |
| v1 | Idle unload tiers | 2-3 | Spike 2 |
| v1 | History logging | 2-3 | - |
| v1.x | Request log (`requests`) | 2 | SPI `_resourceLoadDelegate` |
| v1.x | Snapshot diffs | 1.5-2 | Spike 6 |
| v1.x | JavaScriptCore scripting (`script`) | 3-5 | - |
| v1.x | `upload`, downloads | 1-1.5 | Spike 1 (file chooser) |
| v1.x | `hover`, double and modifier clicks | 0.5-1 | Spike 1 |
| v1.x | Isolated tab | 0.5 | - |
| v1.x | Per-host certificate exceptions | 0.5-1 | Spike 7 |
| v1.x | Device-trust policy | 0.25 | Spike 7 |
| v1.x | History `report` | 1-2 | - |
| v1.x | `pdf` | 0.5 | - |
| Later | Coordinate input, drag and drop, full-page screenshot, scoped snapshots | 2-4 | Spike 1 |
| Later | Console capture | 0.5 | - |
| Later | Cookie-banner handling, ad and tracker blocking | 2-4 | - |
| Later | Proxy, HTTP basic auth via 1Password | 1-1.5 | - |
| Later | Agent-owned passkeys | 4-6 | Passkey decision |
| Later | Demonstrate-a-task recording, annotate, highlight, action thumbnails | 5-8 | Spike 10 |
| Later | Submit gate, domain allowlist, forget-site | 2-3 | Spike 11 |
| Later | WebMCP | Watch | WebKit support |
| Never | Mocking and routing, HAR, offline, WebSocket routes | - | Test-only, unsafe on real accounts |
| Never | Storage tools; `--secrets` | - | Puts secrets in model context; replaced by 1Password |
| Never | Testing, tracing, video, codegen, debugger, coverage | - | Test-only |
| Never | Emulation: devices, locale, timezone, media, clock | - | Your real environment is correct |
| Never | `run_code_unsafe`, init scripts and bindings as tools, `find`, resize, config | - | Replaced by safer tools or by Claude Code's own Grep and Read |
| Never | Other engines, CDP, extension mode | - | Keep Playwright MCP for those |

## 10. Sources

- **Playwright MCP tool definitions and capability groups:** `packages/playwright-core/src/tools/backend/*.ts` and `mcp/program.ts` at microsoft/playwright `d4b2d94` (2026-12-16). There are 83 tools, in groups `core`, `core-input`, `core-navigation`, `core-tabs`, `network`, `storage`, `devtools`, `testing`, `vision`, `pdf` and `config`.
- **Playwright API reference:** `playwright-core/types/types.d.ts`, version 1.66.0, in the earlier benchmark's `node_modules`.
- **Playwright docs at main, fetched 2026-12-17:**
  - `getting-started-mcp.md`: capabilities table, snapshot revisions, WebMCP;
  - `getting-started-cli.md`: sessions, idle shutdown, the `show` dashboard;
  - `actionability.md`: the actionability checks;
  - `aria-snapshots.md`;
  - `auth.md`: storage state, including IndexedDB.
- **Usage:** all of your local Claude Code `*.jsonl` transcripts (several hundred files). Only tool names, argument key sets and pattern counts were extracted. No page content, URLs or values are reproduced here.
- **This repo:** `feasibility.md` §6 and §7; `native-app-research.md` §2, §4, §5 and §9; `decisions.md`.
