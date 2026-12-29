# Benchmark harness

Single entry point: `harness/bench.zsh`. It wraps the native binaries built from
`harness/bench-native/` (spike 2's sources plus corpus, silence and invisibility support) and the
Playwright baseline (`harness/playwright/bench.js`, spike 2's `bench.js` with three marked changes:
`OFFSTAGE_PAGES_FILE` replaces the live pages, and `footprint` gets a timeout with a labelled fallback).

## Install (once, and again after a reboot only if the cache is gone)

    harness/playwright/install.zsh

Runs `npm ci` against the committed lockfile (playwright 1.66.0 exactly) and installs
`webkit` and `chromium-headless-shell` into `~/Library/Caches/offstage/ms-playwright`
(override with `OFFSTAGE_PLAYWRIGHT_BROWSERS`). That folder is outside
the repository, so a backup of it never copies it, and it survives reboots.

## Run

    harness/bench.zsh --engines playwright --reps 1
    harness/bench.zsh --engines native-suspend,native-none --scenario one,five_idle --idle-ms 20000

Flags: `--engines` (`playwright` = `pw-webkit,pw-chromium-shell`; also
`native-suspend|native-none|native-active`), `--reps N` (default 3), `--scenario list`
(`cold cold_blank one three_ctx three_ctx_shared five_idle`; Playwright only has
`cold one three_ctx five_idle`), `--idle-ms` (default 120000), `--out dir`,
`--corpus live|local`, `--target spike|app` (see "The real host" below). Engine order rotates each rep. Native
binaries are built by `harness/bench-native/build.zsh` when missing or older than their sources.

`--corpus local` replays the five pages from the recording in `harness/corpus/` (see its README)
for every engine, so runs repeat and Playwright sees the same bytes as native. The script starts
the replay server for the run (port `$OFFSTAGE_CORPUS_PORT`, default 18770) and stops it at exit.
`--corpus live` loads the real sites; use it for the monthly drift check. The native bench also gets
`--audit-network`, which lists any non-loopback socket the WebKit processes hold after the five
pages load (`externalConnections` in `native.jsonl`; empty is the expected value).

Memory source: each step records `fpSource`. `footprint` is the spike's metric. If `/usr/bin/footprint`
does not answer within 12 s (it wedged for a whole session on 2026-12-17), the step falls back to the
summed `phys_footprint` from `proc_pid_rusage` and says so with `fpSource: "rusage"`. Do not compare
the two sources: rusage does not de-duplicate shared pages.

Silence and invisibility: the native bench installs `AlertBeepSuppression`, mutes page audio, and
aborts with exit 3 if any window of its own process is visible on a display (polled every 250 ms).
`native.jsonl` records `alertBeepsSuppressed` and `windowGuardCleanPolls`.

## Results

`harness/results/bench/<timestamp>/` holds `meta.json` (git sha, macOS build, WebKit version,
timestamp, Playwright version and browser revisions, reps, engines, corpus manifest hash), `native.jsonl`,
`playwright/results.jsonl` and, for `--corpus local`, `corpus-pages.json` and `corpus-stats.json` (requests,
served and missed). Summarize with `spikes/02-memory-bench/summarize.py`.
Numbers are only valid on a quiet machine (no other WebKit or heavy work running).

## The real host (`--target app`)

    harness/bench.zsh --target app --corpus local --reps 5

Runs the spike 2 scenarios against `build/Offstage.app` instead of the spike's WKWebView: the bench
plays Claude Code's side of MCP through the real helper (`harness/bench-app/bench_app.py`, built on
`scripts/e2e/mcp_relay_scenarios.py`), so pages load in the app's own sessions through its own
launch path. It needs `--corpus local` (plain `http://<host>.localhost:18770` URLs, no proxy or CA),
takes `build/offstage-app.lock` for the whole run, ignores `--engines` and quits the app at exit.
Scenarios: `cold cold_blank one five_idle three_ctx five_sessions` (the last is new: 5 sessions, so
5 stores, with 1 page each). Rows carry `engine: "app"` in `native.jsonl`; `check.zsh` reads them
through the `host(sc)` jq definition.

