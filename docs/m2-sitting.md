# M2 sitting: the user's part of spikes 3, 7 and 10, ofs-dmx, the /clear check and the M1 exit check

One session with the user, about **61 minutes of their time**, plus coordinator-only work before and after. It covers:

| Bead | What the user does | Section |
|---|---|---|
| `ofs-1t4.3` spike 3 | approves 9 MFA flows (3 sites x 3 hosting configs) | B |
| `ofs-1t4.17` spike 7 | nothing new: the real-login tier checks and the ITP start run on the spike 3 logins, unattended | F |
| `ofs-1t4.8` spike 10 | watches 10 reveals, types/pastes/composes, one MFA by hand, one WebAuthn prompt, stays hands-off for the anomaly rerun | C |
| `ofs-dmx` | one interactive Claude Code session: a call, a crash, a retry | D |
| `ofs-faf.25` (interactive part) | the /clear check: one /clear with the hook, one without | E |
| `ofs-faf.24` (M1 exit, criterion 3) | looks at Mission Control and App Expose with a live session held open on the marker page; decides whether to grant Screen Recording for the capture check | G |
| `ofs-285.11` | logs out once with a session open, only if they agree, and logs back in | H (optional, last) |
| `ofs-1t4.4` settle vs sleep | nothing extra: rides on B's flows (a rerun of B if B is already done); the fixture part is coordinator-only | I (ready, not yet run) |

| Section | User minutes | Coordinator minutes |
|---|---|---|
| 0. Before the user arrives | 0 | 15 |
| A. Secrets into the probe | 3 | 1 |
| B. Spike 3: 9 MFA flows | 27 | 40 |
| C. Spike 10: reveal, input, MFA by hand, WebAuthn | 15 | 20 |
| D. ofs-dmx: crash and retry | 6 | 8 |
| E. /clear check | 5 | 5 |
| F. After the user leaves: spike 7 tiers, ITP start, anomaly rerun | 0 (optional: present for C5) | 35 |
| G. M1 exit: Mission Control, App Expose, capture check | 5 | 5 |
| H. Logout with a session open (optional, last) | 5 | 5 |
| I. ofs-1t4.4 settle vs sleep (with B, or a rerun of B: 27 user minutes) | 0 extra | 20 |
| **Total** | **about 61, plus breaks** | **about 2 h 10 min** |

## Rules for the whole sitting

- **Commands run from the repo root.** `scripts/probe.zsh <command> ...` is the probe client (`offstage-probe help` lists every command and argument). Every reply is JSON with `ok`, `ms` (wall time inside the probe) and `roundTripMs`. Each probe writes `actions.jsonl` (command, ok, ms, `--note`) in its out-dir: add `--note "<site> <config> <step>"` to the commands that matter for the tables.
- **Real-account data stays in `results/private/`** (git ignores every `results/private/`). Every probe that touches a real site is started with `--out-dir .../results/private/...`. The READMEs get counts, pass/fail, failure points and times, never names, URLs with queries, page text or screenshots.
- **Secrets never pass through the chat or the coordinator.** The user types them into `offstage-probe secret` prompts in their own terminal (no echo); the probe keeps them in memory only and never logs or returns them. One-time codes go the same way (`secret --selector ...`). The 2-digit Microsoft number-matching code is shown on the login page; the coordinator reads it to the user, which is fine.
- **Nothing appears on the user's screen except** the reveals in section C (probe started with `--allow-reveal`) and spike 1's control window in C5. Any other probe window on a display ends the probe with status 3 and `abort.json` in its out-dir.
- **App lock.** Anything that bundles, registers, starts or kills `build/Offstage.app` runs as `lockf -t 1800 build/offstage-app.lock <command>`, except inside section D/E, which holds the lock for its whole length (see D0).
- **The user can stop at any point.** Each section ends with the probe sessions it needs still open; F needs only the persistent spike stores.

## 0. Before the user arrives (coordinator only, about 15 minutes)

| # | Command | Expect |
|---|---|---|
| 0.1 | `scripts/swiftpm.zsh build` | exit 0 (the app is needed for D and E; the probe for everything) |
| 0.2 | `FIXTURE_PORT1=18481 FIXTURE_PORT2=18482 harness/fixtures/serve.zsh --foreground` in the background | `curl -s http://127.0.0.1:18481/auth/whoami` answers JSON |
| 0.3 | `spikes/07-persistence/run-local.zsh && spikes/10-handoff/run-local.zsh` | both exit 0 and rewrite their `results/local-fixture.json`; no window appears |
| 0.4 | `spikes/01-hidden-input/build.zsh` | `build/spike01/hidden-input` (for C5) |
| 0.5 | `lockf -t 1800 build/offstage-app.lock scripts/bundle.zsh dev`, then `lockf -t 1800 build/offstage-app.lock build/Offstage.app/Contents/MacOS/Offstage --register`, then `lockf -t 1800 build/offstage-app.lock launchctl kill SIGTERM gui/$(id -u)/io.github.robots-who-care.Offstage.agent` | register report shows the launch outcome `started` |
| 0.6 | `scripts/probe.zsh start --probe m2 --no-session --out-dir spikes/03-real-sites/results/private/sitting-$(date +%Y%m%d)` | the sessions list (empty) |
| 0.7 | `scripts/probe.zsh delete-store --probe m2 --store github` and the same for `unifi`, `azure`, `itp` | each `removed` (fresh stores, so every flow is a full login) |
| 0.8 | Ask the other agents to pause app-touching runs during D and E. | |

