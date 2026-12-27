# playnice feasibility report

Date: 2026-12-17. Machine: Apple Silicon M4 (24 GB), macOS 27.0.1, Node v26.15.0, Safari 27.0.1, `op` 2.43.0. Tested against `@playwright/mcp` 0.0.87 and Playwright 1.66.0 (webkit-2405, chromium-1259, chromium_headless_shell-1259).

Evidence labels used throughout:

- **[M]** measured or run on this Mac during this study
- **[S]** read from source code or a locally installed package
- **[D]** taken from vendor documentation, an issue tracker or a blog; not run
- **[I]** inferred; not tested

Two research rounds fed this report: eight first-round topic reports, then four adversarial verification runs. Where they disagree, the verification run wins, and the text says so.

## 1. Verdict

playnice is buildable, and it should be a wrapper around `@playwright/mcp`, not a fork. All six requirements are feasible for passwords and TOTP; the user's existing 1Password passkeys are not usable by an agent on any engine, and agent-owned passkeys are a later phase. The shape is a long-lived hub process that hosts one MCP connection per Claude session, a small stdio relay shim, and a Swift menubar app with its own live viewer. Plan on about one week of de-risking spikes and then 6 to 9 weeks of solo full-time work for a v1, with a usable but rough version at about week 3 to 4.

One assumption behind the project does not hold: WebKit is not a memory win. It uses about 2.8x less idle CPU than Chromium's headless shell, and about 25% more memory once pages are loaded [M]. Section 3 covers what that means for the default engine.

## 2. Requirements at a glance

| # | Requirement | Feasible? | How | What upstream already gives | Effort | Main risk |
|---|---|---|---|---|---|---|
| 1 | WebKit engine | Yes | `browserName: 'webkit'` in the per-session config; keep the engine a switch | `--browser webkit` works on this Mac with stock 0.0.87 [M] | 0.5 day, plus 1 day for a startup self-test | Not a memory win [M]; runs the mac26 build on macOS 27 "best-effort" [S]; open system-state bug #44801 [D]; third-party cookies blocked [M] |
| 2 | 1Password passwords + TOTP | Yes | Hub reads items through `@1password/sdk` DesktopAuth and fills with Playwright; the model only sees opaque handles | `--secrets` name substitution and redaction, which leaks on failed fills [M] and has no domain binding or TOTP [S] | 1 to 1.5 weeks | How the DesktopAuth prompt and macOS TCC treat a launchd-run Node hub is untested; needs the user at the keyboard |
| 2b | Passkeys (secondary) | User's 1Password passkeys: no, on any engine. Agent-owned passkeys: yes, later | Playwright's `context.credentials` virtual authenticator, hardened; keys stored as items in a dedicated vault | `context.credentials` works on WebKit and Chromium [M] | 4 to 6 days, deferred | An open question about the shim's origin handling, tracked privately; some sites reject software authenticators [I] |
| 3 | Menubar list, click to open for handoff | Yes, as a live viewer in v1; a real window in v2 | Swift `MenuBarExtra` app; hub streams `page.screencast` frames and accepts input; `browser_request_human` tool | `page.screencast` (public since 1.59) works on headless WebKit at 17 to 19 fps [M]; the upstream Dashboard exists but is not reusable (refuted in verification) | 2 to 3 weeks | Viewer gaps: paste, IME, file pickers, CAPTCHAs that inspect input; a real in-place window needs a rebuilt WebKit embedder and Xcode |
| 4 | Logins carried across sessions, opt-out flag | Yes | One isolated context per session, seeded from an encrypted storage-state vault; per-cookie 3-way merge on save | `storageState({indexedDB:true})` round-trips cookies, localStorage, IndexedDB [M]; no automatic write-back [S] | 1 to 1.5 weeks | Merge correctness around logout and token rotation; silent iframe SSO fails on WebKit [M] |
| 5 | Unload after idle timeout | Yes | Hub's own timer: save state, record tab URLs, close the context; restore on next call | `--idle-timeout` exists in the stock CLI [M] but is not reachable through `createConnection` (refuted in verification) [M] | 2 to 3 days | Upstream idle behavior has flip-flopped; in-page state is lost on unload |
| 6 | Browsing history for reports | Yes | Hub logs tool calls and `framenavigated` to SQLite via `node:sqlite`; report tool and CLI | `--save-session` writes a per-workspace markdown log with full args [S]; nothing queryable | 3 to 5 days | Redaction of URLs and arguments; tool argument schemas change upstream |
| - | Foundation: hub, shim, signing, launchd | Yes | Signed Node hub as an `SMAppService` agent; raw JSON-RPC stdio shim | `createConnection(config, contextGetter)` is exported and typed [S] | About 1.5 weeks | Maintainer calls the API "for experimentation mostly" [D]; TCC behavior under launchd untested |

## 3. The WebKit question

### What was measured

The clean benchmark (verification run `clean-benchmark`) supersedes the first-round benchmark. It ran each engine strictly one at a time, three reps with rotated order, on a private clone of the browsers directory so processes could be attributed by executable path. Memory is `footprint` (deduplicated physical footprint), with summed `ps` RSS alongside. Pages: BBC News, GitHub playwright, Wikipedia "Apple Inc.", react.dev/learn, MDN JavaScript. 36 runs, 0 load errors.

Medians of 3, footprint MB / RSS MB [M]:

| Scenario | WebKit headless | Chromium headless-shell | Chromium new-headless |
|---|---|---|---|
| Cold, 0 pages | **14.8** / 84 (2 procs) | 26.5 / 147 (3) | 53.6 / 276 (4) |
| 1 page | 285 / 578 | **174** / 442 | 325 / 903 |
| 5 tabs, 1 context | 954 / 1878 | **765** / 1355 | 1010 / 1836 |
| 3 contexts x 2 pages | 1136 / 1784 | **915** / 1417 | 1162 / 2297 |
| After closing all contexts | 59 / 230 | **51** / 222 | 135 / 424 |
| 5 tabs after 120 s idle | 849 / 1334 | **600** / 1074 | 687 / 1246 |
| Idle CPU over 120 s (whole tree) | **2.1 s** | 5.8 s | 6.0 s |
| Idle energy-impact score (`top`, 30 s) | **3.4** | 7.7 | 8.3 |
| Cold launch | 232 ms | **189 ms** | 601 ms |
| Leftover processes after `browser.close()` | 0 | 0 | 0 |

Run-to-run spread was 1 to 3 MB for cold and after-close numbers and about 5 to 10% for loaded states.

### What it says

- **Memory: WebKit loses once a page is loaded.** It is 25% above headless-shell at 5 tabs (954 vs 765 MB) and 24% above with three contexts (1136 vs 915 MB). Its cold advantage (about 12 MB) is gone after the first page. Marginal cost per extra page is roughly 170 MB against 150 MB.
- **Idle CPU: WebKit wins by about 2.8x** (2.1 vs 5.8 CPU-seconds per 120 s). The first round said 3 to 4x; that was slightly high. The absolute gap is small: about 1.7% versus 5.8% of one core for five loaded tabs.
- **The first-round result was not a measurement artifact.** RSS does overstate everything by 1.8 to 2x and WebKit slightly more, but the ordering is the same under `footprint`, and concurrent probes were not the cause.
- **Chromium frees more memory on its own while idle** (minus 22% for headless-shell against minus 11% for WebKit over 120 s).
- **Chromium new-headless is the worst choice on every axis** and should never be a default.
- **Teardown is clean on all three.** Closing contexts drops the tree to a 51 to 59 MB floor (135 MB for new-headless), and `browser.close()` left zero processes in all 36 runs.

Caveats: live sites, three reps, one 120 s idle window per run, `top`'s coarse energy score rather than `powermetrics`, and Playwright's WebKit is a patched MiniBrowser-style build, not Safari.

### Recommended default

**Build engine-neutral; default to Chromium headless-shell; make WebKit a one-flag opt-in (`--engine webkit` or per-profile config).** The wrapper design is engine-neutral anyway, so this costs almost nothing and the default can be flipped later.

Reasoning:

1. Requirement 5 erases most of WebKit's one advantage. An unloaded session costs zero CPU on either engine. Lower idle CPU only matters during the window between the last tool call and the unload (15 minutes by default in the proposed design), and there it is worth about 4% of one core.
2. What is left is memory under active use, where headless-shell is about 190 MB lighter at five tabs. On a 24 GB machine neither difference is large. The efficiency case is close to a wash, so the default should be decided on risk and compatibility.
3. On risk, WebKit is behind on several counts:
   - Open issue #44801: a WebKit regression since 1.65.0 that can write stale notifyd state back to the system, reported to leave all app windows invisible to accessibility clients after unlock [D]. An always-on hub is in the precondition every day.
   - Playwright caps macOS at 26, so macOS 27 silently runs the mac26 build [S]. A future private-API break shows up as a crash.
   - WebKit blocks third-party cookies outright, including for a host that set cookies first-party earlier in the session [M]. Silent iframe SSO fails.
   - No `page.pdf()` [M], no CDP, no extension loading, and so no route to 1Password's Agentic Autofill.
4. WebKit's real points in its favor: lower idle CPU and energy [M], better media codecs (HEVC) [M], no Dock icon when headless [M] (Chromium's headless shell is also faceless), headed WebKit does not steal focus [D], and the v2 in-place window reveal exists only for WebKit [M].

Choose WebKit as the default instead if battery life matters more than memory and sessions are kept loaded for long periods (long idle timeouts, or unloading turned off). The data supports that choice for CPU only.

A side note on today's setup: `npx @playwright/mcp --headless --isolated` with no `--browser` uses the `chrome` channel, that is, branded Chrome [S]. That configuration was not benchmarked; if it behaves like the new-headless row [I], both headless-shell and WebKit are an improvement on what is running now.