- **Cold start.** Every scenario begins with the app quit (`offstage-mcp --dev-quit`), waits out
  launchd's 10 s restart throttle, then starts a helper, which makes launchd start the app.
- **launch_ms** is the app's own figure: `LaunchClock` (Sources/HostShell) measures from the
  kernel's process start time to the XPC listener accepting, and brackets the same span with an
  `os_signpost` interval named `launch` (category `launch`; `log show --signpost`). It is in
  `status --json` as `app.launch_ms`. Process start time is set when the process is created, a few
  hundred microseconds before exec, and the signpost message splits off the time before `main`.
  Inside the interval, `phase` events (`LaunchClock.mark`) give each step's milliseconds since
  process start, so `/usr/bin/log stream --signpost --predicate 'subsystem == "io.github.robots-who-care.Offstage" AND category == "launch"'`
  during a run shows where a slow launch went (2026-12-29: about 50 ms before `main`, 60 ms in
  `NSApplication.shared`, 28 ms creating the status item, the rest under 10 ms each). The first
  launch of a run is slower than the rest (page cache, and the first launch of a new build's
  signature); every row's value is kept.
- **The state folder walk is off the launch path** (2026-12-29). `HostShell.start()` used to check
  the mode of every entry under `~/Library/Application Support/Offstage` before the listener came
  up; with 2,127 spill entries that took 61 ms of each launch, which is most of what moved
  launch_ms from 140 to 216 ms between 12-22 and 12-28. The root is still made private on the
  launch path (`StateDirectory.prepareRoot()`); the walk runs on a utility queue after it.
  launch_ms and first_blank_page_ms were then re-based from a 7-rep run (`20261228-214618`,
  after a 3-rep warm-up so the new build's first launch stays out): the rest of the rise is the
  cost of features added since 12-22, not the OS (docs/decisions.md, 2026-12-29).
- **first_blank_page_ms** is the first `navigate` of a fresh session on the launched app, to an
  empty page the corpus server serves at `/__corpus/blank` (`navigate` takes only http and https,
  so spike 2's `about:blank` is not available). `coldStartToHandshakeMs` is also recorded.
- **Memory** is the app's own footprint report (`status --json`): the host plus every process macOS
  holds responsible to it, summed from `proc_pid_rusage` phys_footprint (`fpSource: "rusage"`, never
  `footprint(1)`). Unlike the spike rows it includes the host process, the launch probe's leftovers
  and processes such as SetStoreUpdateService, so compare to the spike's figures by shape, not value.
  `kinds` counts processes by role; `n` is all of them (10 for `five_idle`: host, 5 WebContent,
  Networking, GPU, SetStoreUpdateService and an audio sandbox helper).
- **CPU** (`cpuSec`) is `ps` time summed over the same processes. The idle CPU delta reads CPU
  before it asks the app for status, so the status request itself is not charged to the idle window.
- **Closing.** Ending a helper detaches its session; the host keeps the session's pages until its
  idle policy unloads them. `leftover` after `after_close_all` therefore counts what the host still
  holds, not leaks, and `three_ctx`'s `after_ctx_close` steps show no drop for the same reason.
- **Invisibility.** `build/harness/e2e-probe` samples the window server every 250 ms; a window of
  the app on a display aborts the run with exit 3. The app's own counters (`counters`,
  `suppression`) are stored per row.
- **Process counts.** `summarize_app.py` writes `summary.json` and prints every step whose
  WebContent count differs between reps (`processCountFlags`); a step with fewer processes than
  its usual count has a lower footprint (a tab shared a process).
- **Load.** Each row has `loadStart` and `loadEnd` (`vm.loadavg`); `meta.json` has `load_start`,
  `load_end` and `uptime`.
- **Thresholds.** With `--reps` 5 or more, `bench-app/update_thresholds.py` writes the median,
  relative standard deviation, ceiling (rule above), `status: "measured"` and `measured_run` of
  every metric that has a `samples` jq expression into `thresholds.json`, editing in place. Launch
  and first-page metrics also carry the roadmap budget (`budget`: 300 ms and 500 ms); the updater
  warns when the rule's ceiling lands above it.

## Thresholds and the repeatability rule

`harness/thresholds.json` holds one entry per metric (source, jq value expression, baseline, ceiling,
status `provisional` or `measured`, `enforce_from` milestone). `harness/check.zsh --milestone M<n>`
judges the newest eligible result of each metric (gate, bench, e2e `--json`, tokens, idle, exit
reports) and prints PASS, FAIL, TRACK, MISSING or STALE. It exits 1 on a FAIL, MISSING or STALE
metric whose `enforce_from` is at or before `<n>`; later metrics print TRACK with the verdict they
would have had. A result is STALE when its `git_sha` does not identify the current contents of the
source paths named in the thresholds file (compared by content, so a commit that changes nothing in
those paths does not stale it), when it is older than 7 days, or when it predates the app binary
(e2e). Memory, CPU and launch metrics are judged only on results with at least 3 reps. e2e reports
carry no git_sha, so the caller saves `harness/e2e.zsh --suite <name> --json` output under
`harness/results/e2e/`.

### Decision: median plus max(2x spread, 5%), not "5-7 reps on a quiet machine"

The rule from `docs/decisions.md` (memory metric entry) stands: ceiling = baseline median x
(1 + max(2 x spread, 5%)). ofs-0ry.15 left open whether to keep it or to demand 5-7 reps on a
quiet machine. Kept, with spread defined as the relative sample standard deviation across reps.

Why:
- **The data.** Nine native-suspend `five_idle` reps on the local corpus (three runs of three,
  `results/bench/corpus-acceptance-native-{A,B,C}`): 5tabs footprint 580-635 MB, median 585.9,
  relative sd 3.7%; per-run medians 585, 612 and 606 MB (up to 4.6% apart). Idle_end: median 631.7,
  relative sd 3.2%. The worst per-run median sits 4.5% above the pooled median, so a bare 5% margin
  leaves almost no headroom; 2 x sd gives 7.5%.
- **Standard deviation, not range.** The range of those nine reps is 9.4% and grows with every rep,
  so a ceiling built on it loosens as the baseline gets better. The sd does not. MAD was tried and
  rejected: 0.5-0.9%, because the footprint is bimodal after idle (GitHub's page makes the
  difference) and MAD ignores the second mode.
- **The 5% floor** stays because an sd from few reps can be small by luck.
- **Quiet machine not required.** This Mac is in use while benchmarks run; waiting for quiet would
  mean no measurement. The spread term charges the noise to the ceiling instead. A quiet host is
  still better: baselines come from at least 5 reps, and `--reps 7` is the recommended count for the
  real-host baseline (ofs-faf.20).
- **How a check run is judged.** A check run needs at least 3 reps and is judged on its median
  against the ceiling. A FAIL from 3 reps is confirmed by one rerun with 5 reps before anyone files
  a regression; only the 5-rep median counts.
- **Self-check.** `check.zsh` exits 2 when a `median_plus_spread` ceiling in the thresholds file
  differs from baseline x (1 + max(2 x spread_rel, 5%)) by more than 0.5%, so a ceiling cannot be
  loosened by hand without changing the baseline and spread beside it. Ceilings marked
  `tighten_only` (gate, inline read, wake and restore) also fail when they exceed the committed value.

Provisional ceilings in `thresholds.json` come from those nine spike-target reps (`target: spike`,
`fpSource: rusage`, local corpus). `all_rusage` in the metric filters keeps a `footprint(1)` result
out of a rusage baseline. They become `measured` when ofs-faf.20 runs the bench against the real host.

## Floor after close (2026-12-18, ofs-3jg.9)

Question: what does the real host still hold when every session is closed, which processes stay,
and can a public step release them? Raw rows: `harness/results/bench/20261218-124403-floor/`
(`floor.jsonl` from `harness/idle-probes/floor_probe.py`, `summary.json`, and `release-*.jsonl` from
`harness/idle-probes/release_probe.swift`); the figure `harness/check.zsh` reads is
`harness/results/idle/20261218-124403-floor.json`.

Method. Per rep: the app quit and cold-started; two Claude sessions (their own helpers) with five
corpus pages between them (3 + 2 tabs); `tabs list` then `tabs close` on every tab; every helper
ended; then the app's status footprint ledger (host plus every process macOS holds responsible to
it, `proc_pid_rusage` phys_footprint, never `footprint(1)`) at 2 s, 30 s, 2 min and 5 min after the
helpers ended. Every pid the ledger had named was polled every 2 s for its exit, and the app's own
liveness was checked through launchd before each status call (a status call would restart an app
that had exited). 3 reps, local corpus, 9 processes open (host, 5 WebContent, GPU, Networking, audio
helper) plus SetStoreUpdateService.

