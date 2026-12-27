# Page corpus

The five baseline pages of spike 2 and `harness/playwright/bench.js`, recorded once and replayed
from a local server, so every engine loads the same bytes on every run:

| id | live URL |
|---|---|
| `bbc` | https://www.bbc.com/news |
| `github` | https://github.com/microsoft/playwright |
| `wikipedia` | https://en.wikipedia.org/wiki/Apple_Inc. |
| `react` | https://react.dev/learn |
| `mdn` | https://developer.mozilla.org/en-US/docs/Web/JavaScript |

`harness/bench.zsh --corpus local` starts the server, hands the same five URLs to the native
bench (`--pages-file`) and to Playwright (`OFFSTAGE_PAGES_FILE`), and stops the server at exit.
`--corpus live` still loads the real sites, for the monthly check that the corpus has not drifted.

`harness/refs.zsh --corpus local --route js|spi` (the ref-click oracle, ofs-vhe.5) does the same
for its dev-only driver `offstage-refs`: it starts the server unless it is already running, passes
`serve.zsh --urls` as the page list (every URL must be loopback; the driver also fences each tab
to loopback with a content rule list), and stops the server at exit if it started it. It has no
`live` mode. See docs/architecture.md, "Ref-click oracle". Its refs come from the engine's snapshot
read, the call `read` in snapshot mode makes (ofs-vhe.6), and it fails a page whose snapshot refs
are not the held read's. It also passes `pages.json` itself (`--prepare`), for the pages'
preparation steps (below).

`harness/reader-bar.zsh` (the reader bar on the production read, ofs-vhe.6) does the same for
`offstage-reader-bar`, adds the ARIA fixture (`harness/fixtures/reader`, two loopback origins), and
compares the engine's snapshot read with Playwright's AI snapshot on each page. It too passes
`pages.json` (`--prepare`), for the steps naming `reader-bar`. See docs/architecture.md, "Reader bar
on the production read".

`harness/tokens.zsh` reads the five pages in `read`'s modes (text and snapshot by default; `--mode
text|snapshot|markdown|all`) through the real helper and app, right after each navigate (`--wait-ms N`
waits N ms first, to see what a page adds after its load). `--fidelity` also judges each markdown read
against the bar (headings and rendered links kept, size over text mode); see docs/architecture.md,
"Read tool, markdown mode".
It also compares each read with Playwright MCP 0.0.87's snapshot sizes (committed data, rounded), with the previous
build's result (`--baseline <file>` picks one; a default read more than 10% larger fails the run) and records each
page's `navigator.webdriver`, user agent and `visibilityState`; see docs/architecture.md, "Read tool, text mode and
harness/tokens.zsh", and the header of `harness/tokens.zsh`.

## Preparation steps

A page in `pages.json` may carry a `prepare` list: steps a harness applies to the replayed page after
each load, before it measures. Only the harnesses a step names in `harnesses` apply it; every other
consumer loads the page exactly as recorded (and `serve.py` serves only ids and URLs). One step exists:

| page | kind | applied by | what it does |
|---|---|---|---|
| `bbc` | `remove-overlay` | `refs` (`harness/refs.zsh`), `reader-bar` (`harness/reader-bar.zsh`) | removes the Sourcepoint cookie-consent message (its container, `[id^="sp_message_container_"]`, fixed over the whole viewport and holding the consent iframe) and its scroll-lock class if on, then checks they are gone and that nothing of it is at the viewport's centre |

The user ruled it on 2026-12-24 (docs/decisions.md, "Ref-click oracle: BBC's consent overlay is cleared
before sampling", `ofs-vhe.31`): the ref-click oracle gates on the prepared run and still reports the
as-is run, overlay left up, for information. The same day the user extended it to the reader bar
("Reader bar: BBC's consent banner is cleared there too, and the census hit test sees into shadow
roots", `ofs-vhe.6`): it applies the step after the load and before either reader reads, checks it
again after the census, and reports the evidence per page. Both drivers run the same code, the
dev-only library `Sources/CorpusPreparation` (the parser `PreparationSpec` and `PagePreparation`).

Fields of a `remove-overlay` step: `kind`, `harnesses`, `what` (for the report), `why` (where the rule
is written), `overlay` (a selector; every match is removed), `parts` (selectors that belong to it and
must be gone too), `scrollLock` (`element`, `class`; removed if on, checked off), `timeoutMs` (how long
to wait for the overlay, default 15,000) and `settleMs` (the wait before the checks, default 500). A
step whose target never shows up, or whose overlay remains (or, in the reader bar, comes back before
the census ends), fails the page as an error. docs/architecture.md, "Ref-click oracle", has the
details and why removal was chosen over answering the message.

A re-recording copies each page's entry, `prepare` included, into `data/manifest.json`; only `id` and
`url` are read from there.

## How it works, and why

**Approach: a recording of each page's HTTP responses, replayed by one local server that
impersonates every recorded host by name.** The options weighed:

- *Proxy record and replay (HTTP layer).* The most faithful. Rejected: HTTPS needs a CA that only
  the test engines trust, and WKWebView has no per-view trust store (it would need a challenge
  handler in every consumer, including the real app, plus `proxyConfigurations`). Every later
  consumer (reader bake-off, `refs.zsh`, `tokens.zsh`, the app bench) would have to carry proxy and
  trust plumbing. With plain URLs they need nothing.
- *Static snapshot of the page under one origin.* Rejected: scripts fetch absolute URLs and
  root-relative paths, so a single-origin copy either breaks them or needs per-page patching.
- *Chosen: virtual hosts on `*.localhost`.* Recorded host `H` is served at
  `http://H.localhost:18770`. The macOS resolver and Playwright's WebKit and Chromium resolve
  `*.localhost` to loopback, so no hosts file, no root and no CA are involved. Scripts are kept
  and run. Absolute and protocol-relative URLs of recorded hosts, and their JSON-escaped forms,
  are rewritten to the local names when served (the port is not baked into the recording, so
  `OFFSTAGE_CORPUS_PORT` can change). Root-relative paths work unchanged because each host keeps
  its own origin.