## A. Secrets into the probe (user 3 minutes)

**User**, in their own terminal, from the repo root, copying each value from 1Password by hand:

```zsh
build/swiftpm/release/offstage-probe secret --probe m2 --remember github-user --echo
build/swiftpm/release/offstage-probe secret --probe m2 --remember github-pass
build/swiftpm/release/offstage-probe secret --probe m2 --remember unifi-user --echo
build/swiftpm/release/offstage-probe secret --probe m2 --remember unifi-pass
build/swiftpm/release/offstage-probe secret --probe m2 --remember azure-user --echo
build/swiftpm/release/offstage-probe secret --probe m2 --remember azure-pass
```

Each prints `{"remembered": "<name>", "characters": N}`. Skip `azure-pass` if the tenant signs in without a password. **After:** coordinator runs `scripts/probe.zsh ping --probe m2` (no secret is shown). If the user prefers not to use the prompt for a site, that site's password is typed by hand in a reveal instead, and its B rows say so.

## B. Spike 3: three sites x three hosting configs (user 27 minutes)

Nine flows, in this order so each site's config (a) login is kept for section F: GitHub a, b, c; UniFi a, b, c; Azure a, b, c. Configs: **a** windowless, `.suspend`; **b** parked offscreen, occlusion detection on, `.suspend`; **c** live (occlusion off, hidden-page timer throttling and process suppression off). Config (a) uses the site's persistent spike store; (b) and (c) use ephemeral stores so each is a full login.

### B1. One flow (coordinator), for site S, config X, session `<s>-<x>` (for example `gh-a`)

| Step | Coordinator command | User |
|---|---|---|
| 1 | `scripts/probe.zsh session-open --probe m2 --name gh-a --config a --store github` (configs b, c: `--store ephemeral`) | |
| 2 | `scripts/probe.zsh navigate --probe m2 --session gh-a --url <login URL> --note "github a start"` | |
| 3 | `scripts/probe.zsh snapshot --probe m2 --session gh-a` and `frames`: confirm the field selectors in the table below | |
| 4 | `scripts/probe.zsh type --probe m2 --session gh-a --selector '<user field>' --secret github-user`, the same for the password, then `click --text '<submit text>'` | |
| 5 | `state` and `text`: which MFA step is showing, any bot wall or challenge (record it), `page.hasFocus` (expected false) | |
| 6 | Tells the user what to do | **Approves the push, or runs the `secret` command the coordinator gives for the code** |
| 7 | `navigate` to the logged-in check URL; `state` | |
| 8 | `screenshot --probe m2 --session gh-a` (config c), or `screenshot --wait-suspended` (configs a and b: takeSnapshot on a suspended view) | |
| 9 | `frames` (cross-origin frame count), `cookies` (count and session-only names: no values) | |
| 10 | Configs b and c only: `session-close --probe m2 --name gh-b` | |

Record per flow: pass, or the failure point (the step and what the page showed, in generic words); wall time from step 2 to step 7 minus the user's wait (`actions.jsonl` has every command's `ms`, and the reply timestamps give the user's wait); the MFA kind; cross-origin frames; `hasFocus`; a bot check if any; the snapshot result (`completed`, `blank`, `snapshotMs`, `processBefore.state`).

### B2. Per-site details

Selectors are what the sites used when this was written; step 3 confirms them. `--target-text` (visible text, label or placeholder) works when a selector has changed.

| | GitHub | UniFi cloud | Azure Portal |
|---|---|---|---|
| Login URL | `https://github.com/login` | `https://unifi.ui.com/` (redirects to `account.ui.com`) | `https://portal.azure.com/` (redirects to `login.microsoftonline.com`) |
| User, password | `#login_field`, `#password`, click text `Sign in` | the fields labelled "Email or Username" and "Password" (`--target-text`), click text `Sign In` | `input[name=loginfmt]`, click `#idSIButton9` (Next); `input[name=passwd]`, click `#idSIButton9` |
| MFA, user does | GitHub Mobile push: **approve it**. Or TOTP: **run** `build/swiftpm/release/offstage-probe secret --probe m2 --session gh-a --selector '#app_totp'` **and type the 6-digit code from 1Password** | Push to the UI app: **approve it**. Or a code (six boxes): **run** `... secret --probe m2 --session unifi-a --selector '<first box>'`; key presses fill all six boxes (spike 1) | Authenticator number matching: coordinator reads the number (`text`, element `#idRichContext_DisplaySign`) and tells the user; **user enters it in Authenticator and approves**. Or a code into `input[name=otc]` via `secret` |
| Prompts after MFA | none expected | "Trust this device": **decline** (coordinator clicks the decline control; decisions.md dogfood entry) | "Stay signed in?": config a click `#idSIButton9` (Yes, so F has a persistent login); b and c click `#idBtn_Back` (No) |
| Logged-in check (step 7) | navigate `https://github.com/settings/profile`: the final URL path stays `/settings/profile` (signed out: `/login`) | navigate `https://unifi.ui.com/`: the final host stays `unifi.ui.com` (signed out: `account.ui.com/login`) | navigate `https://portal.azure.com/`: the final host stays `portal.azure.com` and `text` shows the portal (signed out: `login.microsoftonline.com`). A Conditional Access block is a recorded failure point, not a retry |
| Expected flags (decisions.md) | no SSO iframe, no third-party cookies | redirect via account.ui.com, device trust prompt | hidden token-renewal iframes from login.microsoftonline.com: `frames` should show them |