Footprint of the whole app (ledger total, MB), per rep and median:

| sample | rep 1 | rep 2 | rep 3 | median |
|---|---|---|---|---|
| open (5 tabs, 2 sessions) | 527.3 | 581.1 | 583.5 | 581.1 |
| every tab closed | 59.9 | 65.6 | 66.8 | 65.6 |
| helpers ended +2 s | 59.7 | 65.3 | 66.4 | 65.3 |
| +30 s | 53.9 | 59.2 | 60.4 | 59.2 |
| +2 min | 34.4 | 38.5 | 38.5 | 38.5 |
| +5 min (the floor) | 36.7 | 37.3 | 37.1 | **37.1** |

The measured floor is 37.1 MB: the M1 host cold figure (34.8 MB) plus 2.3 MB. The app process itself
never exited in any rep (it stays at 22.1-22.7 MB; launchd keeps it).

Fate of each process (identical in all 3 reps):

| process | fate | when |
|---|---|---|
| WebContent (x5) | exits | gone by the "every tab closed" sample, within 2 s of the last `tabs close` |
| GPU | exits | 58.2-58.3 s after the helpers ended (about a minute after the last WebContent), on its own |
| audio sandbox helper | exits | at the same poll as the GPU process |
| Networking (10.5-11.7 MB) | **stays** | still there at +5 min |
| SetStoreUpdateService (2.3-2.8 MB) | **stays** | present at launch, still there at +5 min |
| the host (Offstage) | stays | 22.1-22.7 MB at +5 min |