What replay changes on purpose (see `serve.py`):

- The scheme is `http`, the host names gain `.localhost`, so scripts that test `location.hostname`
  or build `https://` URLs from string parts can still fail.
- `integrity=` attributes and `<meta>` CSP tags are removed, and CSP, HSTS, COOP/COEP/CORP and
  `Set-Cookie` headers are not replayed: all would reject the rewritten bodies or origins. CORS echoes
  any request origin.
- A request nothing was recorded for answers 404 (GET) or 204 (POST etc.) and is counted. Analytics
  beacons were recorded without bodies, so they are answered locally and never reach the real
  analytics hosts. Lookup is exact path+query first, then the same path with any query.
- Video and other bodies over 6 MB are not stored (none of the five pages loaded one).

## Files

- `pages.json`: ids, live URLs and the pages' preparation steps (`prepare`, above).
- `record.zsh` / `record.js`: records the live sites with Playwright WebKit (service workers blocked,
  8 s settle after `networkidle`), twice per page at 1x and 2x device scale and merged, because a native
  WKWebView on a Retina Mac asks for 2x image variants that a 1x recording lacks. Replaces `data/`. WebKit returns some binary bodies lossy (react.dev's
  sandpack package blobs), so those few URLs are refetched with the page's own request headers.
- `data/manifest.json` and `data/blobs/`: the recording. Bodies are decoded and stored by SHA-256.
  About 28 MB for 443 responses from 31 hosts, committed to git. A re-recording changes most blobs, so
  commit one only when the corpus is meant to change, and record the new numbers beside the old.
  Recorded third-party pages are copyrighted content: leave `harness/corpus/data/` out of any public export.
- `serve.zsh` / `serve.py`: the replay server. `serve.zsh --start|--stop|--stats|--urls|--pages-file f`.
  `GET /__corpus/stats` on any host name returns request, served and miss counts.
- `verify.js`: loads each page in Playwright WebKit and Chromium against the server and reports requests
  that left the local origin, plus the DOM compared with the live page at recording time.

## Fidelity (recorded 2026-12-18 UTC, Playwright WebKit 27.2)

Replay in Playwright WebKit against the live DOM measured at recording time: elements, scripts and
visible text match exactly on BBC, GitHub and MDN; Wikipedia 18,133 against 18,134 elements; react.dev
2,349 against 2,345 (its code sandbox is timing dependent). Playwright Chromium headless-shell shows
1,393 against 1,403 elements on BBC and text lengths within about 1.5% elsewhere. `verify.js` found no
request leaving the local origin in either engine, and the native bench's `--audit-network` found no
non-loopback socket in any run.