After the ninth flow: `scripts/probe.zsh sessions --probe m2` shows `gh-a`, `unifi-a`, `azure-a`. Keep the probe running for F.

## C. Spike 10 with the user watching (user 15 minutes)

Uses the local fixture (`http://localhost:18482/handoff.html`), except C4.

**C1. Ten reveals (user 3 minutes).** Coordinator: `python3 -I spikes/10-handoff/local_fixture.py http://localhost:18482 --sitting`. It types a sentinel, clicks a counter, scrolls, waits for suspension, then does windowless → offscreen → **visible (3 s)** → offscreen → windowless ten times, printing `cycle N: visible now`. **User:** watch the window centered on the main display each time; do not click it; say if you saw a flash, a blank or white frame, the page jumping to the top, or a wrong size, and in which cycle. **After:** `results/sitting-reveal.json` has `stepsWithChanges` (expected 0), `scrollLostBy1_5s` (the local run lost the scroll only on the first window attach) and `focusAtEnd.activations` (expected 0: the user did not click). Record the user's observations in the README beside it.

**C2. Human input, then agent input (user 5 minutes).**

| Step | Coordinator | User |
|---|---|---|
| 1 | `scripts/probe.zsh start --probe handoff --allow-reveal --config a --out-dir spikes/10-handoff/results/private/sitting-$(date +%Y%m%d)`; `scripts/probe.zsh navigate --probe handoff --url http://localhost:18482/handoff.html`; `scripts/probe.zsh reveal --probe handoff --to visible` | |
| 2 | | Click into **Notes**; type `hello`; paste any non-secret text (Cmd-V); type `é` with Option-e then e; if a Japanese or Chinese input source is installed, type one word with it; then click into **Sentinel** and type `abc`. Hands off. |
| 3 | `scripts/probe.zsh eval --probe handoff --js 'return JSON.parse(document.documentElement.dataset.inputLog)'`: expect trusted keydown/input, a `paste` with `insertFromPaste`, and `compositionstart`/`compositionend` for the dead key and the IME | |
| 4 | `scripts/probe.zsh type --probe handoff --selector '#notes' --text ' agent'`; `scripts/probe.zsh click --probe handoff --text Count` | Say whether ` agent` appeared after your text and Count shows 1 |
| 5 | `scripts/probe.zsh reveal --probe handoff --to offscreen`; `scripts/probe.zsh type --probe handoff --selector '#notes' --text ' hidden'`; `scripts/probe.zsh reveal --probe handoff --to visible` | Say whether the Notes box now ends `agent hidden` and nothing else changed |
| 6 | `scripts/probe.zsh reveal --probe handoff --to windowless`; `scripts/probe.zsh ping --probe handoff` (`focus`: activations from your clicks are expected, `activationsOutsideReveal` must be 0) | Say whether the app you were in is frontmost again |

**C3. WebAuthn while revealed (user 2 minutes).** Coordinator: `scripts/probe.zsh reveal --probe handoff --to visible`. **User:** click **WebAuthn get**; describe any system sheet, then cancel it; click **WebAuthn create**; same. Coordinator: `scripts/probe.zsh eval --probe handoff --js 'return document.documentElement.dataset.webauthn'` (the error name, or a credential type), then `reveal --to windowless`. The probe is an unbundled executable with no entitlements; the app has none either (decisions.md, dev signing), so the outcome should carry over, but the system sheet's attribution may differ.

**C4. One real MFA by hand (user 5 minutes).** Coordinator: `scripts/probe.zsh session-open --probe handoff --name mfa --config a` (ephemeral), `scripts/probe.zsh navigate --probe handoff --session mfa --url https://github.com/login`, `scripts/probe.zsh reveal --probe handoff --session mfa --to visible`. **User:** sign in by hand in that window, copying from the 1Password app yourself (no 1Password inside the window in v1), complete MFA, then say "done". Coordinator: `scripts/probe.zsh reveal --probe handoff --session mfa --to windowless`, `scripts/probe.zsh navigate --probe handoff --session mfa --url https://github.com/settings/profile` (signed in if the path stays `/settings/profile`), `scripts/probe.zsh session-close --probe handoff --name mfa`, then `scripts/probe.zsh stop --probe handoff`. Use UniFi instead if GitHub's MFA is push-only and the user prefers a code.

**C5. The pass A visible-js anomaly, 10 reruns (user hands-off 3 minutes; can move to F if the user leaves).** A small titled window ("Offstage spike 1 control window") appears near the bottom-left of the main display for a few seconds per run. **User:** do not touch the mouse, keyboard or that window until the coordinator says done; note anything that takes focus. Coordinator:

```zsh
mkdir -p spikes/10-handoff/results/anomaly
for i in {01..10}; do
  print -r -- "$(date +%T) frontmost: $(lsappinfo info $(lsappinfo front) | head -1)" >> spikes/10-handoff/results/anomaly/frontmost.log
  build/spike01/hidden-input --fixture spikes/01-hidden-input/fixture/input.html \
    --out spikes/10-handoff/results/anomaly/visible-js-$i.json --policy none --modes visible --routes js
done
jq -c '.trials[] | {route, appActivations, frontmostChanged, windowIsKey, appIsActive}' spikes/10-handoff/results/anomaly/visible-js-*.json
```

If 0 of 10 activate, the pass A event is best explained by a user click on the control window, as spike 1 guessed. If any do, compare those runs' `popup`, `fileChooser` and `confirm` steps (the js route opens a popup web view and answers a file chooser) and rerun pass A's exact visible order (`--routes nsevent,nsevent-key,spi,js`) three times only with the user's consent: spike 1's binary predates the beep suppression, so its NSEvent routes may beep.

## D. ofs-dmx: crash and retry in interactive Claude Code (user 6 minutes)

**D0 (coordinator):** hold the app lock for D and E: `lockf -t 1800 build/offstage-app.lock zsh -c 'print $$ > build/probe/app-lock.pid; while :; do sleep 5; done'` in the background. Inside D and E, app commands run without `lockf` (they would wait on this holder). Check the app is registered: `build/Offstage.app/Contents/MacOS/Offstage --status`.