What releases the stayers, with public API only (`release_probe.swift`: a plain AppKit process with
activation policy `.prohibited`, two non-persistent `WKWebsiteDataStore`s and two `WKWebView`s that
never get a window, run through the disclaim wrapper; 90 s observation per variant, one run each):

| step | WebContent | Networking | GPU and audio helper |
|---|---|---|---|
| close the web views, keep the stores referenced | gone within 5 s | **stays** (10.1 to 9.3 MB, to the end of the 97 s) | gone between the 61 s and 66 s samples |
| close the web views and drop the last store references | gone within 5 s | **exits within 5 s of the release** | gone between the 61 s and 67 s samples |
| the same after `removeData(ofTypes: all)` on each store | gone within 5 s | exits within 5 s | gone between the 61 s and 66 s samples |

So the Networking process is held by the data store, not by the pages: it ends when the last
`WKWebsiteDataStore` of its process pool is released, with no new SPI and no `terminateNetworkProcess`.
The wipe is not needed. Offstage never releases a store: `WebKitEngine.createSession` adds the
`WebKitSession` (which owns its store) to `sessions`, and nothing removes it; `unload` closes tabs
and, for `.terminateProcesses`, calls the SPI `terminateNetworkProcess`, which `ofs-3jg.10` builds on.
GPU and the audio helper end by themselves about a minute after the last page, so nothing is
needed for them. Nothing was found that ends SetStoreUpdateService, and none was looked for beyond
this probe. Not verified: persistent stores (`WKWebsiteDataStore(forIdentifier:)`, which the product
uses for logged-in sessions) were not in the probe, so the result covers non-persistent stores only.

Follow-up proposed, not shipped: when a session ends (or at `.terminateProcesses`), remove the
`WebKitSession` from the engine's `sessions` dictionary so its store is released, and check the same
on a persistent store. Expected floor then: host plus SetStoreUpdateService, about 25 MB (Networking's
11 MB gone), measured only as the probe's "Networking exits" fact, not through the app.