What is running now, observed at the end of this study [M]: long-lived `@playwright/mcp` servers in open Claude Code sessions kept their browsers loaded for days, and one Node process sat at 2.4 GB RSS, consistent with the unbounded `Tab._requests` growth fixed upstream after 0.0.87 (#44777) [I]. This is requirement 5's case in miniature.

## 4. Recommended architecture

### Fork or wrapper

Do not fork. `@playwright/mcp` 0.0.87 is a four-file shim; the server lives in the microsoft/playwright monorepo under `packages/playwright-core/src/tools/` and ships inside a single 3.7 MB `lib/coreBundle.js` [S]. A fork means building and publishing your own playwright-core against about 116 commits per quarter in `tools/` [M, counted via `gh api`] and an exact daily-alpha pin. The exported `createConnection(config, contextGetter)` lets a wrapper own the `BrowserContext` instead [M].

That API is usable but not a contract. Its signature is identical across all 15 commits since 2025-09-03 [M], yet a maintainer described it as "for experimentation mostly ... you are on your own" (playwright-mcp #1038) [D]. Pin exact versions and keep a regression suite.

### Topology

```
 Claude Code session A            Claude Code session B
        | stdio                          | stdio
 +--------------+                 +--------------+
 | playnice mcp |                 | playnice mcp |    shim: raw JSON-RPC relay,
 | (shim)       |                 | (shim)       |    no Playwright code, 33-40 MB
 +------+-------+                 +------+-------+
        |   hello {session id, project dir, ppid}  |
        +----------------+   +---------------------+
                         v   v      unix socket, mode 0600
        +------------------------------------------------+
        | playnice-hub  (signed Node, launchd agent)     |
        |                                                |
        |  wire filter: redaction, tool policy, history  |
        |  per session: createConnection(config, getter) |
        |  session manager: idle, linger, reattach       |
        |  state vault (AES-256-GCM, key in Keychain)    |
        |  1Password SDK client (DesktopAuth)            |
        |  history.sqlite (node:sqlite, WAL)             |
        |  watchdog: heap/RSS, recycle on unlock         |
        +--------+------------------------+--------------+
                 | Playwright             | control socket:
                 v                        | session list, frames, input
        +------------------+     +--------+-------------------+
        | one headless     |     | Playnice.app (Swift)       |
        | browser, one     |     | menubar list, live viewer, |
        | context/session  |     | "Hand back to Claude"      |
        +------------------+     +----------------------------+
```

### Decisions, including where the red team overturned round one

1. **The MCP logic runs inside the hub; the per-session process is only a relay.** Round one proposed a per-session process that ran `createConnection` and attached to a bound hub browser. Measured against that design [M]:
   - A SIGKILLed per-session process leaves its context orphaned in the hub, still holding cookies; orphans accumulated 1, then 2.
   - Claude Code's shutdown sequence (SIGINT, SIGTERM at 100 ms, SIGKILL at 500 ms [D]) kills Node in 2 to 12 ms, so nothing flushes. In the hosted design the hub sees the socket close and saves state plus closes the context in 3 to 11 ms.
   - Memory per session process: 112 to 127 MB RSS direct, 33 to 40 MB for a relay shim.
2. **The shim is a raw byte relay, not an outer MCP server.** It passes roots, progress, cancellation and newer protocol versions through untouched (upstream does not yet support MCP 2026-07-28, #44713 [D]). It reads `CLAUDE_CODE_SESSION_ID` and `CLAUDE_PROJECT_DIR`, which Claude Code sets for stdio MCP servers [M], and sends them in a hello line.
3. **stdio, not Streamable HTTP.** Running the hub as an HTTP MCP server was refuted: HTTP loses the per-session environment, gets a 60 s per-request timeout and a 5-minute idle tool timeout (against none and 30 minutes on stdio), and needs the hub running before Claude starts [M, D].
4. **The hub owns idle unload.** `createConnection` builds its backend with no idle timer; with `timeouts.idle=1000` the context was still open after 2.5 s [M]. This refutes the first-round suggestion to reuse upstream's timer through this path.
5. **Known `contextGetter` edge cases to handle** [M]:
   - `browser_close` and `server.close()` leave the getter's context open; the hub must close it.
   - `browser_tabs {action:'new', isolatedContext}` creates a context the getter never sees; strip that argument.
   - `browser.isolated: true` together with a getter throws; never set it.
6. **Do not call `Browser.bind()` on the hub.** A bound socket lets any same-user process enumerate every session's contexts and read their cookies [M].
7. **Do not reuse the upstream Dashboard.** Its entry point is not exported, it groups sessions by browser (one hub shows as one entry), its close action closes every context, and `dashboardController.ts` had 52 commits in 12 months [M, S]. Build a small viewer on the public `page.screencast` API.
8. **The wire layer is the security choke point.** Two leaks were demonstrated on 0.0.87 [M]:
   - A failed `browser_type` or `browser_fill_form` returns the raw secret in the Playwright call log (`fill("hunter2-...")`); the error path skips redaction.
   - In any process hosting several sessions, one session's unhandled rejection, with its URL and unredacted secret, appeared in another session's next response.

   The hub therefore redacts the union of all live secret values on every outgoing frame, errors included. If cross-session isolation keeps causing trouble, fall back to one forked child per session behind the same hub socket.
9. **Tool policy.** Block `browser_run_code_unsafe` by default. Expect argument schemas to change (`ref` became `target` on `browser_click` in April 2026 [S]); anything that inspects arguments needs tests.
10. **Long-lived hub hygiene.** Upstream optimizes for short-lived servers; an unbounded `Tab._requests` leak (#44777) was fixed only after 0.0.87 [D]. Add a heap/RSS watchdog and recycle the browser when idle.
11. **Process accounting by executable path.** WebKit's XPC helpers are reparented to launchd (ppid 1) and do not inherit environment tags, so a process-tree walk misses them [M]. Give the hub a private browsers directory and match on its path prefix.
12. **Event-loop contention is not a concern.** Another session's cheap calls stayed at p50 1 ms, max 60 ms, while one session ran 1.8 MB snapshots [M].

### Persistence design (requirement 4)

Verification run `webkit-persistence` settled what round one could only infer (its WebKit download had stalled).

- **Use a storage-state vault, not a shared `userDataDir`.** WebKit takes no profile lock: two processes both launch on one directory, each caches its own reads, and neither sees the other's writes until restart [M]. No data was lost in three runs, but there is no protection.
- **What a persistent WebKit profile loses and the vault keeps:** session cookies (no `Expires`) are gone after a relaunch, but `storageState` exports them (`expires=-1`) and restores them [M].
- **What neither carries:** `sessionStorage`, open tabs, in-memory page state [M]. The hub records tab URLs itself.
- **`indexedDB: true` is required** or IndexedDB is silently missing after restore [M]. Storage is collected only for origins with an open page [S], so save before closing pages.
- **Merge rule.** Contexts seeded from one snapshot are isolated, so a logout in one leaves the other logged in. Overwrite-on-close and union merges both resurrect a logged-out session cookie [M]. A per-cookie 3-way merge against the base snapshot taken at seed time behaved correctly [M]: deleted means delete, added means add, changed means update, unchanged means leave alone. Autosave every 30 to 60 s and on close, inside one process. Whole-origin last-writer-wins for localStorage and IndexedDB [I].
- **Open heuristic:** treating an explicit delete as a logout that should also drop sibling cookies rotated afterward. Not tested against real SSO logouts.
- **Cost:** adding a state-seeded context to a running browser took 610 ms against 527 ms for an empty one, with a heavy 2.2 MB state [M]. Keep one browser alive and create contexts.
- **Opt-out flag** skips both seeding and write-back. Add `--profile <name>` and an origin denylist for single-seat sites such as banks.
- **At rest:** AES-256-GCM, key in the Keychain, files 0600 under `~/Library/Application Support/playnice/` (not `~/Library/Caches`, which is purgeable). The file is as sensitive as the logged-in sessions it holds.
- **Round-one correction:** "Chromium refuses a second launch on the same profile" is true only for full Chromium. The default headless shell did not refuse, took 4.1 s, and silently lost a localStorage write [M].

### Idle unload (requirement 5)

On timeout: merge `storageState` into the vault, record each tab's URL and title, close the context, and mark the session unloaded in the menubar. Close the browser itself after a longer timeout when no contexts remain. On the next call: recreate the context from the vault, reopen the tabs, and prepend a note to the tool result saying that in-page state (form input, scroll, `sessionStorage`) was lost. Count in-flight calls and pause the timer while a handoff viewer is open. Lost for good on unload: DOM state, JS heap, websockets, in-progress downloads.

### History (requirement 6)

One SQLite database written only by the hub, WAL mode, using `node:sqlite` (works on Node 26.15, so no native addon) [M]. Tables for sessions, tool calls, page visits, credential events (never values), handoff events and resource samples. Strip query strings and fragments by default, never log typed text, 90-day retention. Expose `playnice_history_report` as an MCP tool and a read-only CLI. Nothing upstream or in the surveyed alternatives does this.

### Human handoff (requirement 3)

- **v1: live viewer.** The hub runs `page.screencast` in-process and streams JPEG frames to the Swift app; the app sends mouse and keyboard back. Add paste and IME through `keyboard.insertText`, file choosers through `NSOpenPanel` plus `setFiles`, and a short human lease so agent calls wait while the human types. With passkeys demoted, a real window buys little in v1, because Playwright's WebKit has no platform authenticator either way [M].
- **Agent side:** a `browser_request_human({reason, timeout_s})` tool that badges the menubar, posts a notification, blocks, and emits progress notifications every 15 to 20 s so Claude Code's 30-minute idle tool timeout does not fire [D]. It returns when the human clicks "Hand back to Claude".
- **v2: real window (WebKit only).** A prototype revealed a running headless WebKit page as a titled on-screen window and hid it again with JS state intact [M]. It used `DYLD_INSERT_LIBRARIES`, which works because Playwright.app is ad-hoc signed with no hardened runtime [M]; Playwright's own launcher depends on `DYLD_FRAMEWORK_PATH`, so that is unlikely to change [I]. Unsolved: targeting the right window when several contexts share one browser, real human keystrokes (untested), and Xcode is not installed (Command Line Tools only), which the clean route of rebuilding the embedder needs.
- **Relaunch headed** with the saved state is the fallback of last resort; it loses in-flight MFA challenges.

## 5. 1Password design

### How the hub authenticates

| Mode | Use | Notes |
|---|---|---|
| `@1password/sdk` DesktopAuth | **Default** | GA since SDK 0.4.0 [D]. The SDK loads a dylib from 1Password.app (present on this Mac [M]). Authorization is per process and per account, lapses after 10 minutes of inactivity, and is revoked when 1Password locks [D]. The prompt names the requesting executable, which is one reason the hub is a single, signed, distinctly named binary rather than `node`. |
| Service account | Optional, for unattended use | Cannot reach Personal or Private vaults [D], which forces a dedicated "playnice" vault. That is good for least privilege, but copied items go stale when passwords rotate. Token in the Keychain. |
| `op` CLI | Avoid in the hub | Authorization is scoped to a tty [D]; a launchd process has none. Community reports describe repeated TCC prompts in that case [D]. A per-session process shelling out to `op` might also let Claude's own Bash tool ride the same authorization [I, untested]. |

None of the DesktopAuth behavior was exercised hands-on, because the study was barred from touching 1Password. It is the first open question in section 11.

Round one's source-map and landscape reports suggested `op read`; the dedicated 1Password report's SDK recommendation supersedes that.

### Secret hygiene

- The model never sees values. Tools take opaque handles:
  - `credentials_for_page()` returns titles, username hints, and whether TOTP exists.
  - `credentials_fill({handle, usernameRef, passwordRef, submit})`.
  - `totp_fill({handle, ref})`.
- Do not use upstream `--secrets` for this: it has no domain binding, no TOTP, and leaks on failed fills [M].
- Every resolved value joins a redaction set applied at the wire layer to all sessions' output.
- **Fill lock.** Between fill and submit, block `browser_evaluate`, `browser_run_code_unsafe`, snapshots, screenshots and network-body tools for that tab; clear the fields if the submit fails. Exact-match redaction can be defeated by encoding (for example `btoa`), so this gating is the real control.
- Keep fill parameters out of traces and out of the history database. Log an audit event (time, session, origin, item ID, outcome) and nothing else.
- TOTP comes from `secrets.resolve("op://.../one-time password?attribute=otp")` [D].

### Domain binding

- Neither the SDK nor the CLI searches by URL [D]. The hub caches item overviews (`websites[]` with `autofillBehavior`), which are not secret, and matches them itself.
- Bind to the origin of the **target element's frame**, not the top-level page. Match by registrable domain, honoring `ExactDomain` and `Never`. Require HTTPS except on localhost. Give the model no override.
- Optional: a first-use approval per (session, item) in the menubar, since DesktopAuth's Touch ID covers the whole hub process.

### Passkeys (later phase)

- **The user's existing 1Password passkeys cannot be used by an agent on any engine.**
  - Playwright's WebKit: `isUserVerifyingPlatformAuthenticatorAvailable()` is false and `navigator.credentials.create()` throws `NotAllowedError` [M]. Playwright.app lacks the `com.apple.developer.web-browser.public-key-credential` entitlement [M], which Apple grants only to real browsers after review [D].
  - 1Password exports passkeys only from iOS and Android [D].
  - 1Password's own agent products exclude passkeys [D].
  - On WebKit, the human cannot use them in a handoff window either; handoff has to be password, TOTP or a recovery method.
- **Agent-owned passkeys are feasible later.** `context.credentials` (Playwright 1.61+) registered and asserted on both engines [M]. playnice would generate a separate passkey per site, store the key as an item in the playnice vault, and let the user revoke it per site. Unknown: whether target sites accept a software authenticator with no attestation [I].

### An unconfirmed finding about a third-party testing API

One unconfirmed finding about Playwright's `context.credentials` testing API is tracked privately (`ofs-0y0.29`). It has no public write-up here until it is verified and reported through the upstream project's security policy. Agent-owned passkeys stay deferred, and a design for them has to treat the origin the page supplies as untrusted.

## 6. What reviewers say Playwright and Playwright MCP lack

Ranked by relevance to a personal macOS agent browser. Sources are upstream GitHub issues (read through `gh api`) and blog posts; Reddit and Hacker News were reached only secondhand. Most upstream issues are closed in bulk, so "closed" is weak evidence of a fix.

| Rank | Gap | Evidence | Disposition |
|---|---|---|---|
| 1 | Login state does not persist across sessions; `--storage-state` loads but never writes back | #367, #403, #238, #1388; maintainers declined named persistent sessions in #1530 | **playnice should address** (requirement 4) |
| 2 | No human handoff for CAPTCHA, MFA, approvals | No first-party tool; cloud products and third-party forks have one; #1888 | **playnice should address** (requirement 3) |
| 3 | Concurrent sessions collide on one profile | #891 (+11), #769, #893 | **playnice should address** (hub with one context per session) |
| 4 | Orphaned and zombie browser processes | #1769, #1795 (253 Chrome processes in 2 days); Claude Code orphan issues | **playnice should address** (hub owns lifetime). Note: verification found WebKit dies with its Node owner within 1 s; the 43 stale registry files in round one were stale descriptors, not live browsers [M] |
| 5 | Secrets reach the model | #1566 (password in snapshot, closed); failed-fill leak reproduced on 0.0.87 [M] | **playnice should address** at the wire layer; the failed-fill leak is not fixed upstream |
| 6 | Token bloat from snapshots | #889 (+13), #395 (+14); blog claims of 4x savings for the CLI are contested | **Upstream already fixed, partly** (`--snapshot-mode none`, snapshot diffs in 0.0.87); playnice only picks defaults |
| 7 | Bot detection and Cloudflare walls in headless mode | #1888: headed 200, headless 403 | **Out of scope** for stealth; playnice's answer is the handoff viewer. `navigator.webdriver` is true on both engines [M] |
| 8 | Headed windows steal focus | #1888; PR #41282 closed unmerged | **playnice should address** by staying headless with a viewer; WebKit headed does not steal focus [D] |
| 9 | No usage history | Nobody asks upstream; nothing surveyed ships it | **playnice should address** (requirement 6) |
| 10 | Extension mode is Chrome/Edge only | #1035, README | **Out of scope**; an accepted cost of not attaching to a real browser |
| 11 | iframe and shadow DOM bugs, tab sprawl, downloads | #1910, #1911 (open, 2026-12-17), #1299 | **Out of scope**; upstream fixes these one at a time |
| 12 | Missing evaluate, codegen, video, custom tools | #424 (+25), #442 (+18) | **Upstream already fixed** |
| 13 | Too many tools | Community wrappers | **Upstream already fixed, partly** (`--caps` gating) |

## 7. Clean macOS integration

Ranked by how badly each can hurt an always-on menubar tool.

| Rank | Issue | Evidence | Mitigation |
|---|---|---|---|
| 1 | WebKit notifyd regression #44801: stale system notification state written back on page creation; reported to leave windows invisible to accessibility clients after unlock | Open upstream, since 1.65.0 [D]. The red team found the screen locked and `shieldWindowIsShowing=1` at the time of its run [M], so WebKit launches made while it was locked met the precondition | Default to Chromium headless-shell. For WebKit: recycle on unlock any browser launched while the screen was locked; check `notifyutil -g com.apple.sessionagent.shieldWindowIsShowing` after teardown. See section 11 for a check to run now |
| 2 | macOS 27 runs the mac26 WebKit build | `LAST_STABLE_MACOS_MAJOR_VERSION = 26` clamps silently [S]; launch and navigation work today [M]; `Playwright.app` needs macOS 26.5+ [M] | Pin exact Playwright versions; startup self-test that launches, navigates and reports clearly; treat OS updates as a retest trigger. Applies to WebKit only |
| 3 | Code identity for TCC, Local Network, login items and the 1Password prompt | Homebrew `node` is ad-hoc, linker-signed, so its cdhash changes on every `brew upgrade` and grants reset [M] | Copy a pinned Node binary into Playnice.app as `playnice-hub` and sign it with the Apple Development identity already in the keychain [M] |
| 4 | Launchd-run hub under real TCC | Not testable without changing the system | Spike 2 in section 9: `SMAppService` agent, LAN navigation, upload from `~/Downloads`, crash-loop behavior |
| 5 | Process attribution and cleanup for WebKit | XPC helpers have ppid 1 [M] | Private `PLAYWRIGHT_BROWSERS_PATH` under Application Support; match by path prefix; reap after a hub crash |
| 6 | Headless-to-window handoff | No in-place toggle upstream [S]; headed-but-hidden WebKit nearly stops rendering (38 frames per 2 s falls to 1) [M] | Screencast viewer in v1; embedder-based reveal in v2 |
| 7 | Swift toolchain without Xcode | `MenuBarExtra` + `WKWebView` + `SMAppService` compile with Command Line Tools; SwiftUI's `@State` macro does not [M] | Use `@Observable` and AppKit `NSStatusItem`, or install Xcode (needed for v2 anyway) |
| 8 | App Nap and battery | Headless Playwright.app holds an activity assertion [S]; hub behavior untested | Hold a power assertion only while a tool call is in flight |
| 9 | Local Network privacy prompt for LAN hosts | [I] | `NSLocalNetworkUsageDescription`; stable signing so the grant persists |
| 10 | State in purgeable or shared locations | Upstream defaults to `~/Library/Caches/ms-playwright` [S] | Everything under `~/Library/Application Support/playnice/`, sockets 0600 |
| 11 | Gatekeeper and distribution | Local builds carry no quarantine [M]; an official Homebrew cask now needs Developer ID and notarization [D] | Personal use: build from source. Distribution is a separate, later cost |
| 12 | Proxy and corporate CA handling | WebKit likely uses the system store [I] | Test only if needed |

Integration checklist: `LSUIElement` menubar app, `SMAppService` for the hub agent and login item, `os.Logger` with a `com.playnice` subsystem, `UNUserNotificationCenter` for "needs you" events, a `playnice://session/<id>` URL scheme.

## 8. Alternatives worth knowing

Nothing surveyed covers all six requirements. No project has a menubar session list or cross-session history [absence of evidence, not exhaustive].

| Alternative | What it gives | Why or when it beats building playnice | Why it does not replace playnice |
|---|---|---|---|
| **Apple `safaridriver --mcp`** (Safari 27) | Real Safari over stdio; 17 tools [M] | If the goal shrinks to "drive real Safari for one visible task", it is already installed and maintained by Apple | First tool call fails until "Allow remote automation" is enabled in Safari settings [M]. No headless option, no cookie, storage, context or session controls in the tool list [M]. One session per Safari, replaced by the next [D]. Apple says no AutoFill access [D]. Persistence, 1Password extension, and human input during automation could not be tested |
| **1Password Agentic Mode + Claude in Chrome** | 1Password-enforced domain checks, per-request Touch ID, values never shown to the agent [D] | If strong credential handling matters more than WebKit, headless operation and isolation, this is a better security model than anything playnice can build, and it exists today | Chrome only; needs Claude desktop plus the extension; no passkeys; runs in the user's real, visible profile; not available to Claude Code or custom MCP servers; partner API needs a Business account and an HTTPS redirect [D] |
| **`@playwright/cli` + `show` dashboard** | Named sessions, `--persistent`, idle shutdown, web dashboard with live previews and takeover [D] | The cheapest experiment: one or two days to learn whether a session dashboard and persistent profiles are enough. Do this before committing | Web dashboard in a Chromium window, not a menubar app; no 1Password; no history; single-writer profiles; no cross-session merge |
| **Extension mode** (Playwright Extension, Playwriter) | Attaches to real Chrome or Edge; logins and the 1Password extension come for free [D] | If requirement 4 and password autofill are the only real needs | No WebKit, not headless, not isolated; the agent holds the user's whole logged-in profile and is exposed to prompt injection from any page |
| **Vercel agent-browser, dev-browser** | Daemon, idle shutdown, persistent profiles, Chrome [D] | If Chrome is acceptable and credentials are handled by hand | No 1Password, menubar or history |

`safaridriver --mcp` is at most a later optional "real Safari" backend for hard sites. It is plain stdio JSON-RPC, so the hub could proxy it cheaply. Run a 15-minute live test with remote automation enabled before deciding (section 11).

## 9. De-risking plan

Ordered so the findings most likely to change the plan come first. About one week in total.

| # | Spike | What it proves | Time |
|---|---|---|---|
| 0 | Run `@playwright/cli` with `show`, on both engines, for a day of real use | Whether an existing tool is enough; which engine your real sites tolerate | 0.5 to 1 day |
| 1 | 1Password DesktopAuth from a signed, renamed Node binary, started by hand and then by launchd | Prompt wording, whether TCC prompts recur, real idle expiry, TOTP read. Needs the user present | 0.5 day |
| 2 | Hub + shim under launchd from a signed bundle (`SMAppService`), attached to a real Claude Code session | Roots relay, `/mcp` reconnect and reattach, session ID after `/clear`, subagents sharing a connection, LAN navigation, upload from `~/Downloads`, crash-loop behavior | 1.5 to 2 days |
| 3 | Lock/unlock with the chosen engine; for WebKit, reproduce or rule out #44801 and prototype recycle-on-unlock | Whether an always-on WebKit hub can break the desktop. The upstream repro writes notifyd state, so the user must agree first | 0.5 day |
| 4 | Wire-layer redaction and fill tool, with the failed-fill and cross-session leak tests as gates | That no secret reaches any response under failure | 1 day |
| 5 | Viewer prototype on three real login flows (one with MFA, one with a CAPTCHA) | Frame rate, input fidelity, paste, whether CAPTCHAs accept relayed input | 1 to 1.5 days |
| 6 | Vault merge on two real sites with concurrent sessions, logout and token rotation | The 3-way merge and the logout heuristic against real SSO | 0.5 to 1 day |

Stop conditions: if spike 0 is enough, do not build. If spike 1 shows unworkable prompting, fall back to a service account with a dedicated vault. If spike 3 reproduces #44801 without a reliable mitigation, WebKit stays opt-in.

## 10. Phased build plan

Estimates are for one developer fluent in TypeScript and Swift, personal use only (no notarization). They are this report's synthesis of the first-round estimates (4 to 6 weeks) adjusted upward for the red team's changes: a custom viewer instead of the upstream Dashboard, wire-layer redaction, and hub hygiene.

| Phase | Contents | Effort | Cumulative |
|---|---|---|---|
| 0 | Spikes from section 9 | About 1 week | Week 1 |
| 1 | Hub, shim, per-session contexts, idle unload and restore, storage-state vault with merge and opt-out, signed launchd agent, bare menubar list | 2 to 3 weeks | Week 3 to 4: usable daily, no viewer |
| 2 | 1Password passwords and TOTP: SDK client, matcher, fill tools, fill lock, redaction, audit events | 1 to 1.5 weeks | Week 5 |
| 3 | Viewer and handoff: screencast stream, input, paste, file chooser, `browser_request_human`, notifications | 1.5 to 2.5 weeks | Week 7 |
| 4 | History database, report tool and CLI; watchdog, recycle, regression suite, version pin | 1 to 1.5 weeks | Week 7 to 10 |
| Later | Agent-owned passkeys with a hardened authenticator (4 to 6 days); in-place WebKit window reveal (1 to 2 weeks, needs Xcode); optional `safaridriver --mcp` backend | 3 to 4 weeks | - |

Ongoing: about 0.5 to 1 day per Playwright version bump, taken when wanted, since versions are pinned. `@playwright/mcp` shipped 8 releases between September and December 2026 [M].

## 11. Open questions that need the user

1. **1Password DesktopAuth hands-on test.** Approve a prompt from a signed test binary, run by hand and under launchd. Is the prompt identity clear, do TCC prompts recur, and is a per-process approval covering all sessions acceptable?
2. **Check the desktop after the next unlock.** The red team found the screen locked with `shieldWindowIsShowing=1` while WebKit runs were in progress. Run `notifyutil -g com.apple.sessionagent.shieldWindowIsShowing`. If it reads 1 while the screen is unlocked and window managers or accessibility tools see no windows, that is #44801.
3. **Engine default.** Given section 3, is WebKit still wanted as the default, or is "headless-shell by default, WebKit one flag away" acceptable? Which matters more: battery or memory?
4. **Which sites matter?** Any that rely on iframe-based SSO, bind a session to one device, or sit behind Cloudflare challenges change the engine and merge decisions.
5. **Dedicated vault or whole account?** Should playnice see every 1Password item (DesktopAuth) or only a dedicated vault (service account, items copied)?
6. **Is the viewer enough for v1,** or is a real browser window a requirement? The real window is WebKit-only and needs Xcode installed.
7. **`safaridriver --mcp` live test.** It needs "Allow remote automation" turned on in Safari settings, which only the user should do. Fifteen minutes would answer persistence, human input and extension questions.
8. **Unconfirmed third-party finding.** Re-run the verification, and decide whether to report it upstream if it holds.
9. **Session identity after `/clear`.** The MCP process keeps its spawn-time session ID [D]. Is labeling by project plus a short ID good enough in the menubar?
10. **Personal use only, or distribution?** Distribution adds Developer ID, notarization, and re-signing of the embedded browser.

## 12. Sources

### Upstream source (microsoft/playwright monorepo, HEAD `d4b2d94`, 2026-12-16; paths under `packages/playwright-core/src/tools/` unless noted)

- `mcp/index.ts:29-47` - `createConnection`
- `mcp/program.ts:42` (`--browser`), `:60` (`--idle-timeout`), `:112-203` (shared browser, per-client contexts)
- `mcp/config.ts:252-257` (default `chrome` channel), `:301-323` (`resolveBrowserParam`), `:370` (`--storage-state` isolated only)
- `mcp/browserFactory.ts:72-111` (context creation precedence), `:245-253` (default profile dir), `:272-296` (`isProfileLocked`, Chromium only)
- `backend/idleTimer.ts`, `backend/browserBackend.ts:104` (`poke`)
- `backend/context.ts:577` (`lookupSecret`), `:587` (`redactSecrets`); `backend/keyboard.ts:97`; `backend/form.ts:44`
- `backend/devtools.ts:123` (`browser_annotate`); `backend/sessionLog.ts`
- `dashboard/dashboardController.ts:659-697` (input), `:740` (screencast); `dashboard/dashboardApp.ts:138-151`
- `utils/mcp/server.ts:87-113` (lazy backend), `:133-144` (roots)
- `packages/playwright-core/src/serverRegistry.ts:126-137, 262`
- `packages/utils/hostPlatform.ts:59-66` (`LAST_STABLE_MACOS_MAJOR_VERSION = 26`)
- `packages/playwright-core/src/server/credentials.ts`, `packages/injected/src/webAuthn.ts` (virtual authenticator)
- `browser_patches/webkit/patches/bootstrap.diff` (`Tools/Playwright/mac/AppDelegate.m`)
- Commits: `dc12f3f401` (tools extracted, 2026-03-11), `57888a50` (`ref` to `target`), `43645b05` (#44777 fix), `01f7b427`, `ae85f72a`, `e65229f1` / `b1243280`

### Upstream issues and PRs

- microsoft/playwright: #44801 (WebKit notifyd regression), #44777 (request leak), #44713 (MCP 2026-07-28), #44180, #41282, #41306
- microsoft/playwright-mcp: #1038 (`createConnection` status), #1530 (named sessions declined), #1884 (bind default), #1888, #1795, #1769, #1566, #891, #889, #769, #395, #1910, #1911

### Documentation

- Playwright: https://playwright.dev/docs/api/class-credentials, https://playwright.dev/docs/browsers, https://playwright.dev/docs/chrome-extensions, https://playwright.dev/docs/intro
- Claude Code: https://code.claude.com/docs/en/mcp, https://code.claude.com/docs/en/env-vars, https://code.claude.com/docs/en/chrome
- 1Password: https://www.1password.dev/sdks/desktop-app-integrations.md, https://www.1password.dev/cli/app-integration-security, https://www.1password.dev/service-accounts/rate-limits.md, https://www.1password.dev/agentic-autofill/partners.md, https://support.1password.com/1password-for-agents/, https://support.1password.com/save-use-passkeys/, https://www.1password.com/blog/1password-for-claude
- Apple and WebKit: https://webkit.org/?p=18136 (Safari MCP server), https://webkit.org/tracking-prevention/, https://developer.apple.com/documentation/safari-developer-tools/connecting-an-ai-agent-to-safari (not readable during the study), entitlement `com.apple.developer.web-browser.public-key-credential`
- Other projects: https://github.com/microsoft/playwright-cli, https://github.com/vercel-labs/agent-browser, https://github.com/remorses/playwriter, https://github.com/achiya-automation/safari-mcp, https://datawookie.dev/blog/2025/06/playwright-browser-footprint/

### Local evidence from this study

Scripts, probe outputs and results were copied to `research/evidence/` in this repo (2 MB; browser binaries, node_modules and upstream source clones left out). The raw research JSON for both rounds is `research/evidence/round1-research.json` and `round2-verification.json`. Paths below are relative to `research/evidence/`.

- `verify-clean-benchmark/` - `bench.js`, `run_all.sh`, `results.jsonl`, `run.log` (section 3)
- `verify-webkit-persistence/` - `exp2.mjs` to `exp6.mjs`, `conf.mjs`, `srv2.mjs` (persistence, cookies, merge)
- `verify-architecture-redteam/exp/` - `contextGetterEdges.mjs`, `driverA.mjs`, `driverB.mjs`, `errorRedaction.mjs`, `crossLeak.mjs` (section 4)
- `verify-safaridriver-mcp/` - `probe.py`, `out.txt`
- `menubar-app/exp/`, `menubar-app/reveal/` (screencast, dashboard, window reveal prototype)
- `webkit-benchmark/` (first-round benchmark, superseded)
- First-round reports: `round1-research.json`; verification round: `round2-verification.json`