**D1 (user),** in their own terminal, in a scratch folder (not the repo, so no project CLAUDE.md loads; same setup as spike 5b's manual checks):

```zsh
mkdir -p $TMPDIR/offstage-m2-dmx && cd $TMPDIR/offstage-m2-dmx
export OFFSTAGE_MCP_BIN=<repo>/build/Offstage.app/Contents/MacOS/offstage-mcp
export OFFSTAGE_MCP_TRACE=$TMPDIR/m2-dmx-trace.jsonl OFFSTAGE_MCP_HELPER_LOG=$TMPDIR/m2-dmx-helper.jsonl
claude --model haiku --strict-mcp-config --mcp-config <repo>/spikes/05-launch/test/mcp-config.json
```

Nothing in `~/.claude*`, settings or `.mcp.json` changes: the server comes from `--mcp-config` only.

| Step | User types into Claude Code | Coordinator, after |
|---|---|---|
| D2 | "Call the offstage-spike navigate tool with url http://127.0.0.1:18481/nav-target.html and show me the raw result." (any answer from the app counts, including "is not implemented yet") | `build/Offstage.app/Contents/MacOS/offstage-mcp --status` shows the session |
| D3 | Asks for a slow call: "Call the offstage-spike navigate tool with url http://127.0.0.1:18481/api/delay?ms=20000 (slow on purpose). If it fails, first show me the exact error text you received, then retry it once." | Kill the app while that call is in flight: `launchctl kill SIGKILL gui/$(id -u)/io.github.robots-who-care.Offstage.agent` (no `lockf`: D0 holds it). Watch the trace for the call first; the trace escapes `/` as `\/`, so match `delay?ms=`, not `api/delay`. A kill between calls proves nothing: the helper reattaches in about 0.2 s and the next call never sees an error (2026-12-22). |
| D4 | Reads the model's reply to the slow call: it should quote the retryable error, then show the retry's result. | The model's reply is the evidence, and `rg -- '-32050' $TMPDIR/m2-dmx-trace.jsonl` finds the helper's own reply, traced with `"dir":"h2c"` (ofs-faf.31). The helper log shows `link-lost` and the reattach. |
| D5 | `/exit` (or go straight to E in the same session if E's steps allow) | `harness/manual.zsh m2-crash-retry --result pass|fail --note "<error text the model saw>; retry <succeeded/failed>, <by itself/asked>"`; copy the trace and helper log to `harness/results/private/m2-crash-retry/` (session ids and paths stay private) |

Pass needs the model to see `-32050` with `retryable: true` and a later call to reach the relaunched app (launchd's throttle can make it wait about 10 s).

## E. /clear check (ofs-faf.25, interactive part)

Runs inside D's app-lock hold, so no step here takes `lockf`. The hook lives only in a temporary settings file passed with `claude --settings`, which adds to the user's settings without editing them; nothing under `~/.claude*` changes. User minutes: about 5.

| Step | User | Coordinator |
|---|---|---|
| E0 | (waits) | `mkdir -p $TMPDIR/offstage-hook-test && scripts/print-session-hook.zsh > $TMPDIR/offstage-hook-test/settings.json`, then `print -r -- '{"mcpServers":{"offstage":{"command":"'$PWD'/build/Offstage.app/Contents/MacOS/offstage-mcp","args":[]}}}' > $TMPDIR/offstage-hook-test/mcp.json`. Give the user the folder path. |
| E1 | In a new terminal: `cd <folder> && claude --settings settings.json --mcp-config mcp.json --strict-mcp-config`; approve the Offstage server if asked. Ask: "Navigate to http://127.0.0.1:18481/nav-target.html with the offstage tool." (Port 18481 is the spike fixture server already running for C; 18461 needs `harness/fixtures/serve.zsh`.) | `build/Offstage.app/Contents/MacOS/offstage-mcp status --json`: note the session id (attached, 1 tab) and the helper pid. |
| E2 | Type `/clear`, then ask for the same navigation again. | `status --json` again. Pass: a second session id, the first now `detached`, the new one `attached`, the helper pid unchanged. Log: `/usr/bin/log show --info --last 5m --predicate 'subsystem == "io.github.robots-who-care.Offstage"'`, filtered with `rg session-event`. |
| E3 | `/exit`, then start plain `claude --mcp-config mcp.json --strict-mcp-config` (no hook); make one call, `/clear`, make another call, `/exit`. | `status --json`: one session id throughout, and about 10 s later a `no SessionStart hook seen` warning in the same log query (always `/usr/bin/log`: in zsh, `log` is a builtin). |
| E4 | (done) | `harness/manual.zsh m2-clear --result pass` (or `fail`) `--note "<ids before/after; fallback warning seen?>"`; copy the status JSON to `harness/results/private/m2-clear/`. Close `ofs-faf.25` on pass. |

**E-end (coordinator):** `kill $(<build/probe/app-lock.pid)`, then `lockf -t 1800 build/offstage-app.lock launchctl kill SIGTERM gui/$(id -u)/io.github.robots-who-care.Offstage.agent`.

## F. After the user leaves (coordinator only, about 35 minutes)

**F1. Spike 7: the real logins across the tiers.** For each of `gh-a`, `unifi-a`, `azure-a` (probe `m2`), with the logged-in check of B2 after each step and `--note "<site> tier<N>"`:

```zsh
scripts/probe.zsh cookies --probe m2 --session gh-a    # names, session-only flags, expiry; never values
scripts/probe.zsh tier1 --probe m2 --session gh-a      # then the logged-in check
scripts/probe.zsh tier2 --probe m2 --session gh-a      # then the check
scripts/probe.zsh tier3 --probe m2 --session gh-a      # then the check, and cookies again: which session-only cookies went
```

Then the app-quit case for all three at once: `scripts/probe.zsh stop --probe m2` (this also forgets the secrets), `scripts/probe.zsh start --probe m2 --no-session --out-dir spikes/03-real-sites/results/private/sitting-$(date +%Y%m%d)`, `session-open --name gh-a --config a --store github` (and `unifi-a`/`unifi`, `azure-a`/`azure`), and the check for each. Optional, one site at a time with the others closed (the probe refuses otherwise): `tier2 --kill`, then the check (locally the hard unload dropped every session-only cookie).

The local fixture predicts the outcome from the cookie list alone: a site whose login cookies are all session-only is signed out by tier 3 and by a restart, and kept by tiers 1 and 2. Record per site and step: signed in or not, and which cookie names were session-only.

**F2. Shared-store logout on a real site (optional; ends the probe's GitHub login).** `session-open --probe m2 --name gh-a2 --config a --store github` (the reply's `storeSharedWith` lists `gh-a`); the check in both; in `gh-a2` navigate `https://github.com/logout` and `click --text 'Sign out'`; the check in `gh-a`. Locally, logout in one session signed the other out at once.

**F3. Start the ITP observation.** `spikes/07-persistence/itp.zsh start`. It prints `start.json` with `first_readout_on_or_after` (start + 8 days) and writes `results/itp/start-cookies-com.json`: if the script cookie's `expiresInDays` is 7 or less, ITP's cookie cap is active in this store (it was not on the loopback host). Then:
- record the start and the readout date in `spikes/07-persistence/README.md`;
- `bd defer ofs-5mq.12 --until <first_readout_on_or_after>` (the spike-07-itp-readout bead; `scripts/bead_id.zsh spike-07-itp-readout` confirms the id);
- run `spikes/07-persistence/itp.zsh touch` once on each later day the Mac is on (ITP counts days of use; see the script's header), and `itp.zsh readout` on or after the readout date.

**F4. C5 now, if it was postponed** (the control window appears on screen; only with the user's agreement to run it while they are away).

**F5. Wrap up.** `scripts/probe.zsh stop --probe m2`; `rg -n '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[a-z]{2,}|Bearer |192\.168\.|\b10\.[0-9]+\.[0-9]+\.[0-9]+' spikes/03-real-sites spikes/07-persistence spikes/10-handoff docs/m2-sitting.md --glob '!**/results/private/**'` finds no email, token or LAN address; write `spikes/03-real-sites/README.md` from the template in `spikes/03-real-sites/RUNBOOK.md`, and the sitting results into the spike 7 and 10 READMEs.

## G. M1 exit check: Mission Control, App Expose and the capture check (ofs-faf.24, criterion 3)

The human half of M1 exit criterion 3: with a live-mode session open on the marker page (`harness/fixtures/pages/marker.html`, one colour, no text), no Offstage window appears in Mission Control or App Expose, and `offstage-capture-check` shows that no other process can capture the hidden page (docs/decisions.md, 2026-12-22, "Invisibility check"). ScreenCaptureKit lists every window an app creates, shown or not, so its window list no longer decides anything (`spikes/capture-exclusion/RESULTS.md`). The steps file is `harness/exit/manual/mission-control-m1.txt`; the result is recorded as `harness/manual.zsh mission-control-m1`. (This is section G, not F, because F above already exists and other documents point at F1.) User minutes: about 5. Run it after E-end: `scripts/hold-live.zsh` takes the app lock itself, so nothing else may hold it.

| Step | User | Coordinator |
|---|---|---|
| G0 | (waits) | The bundle under test is already built: `lockf -t 1800 build/offstage-app.lock scripts/bundle.zsh dev` ran before the sitting, and `scripts/swiftpm.zsh build --product offstage-capture-check` made `build/swiftpm/release/offstage-capture-check` (it is not part of the bundle). Start the held session in the background: `scripts/hold-live.zsh --seconds 600`. Wait for `hold-live: page loaded: Fixture marker`, `hold-live: live host window <id>`, the marker colour (`rgb(255, 0, 200)`) and the listed windows in its output. The hold prints the first two lines only after it has checked that navigate answered with no error, with the marker page's url and title, that the status report shows the session hosted live and that the app lists an ordered-in live host window; otherwise it prints why and exits 1, and G stops until the hold works. |
| G1 | Opens Mission Control (F3, or three or four fingers up) and looks at every Space and every display: no Offstage window or thumbnail may appear. Then App Expose (three or four fingers down) with the terminal frontmost: Offstage is never frontmost, so only confirm no extra window shows up. Says what was seen. | Reads the hold output's window list to the user if asked (the app's live window is listed with alpha 0). |
| G2 | Decides whether to grant Screen Recording. Granting: System Settings > Privacy & Security > Screen Recording, enable the terminal or Claude Code app that runs the check. Or runs the check once with `--request` themselves (`! build/swiftpm/release/offstage-capture-check --request`), which is the only way the tool can show the system prompt. **Declining is fine:** the criterion stays MISSING. Knows that the check captures each display, one window of another app (such as the terminal) and each Offstage window, in memory only (nothing is saved, only counts are printed, and for the other app's window only its id and bundle id, never its title), and that the menu bar's screen-capture indicator flashes once per capture. Keeps the screen unlocked and the displays awake while it runs. | Tells the user the capture indicator will flash, then runs `build/swiftpm/release/offstage-capture-check` (or has the user run it with `! `). If the app is not running it exits 4; without access it prints that it needs Screen Recording and exits 3; neither touches ScreenCaptureKit. With access, macOS may first show its periodic re-approval prompt for the terminal (the user answers it). The check confirms the session is on the console and unlocked and every active display is awake, prints Offstage's listed windows for information, and stops as invalid if a window at the screen saver layer or above covers half a display or more. It then captures each display, then the window positive control (another app's largest window on a display, captured by id like the Offstage windows; up to three are tried until one comes back as an image that is not blank), then each Offstage window by id, and counts marker pixels (`rgb(255, 0, 200)` within 16 levels per channel, at alpha 16 or more after undoing premultiplied alpha). Exit 0: every Offstage window capture failed with -3811 (the error measured for parked windows) or holds no marker pixel at all; every display capture holds fewer than 100 marker pixels, worked and is not blank; the control window captured; and no Offstage window listed as on screen has a frame on a display, other than a status item at the status bar layer inside a display's top 40-point menu bar strip (the menubar icon is meant to be seen; mission-control-m1.txt step 2 already leaves it out). Exit 1: a `FAIL:` line per finding. Exit 6 (INVALID RUN): the screen locked or another user on the console, a shield over a display, a display asleep, a display capture failed or blank, the window control failed, an Offstage window capture failed with an error other than -3811, a capture timed out, or no live window listed; it proves nothing: unlock, wake the displays, confirm the hold is live, and rerun (with `--accessory` if the window control failed or every capture timed out). Exit 5: ScreenCaptureKit could not list windows. |
| G3 | Revokes Screen Recording in the same pane if they do not want to keep it (macOS may also ask to re-approve it monthly). | Waits for the hold to end, or stops it: it switches back to hidden by itself. Confirms the app is stopped: `launchctl kill SIGTERM gui/$(id -u)/io.github.robots-who-care.Offstage.agent` under `lockf -t 1800 build/offstage-app.lock`. |
| G4 | (done) | `harness/manual.zsh mission-control-m1 --result pass --note "<displays and Spaces looked at; the hold's 'hold-live: page loaded: Fixture marker' and 'hold-live: live host window' lines; marker colour; the capture check's per-capture lines (display, control window and window ids with their outcome or marker count) and its OK line>"` only if Mission Control and App Expose showed nothing, the capture check exited 0, and each live host window id the hold printed appears in one of the check's `capture window` lines (if one does not, the check did not test the live page: record nothing and find out why). Exit 1, or anything seen in Mission Control or App Expose, is `--result fail` with what was seen or the `FAIL:` lines. Exit 6 is not a result: record nothing, fix the cause and rerun the check while the hold lasts. |

**The M1 exit run must follow this sitting with no rebuild in between.** `harness/exit.zsh M1` compares each manual result's time with the newest file under `build/Offstage.app`; any rebuild or re-bundle after G4 makes the result STALE and the criterion fails until G is redone. So the order is: bundle (`scripts/bundle.zsh dev`), sitting G, then `harness/exit.zsh M1`. Nothing in the M1 criteria files rebuilds the bundle (criterion 1 runs the incremental SwiftPM build and checks that no file under `Sources`, `Plugins`, `assets`, `Package.swift`, `Package.resolved` or `scripts/bundle.zsh` is newer than the bundle); if one is, criterion 1 fails with a message to re-bundle, and G is redone.

Criterion 5 runs `harness/check.zsh --milestone M1 --strict`, which needs a bench result recorded with the current product (ofs-4cg, harness/bench.md "Product identity"). Bench run `20261218-062044` matches the product at commit 6116840. If anything under `Sources` or `Package.swift` changes before the exit, run `harness/bench.zsh --target app --corpus local --reps 3` (about 13 minutes, best on a quiet machine) after the last change and before the exit. It writes results only, never the bundle, so it may run before or after sitting G.

## H. Logout with a session open (ofs-285.11; optional, always last)

Checks once, for real, what `scripts/test-mcp-relay.zsh quit-reason` measures with an event the app sends itself: a logout quits Offstage on the first request, without cancelling the logout (docs/architecture.md, "Quit on logout, restart or shutdown"). **Only at a sitting, only if the user agrees to log out, and only by the user's own hand; never run it unattended or from a script.** It ends every session on the Mac, the coordinator's included, so it comes after everything else, and the user saves their work first. User minutes: about 5, most of it logging back in.

| Step | User | Coordinator |
|---|---|---|
| H0 | (waits) | The bundle under test is built (`lockf -t 1800 build/offstage-app.lock scripts/bundle.zsh dev`) and the fixture server runs (`harness/fixtures/serve.zsh`). `date "+%Y-%m-%d %H:%M:%S" > build/logout-sitting-start.txt` (build/ is ignored). Ask the other agents to stop app-touching runs. |
| H1 | In the E0 folder (the coordinator makes it as in E0 if E was skipped): `claude --mcp-config mcp.json --strict-mcp-config`; ask "Navigate to http://127.0.0.1:18461/nav-target.html with the offstage tool." | `build/Offstage.app/Contents/MacOS/offstage-mcp status --json` shows the session attached with 1 tab. |
| H2 | Saves their work, then Apple menu > Log Out, and confirms. Says whether the logout went through on the first try, and whether any dialog said an app (Offstage or another) cancelled or stopped it. | (logged out with everyone else) |
| H3 | Logs back in and starts Claude Code in the repo. | `/usr/bin/log show --start "$(<build/logout-sitting-start.txt)" --predicate 'subsystem == "io.github.robots-who-care.Offstage" && category == "host"' > build/logout-sitting-host.log`, then `rg -e 'NSWorkspace announced' -e 'terminate request' -e 'stores written before quit' -e 'quit answered' -e 'quit prepared' -e 'terminating' -e 'SIGTERM' build/logout-sitting-host.log` |
| H4 | (done) | `harness/manual.zsh logout-quit --result pass` (or `fail`) `--note "<the reason code and placement from the terminate line, and its power-off announcement gap if it has one; the wait in ms; main queue drained or not; what the user saw>"`. Then replace "not measured" in docs/architecture.md ("Quit on logout, restart or shutdown") with the reason loginwindow sent. |

Pass needs all of: the logout went through on the first try with no dialog naming Offstage; one `terminate request 1: origin system ...: goodbye and flush, then terminate now` line for the app's pid (any reason, as an attribute or a parameter, or `system (power-off announced, no reason in the event)`), with no `terminate request 2` and no `quit prepared`; a `stores written before quit:` line; and `quit answered on the first request in N ms (goodbye sent; ...)` with N under 2500. Another app stopping the logout is no result: note which and retry another day. **If no terminate line appears at all, or only the SIGTERM handler's** (`... terminate now; asked by the SIGTERM handler`, after `SIGTERM received`), the app got no quit event and launchd ended it with the session: record that as a fail with that note. With the SIGTERM lines the stores were still written (`ofs-285.10`); with no line at all a cookie younger than 2 s was lost.

## I. ofs-1t4.4: the settle wait against fixed sleeps (ready for a sitting; not yet run)

Measures the engine's settle wait (ofs-vhe.14, docs/architecture.md "Settle signals") against fixed sleeps, on the delayed-XHR fixture and the three spike 3 flows, under configs a, b and c. Its data lets ofs-1t4.5 choose the composition, quiet window and cap. **The parameters used here are provisional** (500 ms of quiet, a 10 s cap, all three signals, no long-request limit, timers unthrottled during the wait); nothing in this section decides them. Reliability (the bead's definition): the in-flight count reaches 0 within the cap on at least 95% of actions, and never reads 0 while the fixture server shows an open request.

The probe does both measurements in one action: `--sleep-ms N --settle` records the signals as they stand N ms after the action (what an agent that slept N ms would have found) and goes on waiting until the page settles or the cap passes. So one login per site and config gives both, and section I adds no MFA beyond B's. The reply's `after.sleep` and `after.settle` records go to `actions.jsonl` with signals, timings, the in-flight count's history and the kinds of open requests; no page text and no URLs. During the sleep the wait has already turned hidden-page timer throttling off, so the sleep snapshot sees a page that ran slightly more than a plain sleep would let it (configs a and b only; c runs unthrottled anyway).

### I0. Fixture part (coordinator only, before or after the user, about 20 minutes)

Loopback only. Uses the fixture server from 0.2 (`127.0.0.1:18481`, `localhost:18482`) and a probe of its own, so the fixture results carry no account data and can be committed.

```zsh
out=spikes/03-real-sites/results/settle-fixture-$(date +%Y%m%d)
scripts/probe.zsh start --probe settle --no-session --out-dir $out
for x in a b c; do
  scripts/probe.zsh session-open --probe settle --name fx-$x --config $x --store ephemeral
  scripts/probe.zsh navigate --probe settle --session fx-$x --url http://127.0.0.1:18481/xhr.html --settle --note "fixture $x load"
  for i in {1..20}; do
    scripts/probe.zsh click --probe settle --session fx-$x --selector '#go' --sleep-ms 700 --settle --note "fixture $x xhr"
  done
  scripts/probe.zsh navigate --probe settle --session fx-$x --url http://127.0.0.1:18481/settle-overlap.html --settle --note "fixture $x overlap load"
  for i in {1..10}; do
    scripts/probe.zsh click --probe settle --session fx-$x --selector '#go' --sleep-ms 700 --settle --note "fixture $x overlap"
    scripts/probe.zsh click --probe settle --session fx-$x --selector '#go' --sleep-ms 300 --note "fixture $x go then navigate"
    scripts/probe.zsh navigate --probe settle --session fx-$x --url http://127.0.0.1:18481/settle-overlap.html --settle --note "fixture $x navigate mid-request"
    scripts/probe.zsh click --probe settle --session fx-$x --selector '#leave' --settle --note "fixture $x leave"
  done
  scripts/probe.zsh navigate --probe settle --session fx-$x --url http://127.0.0.1:18481/delayed.html --settle --note "fixture $x delayed load"
  for i in {1..5}; do
    scripts/probe.zsh click --probe settle --session fx-$x --selector '#reveal' --sleep-ms 2000 --settle --note "fixture $x delayed"
    scripts/probe.zsh eval --probe settle --session fx-$x --js "return !!document.getElementById('late')" --note "fixture $x delayed late-present"
    scripts/probe.zsh navigate --probe settle --session fx-$x --reload --note "fixture $x delayed reload"
  done
  scripts/probe.zsh session-close --probe settle --name fx-$x
done
curl -s http://127.0.0.1:18481/api/open-requests > $out/open-requests.json
scripts/probe.zsh stop --probe settle
python3 spikes/03-real-sites/settle_check.py $out/actions.jsonl --server $out/open-requests.json
```

Expect: every `fixture <x> xhr` settle record `settled` at about 1.5 s (the 1000 ms request plus the window), every sleep record at 700 ms unsettled with one `xhr` open, "reached 0 within the cap" 100%, and 0 zero-while-open readings at 50 ms grace (the strict 0 ms line may show a few: the engine learns of a request's start a moment after the server does, and the server stamps an end on its own thread; the claim is graced, not strict). `fixture <x> overlap` (`settle-overlap.html`: four overlapping requests, the longest 2.5 s): settled at about 3 s, the count peaking at 3 and reaching 0 once. `navigate mid-request` and `leave` check the count across a navigation that leaves requests open (the probe's own navigate, and the page's after `#leave`, whose next page fetches while it parses its head): both settle, the server log marks the left requests `"abandoned": true` about when the next page committed (WebKit drops their connections), and the zero-while-open lines stay at 0 for them too. Look at those two notes specifically: a navigation is where the count resets. the settle records settle in about 0.5 s and the `late-present` eval right after says false at the provisional window (the known limit: content a page timer adds with no request and no mutation beforehand is invisible). Reading the log does not change it; only `curl -s -X POST http://127.0.0.1:18481/api/open-requests/clear` empties it, so save the log before anyone clears it.

### I1. The three flows (user present; during B, or a rerun of B)

In each B1 flow, add `--sleep-ms 2000 --settle` to every action that changes the page: step 2's `navigate`, step 4's `type` and `click`, and step 7's `navigate`; and run `scripts/probe.zsh settle --probe m2 --session <s>-<x> --note "<site> <x> after-mfa"` once right after the user approves the MFA (step 6). Keep each `--note` as `"<site> <config> <step>"`. Nothing else in B changes; the user's part is the same.

2000 ms is the fixed sleep to compare with (`--sleep-ms`; the transcripts' scripts slept, docs/feature-priorities.md section 7). To compare another sleep length on the same data, read the settle records' `metAtMs` and `networkChanges`: they say when each signal went quiet, so a different N needs no rerun.

### I2. After the flows (coordinator)

```zsh
python3 spikes/03-real-sites/settle_check.py spikes/03-real-sites/results/private/sitting-<date>/actions.jsonl
```

Per flow and config, from the summary and `actions.jsonl`, record in spikes/03-real-sites/README.md (template in RUNBOOK.md): the flow's result with settle; how many actions were unsettled at 2000 ms (a fixed sleep would have read a page still loading or changing there) and how many settled only after it; wall time if every action had slept 2000 ms (2000 x actions) against the sum of the settle records' `elapsedMs`; how many settle waits capped and what held them (`unmet`, `open` kinds: a long poll or an analytics beacon tells ofs-1t4.5 whether to set a long-request limit); `skipped` signals (expected none); and, for the fixture part, the reliability verdict. Real sites have no server log, so "never reads 0 while a request is open" is judged on the fixture only, as the bead's definition says.