Thresholds. `floor_total_footprint_mb` in `thresholds.json` now has ceiling 134.77 MB: the M1 host
cold footprint plus 100 MB. The cold figure is the median of the `cold` step of `host("cold")` in
`harness/results/bench/20261218-025315/native.jsonl` over its 5 reps (31.91, 34.67, 34.77, 34.77,
34.88 MB; median 34.77 MB). The rule is named `host_cold_plus_100` and is not self-checked, since it
has no spread term. The measured floor (37.1 MB) uses 2.4% of the 100 MB allowance, so the ceiling
catches a leak that keeps a page or a process pool alive, not a drift of a few MB.

Networking rule. The floor counts whatever the app's status ledger lists, and the ledger lists every
process macOS holds responsible to Offstage (the responsibility attribution of
`Sources/HostShell/ProcessFootprint.swift`). The Networking process Offstage starts is responsible to
it, stays alive after all sessions close, and its 10-12 MB therefore counts in the floor; it is not
subtracted. A Networking process that macOS attributes to another app is not in the ledger and is not
counted, even if it serves Offstage's stores. If the follow-up above lands, Networking exits and the
floor drops by its footprint; the ceiling stays at cold + 100 MB. The `floor_total_footprint_mb`
reading is the median of the +5 min sample over at least 3 reps, from `results/idle/*.json` files
that carry `total_footprint_mb` (the metric's `where` keeps the wake and restore files out of it).

Cold launch, no sessions (`20261218-124403-floor/cold-launch-fates.jsonl`, one run): the app plus its
helper attached, status read at 3, 30, 61, 90 and 120 s: 35.0, 34.7, 23.5, 22.3, 22.3 MB. The GPU
process (5.5 MB) and the audio helper (5.6 MB) that the launch probe leaves behind exit between 30 s
and 61 s after launch, so the M1 "cold" footprint (34.8 MB, which the ceiling is built on) is a
snapshot taken while they are still alive; the app with nothing loaded settles at about 22.3 MB
(host 20.0 plus SetStoreUpdateService 2.3). The ceiling therefore has more room than 100 MB over the
resting cold footprint, which is a reason not to tighten it before the Networking follow-up lands.

## Idle CPU attribution (2026-12-18, ofs-fjm)

Question: the real host's `five_idle_cpu_sec` is 0.47 s against the spike's native 0.36 s. Which
process carries the difference, and is one Offstage component (a timer, the window guard's polling,
the status icon, the parked-window watchdog) the cause? Raw rows: `harness/results/bench/20261218-130709-idlecpu/idle_cpu.jsonl`
from `harness/idle-probes/idle_cpu_probe.py`.

Method. `five_idle` (five corpus pages, then an untouched 120 s window), run 4 times through the real
app and 4 times through spike 2's `native-suspend` binary (`build/bench-native/memory-bench`, started
through `disclaim` like `bench.zsh`), alternating, on the same corpus, in one session. Per process,
`ri_user_time + ri_system_time` and the interrupt and package-idle wakeup counters come from
`proc_pid_rusage` at the start and end of the window, plus a sample every 10 s (app) or 2 s (native)
for the shape. For the app the window is the one `bench_app.py` measures, with the status request
outside it. The native binary does not mark its window from outside, so the window is the stretch
ending at the last sample that still holds every process, 119-121 s. The native WebContent and
Networking processes are not responsible to the binary, so they are found by name and cut down to the
pids the binary reports as `preClosePids`.

CPU seconds over the window, per rep and median:

| process | app, 4 reps | app median | native, 4 reps | native median |
|---|---|---|---|---|
| host (Offstage, memory-bench) | 0.287 0.320 0.320 0.326 | 0.320 | 0.353 0.354 0.360 0.355 | 0.355 |
| Networking | 0.162 0.160 0.179 0.169 | 0.166 | 0.156 0.160 0.144 0.143 | 0.150 |
| GPU | 0.004 0.004 0.004 0.005 | 0.004 | 0.002 0.002 0.002 0.021 | 0.002 |
| WebContent (5, summed) | 0.002 0.002 0.001 0.003 | 0.002 | 0.000 each rep | 0.000 |
| audio helper | 0.000 | 0.000 | 0.000 | 0.000 |
| SetStoreUpdateService | 0.000 | 0.000 | not present | |
| **sum of the above** | 0.455 0.486 0.505 0.502 | **0.494** | 0.511 0.516 0.506 0.519 | **0.513** |
| the bench's own `ps` figure | 0.43-0.48 (earlier 5-rep run, median 0.47) | | 0.54 0.55 0.56 0.56 | 0.555 |

