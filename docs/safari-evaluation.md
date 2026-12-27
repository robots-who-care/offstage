# Safari as a playnice backend

Date: 2026-12-17. Companion to `feasibility.md`. Answers: "If we wrapped Safari's MCP server instead of Playwright, would we get better results?" Raw findings: `research/evidence/round3-safari-eval.json`. Test driver and evidence: `research/evidence/safari-eval-design-steelman/`.

Note: the orphaned `Safari --automation` process (pid 76067) mentioned below was quit on 2026-12-17 after this was written.

## Answer to the user's question

**No, not as the foundation.** A Safari wrapper would do better in four places:
- **Rendering fidelity:** it is real Safari.
- **Human takeover in place, probably:** the person types in the same window and the agent carries on.
- **Real passkeys with a Touch ID tap, possibly:** this rests on one report.
- **Zero third-party code.**

It would do worse on requirements 3 (headless), 4 (logins carried across sessions) and 5 (idle unload), and on concurrency, isolation between sessions, and resource use. A wrapper cannot fix those, because the limits live in closed-source Safari, not in the MCP layer: one automation session per Safari, one cookie jar, a clean slate every session, and no headless mode. All a wrapper adds is serialization and logging.

If any Safari variant is used, it should be **V1 (proxy `safaridriver --mcp`), leased through the Playwright hub as a secondary backend for specific cases** (listed below), and only after a 25-minute live test. V2 is dominated by the baseline. V3 is the only variant that is actually better on several requirements, but it puts the agent inside a logged-in browser, which is a separate trust decision.

Labels: **[M]** measured today, **[S]** binary strings or source, **[D]** docs or third-party report, **[I]** inferred. [M], [S] and [D] count as VERIFIED.

## New evidence from this run

**1. Agent sessions run in a separate Safari process, but inside the user's Safari container. This corrects the apple-docs report's fact (h).**
- The earlier probe's *failed* `list_tabs` call (06:13:14) launched `Safari -ApplePersistenceIgnoreStateQuietly YES --automation` (pid 76067), separate from the user's Safari (pid 15016) [M].
- Safari logs "Rejecting session (%@): Safari was not launched for automation." [S]
- `lsof` shows it holding the user's files in `~/Library/Containers/com.apple.Safari/Data/…` [M]:
  - `SafariTabs.db` (read-write)
  - `tmp/com.apple.Safari.savedState/windows.plist` (write)
  - `~/Library/Safari/Bookmarks.plist` (read)
  - `Embeddings.db`
  - the user's content-blocker rule lists
- Extension processes for the installed Safari extensions started 11 to 14 s after it [M; attributing them to this instance is I].
- So isolation sits at the website-data-store layer, not at the process or profile layer.

**2. The instance outlives its driver.** It was still running more than 2 h later with no session. It is a "Foreground" app (a second Safari in the Dock) [M].
- Footprint of the app process alone: 199 MB [M].
- WebKit helpers that started 2 to 7 s after it: Networking 16 MB, GPU 11 MB, two WebContent 144 and 137 MB [M; attribution I].
- Compare Playwright cold: WebKit 14.8 MB, headless-shell 26.5 MB.
- **It is still running now. I did not kill it.** Suggest `kill 76067`.

**3. MCP mode probably has no glass pane.** The Safari.framework log strings in `more-strings.txt` include [S]:
- "Agentic-session detection: agentic=%d (session config)."
- "Allowing user interaction for agentic (MCP) session [%@]."
- "Allowing unrestricted user input for session [%@] due to user default." (key name not found)

Classic sessions still get the "To interact with this Safari window, you need to stop the current automated test session" alert (Continue / Stop / Turn Off All Automation) [S]. The community report's "assume a glass pane in MCP mode" is likely wrong. This must be tested; it is the biggest swing factor.