Misses in a replay are 404s for a few images the recording never fetched (Chromium picks BBC 320 px
variants WebKit does not) and POST beacons (answered 204). A miss is deterministic, so replay stays
repeatable, but it carries a little less decoded-image memory than the live page. Analytics code that
builds `https://` URLs from string parts fails fast on the local port (TLS to a plain HTTP port) instead
of reaching the real analytics host.

## Recording blocked sites

None blocked the recording. All five returned 200 to Playwright WebKit with no consent wall or bot
challenge; GitHub and BBC were served logged-out, as the live benchmark sees them.

## Re-recording

    harness/corpus/record.zsh                  # all five pages
    harness/corpus/serve.zsh --start
    node harness/corpus/verify.js 18770        # needs PLAYWRIGHT_BROWSERS_PATH set as record.zsh does
    harness/corpus/serve.zsh --stop

## Acceptance measurements (2026-12-17, macOS 27.0.1, WebKit 22625.1.29.11.28, M4)

`harness/bench.zsh --engines native-suspend --corpus local --reps 3`, default scenarios, 120 s idle.
Raw files: `harness/results/bench/corpus-acceptance-native-{A,B,C}/`. **Memory here is the
`proc_pid_rusage` fallback (`fpSource: rusage`), not `/usr/bin/footprint`**, which hung on every call
from about 20:50 that evening (also on `vmmap` and `sample`; even `footprint -p <own shell>`). The
numbers are self-consistent but not comparable with spike 2's 659 MB footprint figure. Redo the
comparison when `footprint` answers again. Load average (1 minute) was 4 to 12 throughout, because
other agents were compiling; every step records its own.

| Run | 5-tab footprint, 3 reps (MB) | Median | Range / median |
|---|---|---|---|
| A | 585.4, 585.3, 580.5 | **585.3** | 0.8% |
| B | 634.9, 585.9, 612.1 | **612.1** | 8.0% |
| C | 606.5, 635.3, 580.4 | **606.5** | 9.1% |

- **A against B: 4.6% apart, which misses the 3% bar.** B against C: 0.9%. A against C: 3.5%. All nine
  reps pooled: median 606.5 MB, range 580 to 635 (about 4.5% either side). Two median-of-3 runs on this
  machine differ by up to about 5%, so a 3% gate would pass or fail by chance.
- **The scatter is the pages, not the corpus.** Replaying one page in all five tabs (4 reps each,
  `harness/results/bench/corpus-noise-per-page/`): BBC 443-447 MB (0.5%), MDN 349-374, Wikipedia 544-572, react.dev 820-839 (2%),
  GitHub 691-764 MB (10%). GitHub's five identical tabs even differ from each other by up to 16 MB per
  WebContent process within one run. Every request GitHub makes is served from the recording
  (its only misses are POST beacons), so the variation is script timing and GC under load. By `idle_end`
  the runs converge (about 630 MB in 7 of 9 reps), which says the 5-tab step is read while hydration is
  still allocating. Spike 2 found the same effect on live pages (about 5%).
- **A run with one WebContent process fewer** showed up once in 8 diagnostic reps (521 MB against about
  600): WebKit did not give one tab its own process. It is rare and would show as `n: 8` in a step.
- **Other results:** 0 load errors, 0 external sockets (`socketsSeen` 63-65 per run), 0 suppressed beeps,
  window guard clean in every poll. Replay misses: 44 per run, all beacons or Chromium-only images.
- Medians for other steps (A/B/C): 1 page 140.3/142.1/138.6 MB, 3 contexts of 2 pages 692.1/712.3/723.7 MB.

`harness/bench.zsh --engines playwright --corpus local --reps 1` completed with exit 0
(`corpus-acceptance-playwright/`): 5 tabs, rusage footprint, WebKit 817 MB and headless-shell 648 MB; 1 page
218 and 165 MB; after 120 s idle 827 and 554 MB. No load errors, 0 unknown-host requests.

To make a 3% gate meaningful, use more reps (5 to 7), take the median, and run on a quiet machine, or
set the gate at `median + max(2 x spread, 5%)` as the roadmap's M8 criterion already does.