Wakeups over the window (interrupt, per rep): host 272-330 (app) against 484-494 (native);
Networking 977-1055 against 943-1018; GPU 54-58 against 39-45. User and system split of the host:
0.24-0.27 s user and 0.05-0.06 s system (app), 0.28-0.30 and 0.06-0.07 (native). The app host's
per-10 s CPU is flat, 0.021-0.029 s in every window of every rep, with no burst.

What this says:
- **There is no gap to attribute in this session.** Measured the same way, in the same hour, the
  native binary uses as much CPU as the real host or more: 0.513 s against 0.494 s by `rusage`, and 0.555
  s against 0.47 s by the bench's `ps` method. The spike's 0.36 s did not reproduce for the native
  binary today. It is the median of nine spike reps that range from 0.24 to 0.56 s
  (`corpus-acceptance-native-{A,B,C}`, `native-suspend` `five_idle`), so the 0.47 s the host
  measured on 2026-12-18 sits inside the spike's own spread, and 0.36 vs 0.47 is not a difference
  this method can resolve.
- **Where the CPU goes, in both:** the host process (0.32 s app, 0.355 s native) and the Networking
  process (0.15-0.17 s, the same in both, so it is the corpus pages and not Offstage). GPU,
  WebContent, the audio helper and SetStoreUpdateService together are under 0.01 s.
- **Offstage's own host is cheaper than the spike's host**, by 0.035 s and 160-200 fewer interrupt
  wakeups per window (about 1.5 a second). No component of Offstage shows up as a cost. The
  window guard's polling, the status icon, the parked-window watchdog and the status footprint walk
  were not isolated one by one: the host's total is already below the spike's, so there was no
  excess to split. Nothing is proposed for the product.
- The three extra processes the app counts (host, SetStoreUpdateService, audio helper) add 0.00 s,
  so counting them does not move the figure.

Limits. 4 reps per target; the window for native is found from the end of the run, +-3 s, so its
totals could be off by about 2%; `ps` and `rusage` differ by rounding (10 ms) and by method, so the
two "native" figures (0.513 and 0.555) are both shown and neither is compared with the spike's 0.36
as if it were the same instrument. The Mac was in use (load average 1.7-2.7 during the app reps).
Whether the spike day's 0.36 s was a quieter machine, an older WebKit build or luck was not
established. A page-driven cost (Networking, 0.15-0.17 s) varies with the recorded corpus and the
engine's timers, not with Offstage. The flat 2.6 ms/s the host spends could be attributed to a
component only with a per-component profile (`sample` hangs on this Mac and was not used); it is
below the spike's host figure, so it was not pursued.

## Product identity (2026-12-18, ofs-4cg)

`sha_paths` in `harness/thresholds.json` dates a bench result by the harness that produced it, so
an edit under `Sources/` never made `launch_ms` or the memory baselines stale. Each run's
`meta.json` now also records `product_sha`: `harness_git_sha` over `Sources` and `Package.swift`
(the same helper and formula as `git_sha`). The bench source names it with `"product_sha":
"$meta.product_sha"` and `"product_sha_paths": ["Sources", "Package.swift"]`; any source may add
the same two keys.

`harness/check.zsh` compares it by content, as it does `git_sha`. A metric that passes every
other check but whose `product_sha` does not match the current product, or whose result records
none, is **WARN**, and the line says why. WARN never fails the run. A value over the ceiling is
still FAIL. With `--strict` the same condition is **STALE**, which fails.

Why WARN by default: with STALE, every `Sources/` edit would need a 13-22 minute bench rerun
before `check.zsh` is green. Milestone exits use `--strict` (criterion 5 of `harness/exit/M1.json`),
so an exit needs a bench result of the build under test.

To make the result fresh, run `harness/bench.zsh --target app --corpus local --reps 3`: it records
the new `product_sha` and does not rewrite thresholds. Only `--reps 5` or more does. Results
written before this change have no `product_sha`, so they WARN (STALE under `--strict`) until
rerun. Self-test: `harness/test/check-product-sha.zsh`.