**4. Session contention.** Safari logs "Terminating unpaired session (%@) so new session request (%@) can be fulfilled." and "Remote Automation was disabled, terminating session" [S]. Combined with the man page's "replace the old session unless … interrupted", an idle or orphaned session is killed by the next client. Whether a live one gets "already paired" instead is untested.

**5. The banner can be labelled.** `SAFARI_MCP_AGENT_NAME` appears in WebDriver.framework, and the banner string is "This window is controlled by %1$@ (%2$@)." [S]. There is one label per session, not per tab.

**6. Baseline token model, Playwright MCP 0.0.87 [M, S].**
- `browser_navigate` returned a 224 to 502-character stub inline, plus a snapshot file:

  | Page | Snapshot chars | ≈ tokens |
  |---|---|---|
  | BBC | 46k | ~11.6k |
  | GitHub | 52k | ~13k |
  | Wikipedia | 974k | ~244k |
  | react.dev | 49k | ~12k |
  | MDN | 36k | ~9k |

- Snapshots after actions always go to file. Diffs are inlined up to 4,000 chars (`kMaxSnapshotChangesSize`).
- An explicit `browser_snapshot` returns the full page inline, with `target`/`depth` to scope it. `browser_find` searches the snapshot.
- So Safari's "cheaper per call" edge is narrower than both fact reports implied.

**7. Correction to feasibility §6 row 7.** Under Playwright MCP 0.0.87 [M]:

| Engine | `navigator.webdriver` | UA |
|---|---|---|
| Chromium headless-shell | false (`--disable-blink-features=AutomationControlled` is in the bundle) | `HeadlessChrome/160.0.0.0` |
| WebKit | true | `… Version/27.2 Safari/605.1.15` |

**8. Where `--mcp` and `-b` are documented.** Both appear only in `safaridriver --help`. The man page (dated 2017) documents the one-session rule and session replacement [M].

## Scores against the baseline

| Dimension | Baseline: Playwright hub | V1: wrap `safaridriver --mcp` | V2: own tools on WebDriver + BiDi | V3: real Safari (AppleScript or extension) |
|---|---|---|---|---|
| R1 efficient engine | headless-shell; 765 MB at 5 tabs [M] | **Worse** on efficiency: a full Safari app costs ≥199 MB with nothing open [M]. Best fidelity | Same as V1 | **Better** marginal cost: tabs only, no second browser [I] |
| R2 1Password + TOTP | SDK in hub, fill lock | **Same:** hub fills via `page_interactions` `type`; diffs need redaction [I]. Bonus if the 1Password extension injects into agentic windows (its process launched [M], injection unknown) | Same | **Better for the human:** real extension [I] |
| R2b passkeys | User's own: no. Agent-owned: `context.credentials` | **Possibly better:** Touch ID sign-in reported working in an agent window (Copes, 27.2) [D, single source]. Agent-owned: impossible | Virtual authenticators only (parity); they replace the real manager [S] | **Better:** normal passkey sheet [I] |
| R3 headless + handoff | Headless plus viewer (gaps: paste, IME, file pickers, CAPTCHAs that inspect input) | **Headless much worse:** always visible. **Handoff possibly much better** (finding 3) | **Worse:** glass pane; interrupting severs the session [D] | No headless; handoff is ideal |
| R4 logins + opt-out | Vault plus 3-way merge [M] | **Much worse:** clean slate [D]; no cookie tool; JS misses HttpOnly. Only option is "never end the session", which conflicts with R5 | **Partial:** Get/Add Cookie; BiDi `storage.*` untested on 27.0.1; Add Cookie fix needs 27.3 [D] | Free (real profile); no per-session opt-out |
| R5 idle unload | Hub timer, restore | **Worse:** unloading loses logins; the orphaned instance must be reaped [M] | OK: reap plus cookie replay | N/A (close tabs) |
| R6 history | Hub SQLite | Same | Same | Same, plus Safari's own History (mixed with the user's) |
| Concurrency | Context per session | **Much worse:** 1 session per Safari [D, S]; global "current tab" tools force serialization [S] | Much worse; `createUserContext` not implemented on Cocoa [S] | Fair: per-session tab ownership, serialized native input [D] |
| Isolation between Claude sessions | Separate contexts | None (one jar) | None | None (shared profile) |
| Security | Injection reaches vault logins; socket 0600 | Ephemeral store limits what can be stolen [D]. The toggle lets any same-user process start a session, but a new session is empty: denial of service, not theft [I]. Shares the user's container [M] | Same | **Worst:** logged-in profile. safari-mcp needs the global "Allow JavaScript from Apple Events" [D]. Owned-tab rules are software promises |
| Site compatibility / bot detection | HeadlessChrome UA, webdriver false; WebKit Safari UA, webdriver true [M] | **Modestly better:** headed real Safari, ITP, codecs [I]. Webdriver likely true [D secondary]. Clean slate is low-trust | Same as V1 | **Best:** real profile, webdriver false (README claim) [D] |
| Resource use | 15–27 MB cold [M] | Worse idle [M]; per-tab cost unmeasured | Same | Best marginal [I] |
| Token efficiency | Stub, file and ≤4k diff; `find` [M, S] | Plausibly better per read: viewport text tree, 15-word paragraphs, batched diffs [S]. Lossy; unmeasured | Worse: must build its own reader (text extraction is not in WebDriver) | Parity: refs, `interactiveOnly`, diffs [D] |
| Handoff quality | Custom viewer, 1.5–2.5 weeks | Conditional: excellent if finding 3 holds, otherwise unusable | Poor | Excellent |
| Maintenance | Upstream churn, exact pins, `createConnection` not a contract | Apple-maintained, no npm. But closed, cannot be pinned or patched, changes with OS updates (27.2 and 27.3 changed behavior) [D]. Positioned as a developer debugging tool | Standards-based; BiDi on Safari is young | Young single-maintainer projects [D] |
| Effort | 6–9 weeks plus 1 week of spikes | 3–5 days as an add-on; does not replace the baseline | Plus 4–6 weeks (rebuilding Playwright on a weaker protocol) | 1–2 weeks to wrap; more for an own extension |

**V1:** wins fidelity, handoff (conditional) and maintenance burden. Fails requirements 3 to 5, concurrency and isolation.

**V2:** gives up V1's two real advantages (the page reader and interactive windows) to gain partial cookie I/O. Not worth building.

**V3:** better on R2, R2b, R4, handoff, bot detection and resources; worse on isolation and security. It is a different product. It is defensible only as an opt-in "trusted mode" bound to a dedicated Safari Profile (safari-mcp supports profile binding [D]; mcpsafari's per-site grants are a safer gate than the Apple Events toggle).

## Hybrid: when to use Safari behind the Playwright hub

The hub owns one `safaridriver --mcp` child, labelled with `SAFARI_MCP_AGENT_NAME`. It leases it to one Claude session at a time, with a timeout and a menubar badge, and exposes the tools under a `safari_` prefix. It redacts outputs, blocks `evaluate_javascript` during fills, and reaps the `Safari --automation` process when the lease ends. Users must not configure Apple's server directly in other agents (finding 4). Use it for:

1. **"Check it in real Safari":** compatibility, rendering and ITP checks of the user's own sites, which is Apple's intended use. Playwright WebKit is a MiniBrowser-style build that runs the mac26 build on macOS 27.
2. **Finishing a task in Safari when the viewer can't** (only if test step 2 passes): a CAPTCHA that rejects relayed input, or a site that blocks headless. The human solves it in the window and the agent finishes the task in the same session. The login dies with the session.
3. **Passkey-only logins with a human tap** (only if test step 5 passes). Same caveat: logins cannot be exported from MCP mode (no HttpOnly access).
4. **Not:** anything needing persistence, parallel sessions, idle unload or background work.

A "login broker" (V2 session → human login → export HttpOnly cookies → import into the vault) needs three unknowns to line up, including cf_clearance staying bound to the UA. Don't plan on it.

Ideas worth borrowing into the Playwright tools regardless: viewport-scoped, paragraph-truncated reads; batched interactions with a settle delay and one diff.

## Live test (about 28 minutes; steps 0, 1, 2, 5, 6 and 7 are the decisive core, about 16 minutes)

Run with Claude after the user, not Claude, ticks Safari > Settings > Developer > "Allow remote automation and external agents".
- Prefer updating to Safari 27.3 first (27.2 fixed focus stealing; 27.3 fixed cookie commands). Otherwise note that focus results reflect 27.0.1.
- Working directory: `D=<research folder>/evidence/safari-eval-design-steelman`.
- Driver: `smcp.py`, tested here against Playwright MCP. Use relative socket names, because AF_UNIX paths are limited to 104 bytes.
- Every call is logged to `<sock>.log.jsonl` with its size and timing.

**Step 0 (3 min).**
- `kill 76067` (the orphan).
- `cd $D && python3 -I smcp.py serve a.sock --name "playnice A"` (background).
- Calls take the form `python3 -I smcp.py call a.sock <tool> '<json>'`.

**Step 1 (2 min). Launch and fingerprint.**
- Call `navigate_to_url {"url":"https://example.com"}`.
- Call `evaluate_javascript {"expression":"return {wd:navigator.webdriver, ua:navigator.userAgent, vis:document.visibilityState}"}`.
- Note the banner text, whether focus left the terminal, and the second Dock icon. Run `ps -axo pid,args | rg -- --automation` and `footprint -p <pid>`.
- `wd` false would mean an edge over Playwright WebKit. Focus stolen means updating is mandatory before any always-on use.

**Step 2 (3 min). Human in the window (decisive).**
- Navigate to `https://en.wikipedia.org/wiki/Special:Search`.
- The user clicks the box, types "WebKit", presses Return, scrolls and pastes. Then call `page_info` and `get_page_content`.
- (a) No alert, the session survives and sees the user's result: in-place handoff works, the menubar "open" action just raises the window, and cases 2 and 3 are viable.
- (b) An interruption alert appears, or input is ignored: there is no handoff advantage. Drop Safari except case 1.

**Step 3 (2 min). Stop semantics.**
- The user clicks Stop in the banner. Call `page_info`, then `navigate_to_url`.
- An error followed by a fresh, empty session means Stop works as a "cancel". The hub must then detect invalid tab handles and tell the agent.

**Step 4 (3 min). Extensions.**
- Navigate to `https://github.com/login`.
- Is the 1Password inline icon or toolbar button present? Call `browser_console_messages {}` to see content-blocker noise. Do not unlock 1Password unless the user chooses to.
- If present and working, human-side fill in Safari beats the viewer. If absent, it is at parity (the SDK fills via the hub).

**Step 5 (3 min). Passkey sheet (decisive for R2b).**
- Navigate to `https://webauthn.io`. Call `evaluate_javascript {"expression":"return PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable()"}`.
- Type a throwaway username with `page_interactions` and click Register, then Authenticate. The user cancels at the system sheet, so nothing is saved.
- If the sheet appears with iCloud Keychain and 1Password options, Safari is the only engine where the user's own passkeys work with a tap, which overturns feasibility §5 for the human case. If you get NotAllowedError with no sheet, Safari is no better than the baseline.

**Step 6 (3 min). Persistence, isolation and orphan.**
- On example.com, set a cookie and localStorage with `document.cookie="pn=1; max-age=86400"; localStorage.pn="1"`.
- Navigate to `https://example.com/?pn-canary-<random>`. Run `smcp.py stop a.sock`, check `ps` for `--automation`, then serve `b.sock` and read both values back.
- The user searches personal History for "pn-canary".
- Values gone confirms the clean slate, so R4 is impossible in V1. Values present would reopen R4. A canary in personal History means isolation is weaker than documented. A process that survives means the hub must reap it.

**Step 7 (2 min). Contention.**
- With `b.sock` idle, serve `c.sock` and call `list_tabs`, then call `page_info` on b.
- If b is killed, any other Safari MCP or Selenium client silently kills the hub's session, so a hub lease is mandatory. If c gets "already paired", first come wins; the lease is still needed for fairness.

**Step 8 (4 min). Tokens and memory.**
- On c, call `navigate_to_url` on the same 5 pages as the baseline: bbc.com/news, github.com/microsoft/playwright, en.wikipedia.org/wiki/Apple_Inc., react.dev/learn, developer.mozilla.org/en-US/docs/Web/JavaScript.
- Call `get_page_content {"region":"entire_page"}` on BBC and Wikipedia. Then take `footprint` of the automation tree with 5 tabs open.
- Compare with the baseline: snapshot files of 36k to 974k chars, and 765 MB (headless-shell) or 954 MB (WebKit) at 5 tabs.
- If viewport reads come in around 1 to 2k tokens with the needed content, adopt that reading model in the Playwright tools.

**Step 9 (3 min). Pseudo-headless.**
- Run `osascript -e 'tell application "System Events" to set visible of (first process whose unix id is <pid>) to false'`, or have the user press Cmd-H on the agent window, which is safe if step 2(a) held.
- Then call `navigate_to_url`, a `page_interactions` click, `screenshot`, and `document.visibilityState`.
- If everything works while hidden, a hidden Safari can stand in for headless. If the app unhides itself or calls stall, Safari cannot meet the background half of R3.

**Step 10 (optional, 5 min). V2 check.**
- Stop c, run `safaridriver -p 4444`, and create a session with curl.
- Open github.com/login, then `GET /session/$SID/cookie` and look for `httpOnly:true`. The user clicks in the window: does a glass-pane alert appear?
- This shows whether a V2 login broker is even possible.

**Cleanup.** Stop the servers, kill `--automation`, and optionally untick the toggle. Untoggling terminates any session [S].

**Decision rule.** Build the leased Safari backend only if step 2(a) holds; add case 3 only if step 5 shows the sheet. If steps 2 and 5 both fail, keep only the Safari "compatibility check" or drop Safari. Safari as the foundation stays ruled out whatever the results, because of concurrency and isolation.

## Files (all in `research/evidence/safari-eval-design-steelman/`)
- `smcp.py`: the session-holding MCP driver for the live test.
- `pw_navigate_sizes.py`, `pw-chromium.jsonl`, `.playwright-mcp/page-*.yml`: the baseline token measurement.
- `pw.sock.log.jsonl`, `pwk.sock.log.jsonl`: the webdriver and UA probes for Chromium and WebKit.
- `safari-fw-strings.txt`, `more-strings.txt`: Safari, SafariShared and SafariCore strings (agentic interaction, session termination).
- `man-live.txt`: the live man page.

No settings were changed and nothing was enabled.

Sources: [Apple, Connecting an AI agent to Safari](https://developer.apple.com/documentation/safari-developer-tools/connecting-an-ai-agent-to-safari) · [Apple, WebDriver (isolation, glass panes, one session)](https://developer.apple.com/documentation/safari-developer-tools/webdriver) · [WebKit blog](https://webkit.org/?p=18136) · [Safari 27.2 notes](https://developer.apple.com/documentation/safari-release-notes/safari-27_2-release-notes) · [Safari 27.3 notes](https://developer.apple.com/documentation/safari-release-notes/safari-27_3-release-notes) · [flaviocopes](https://flaviocopes.com/safari-mcp/) · [Sisara, DEV](https://dev.to/hiteshsisara/safari-has-a-built-in-mcp-server-now-i-ran-all-17-tools-against-real-pages-3490) · [achiya-automation/safari-mcp](https://github.com/achiya-automation/safari-mcp) · [epistates/mcpsafari](https://github.com/epistates/mcpsafari)
