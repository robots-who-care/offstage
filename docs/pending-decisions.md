# Decisions waiting on you

One decision is ready. The rest come out of the M2 sitting.

## Ready now: the reader (`ofs-1t4.2`)

**Update 2026-12-22.** You asked for a deeper search for a macOS-native reader without Playwright. The result is in `spikes/06-reader/NATIVE.md`.
- **Best native route:** WebKit's text extraction read as JSON, with clipped content off. It covers 3,584 of 3,638 Playwright interactive lines, and 464 of 464 hovers landed where the hit test passed.
- **Weaknesses:** names are taken literally from the page markup (Wikipedia's 471 back-links have none), and the whole reader rests on a private WebKit call that changed between 27.0 and 27.3.
- **The accessibility tree** needs the Accessibility grant and a window. **Page JavaScript** has no native role or name API.
- **New recommended default:** adopt the extraction reader if a confirming bake-off against the Playwright snapshot passes a bar you set. If it fails, either add a small first-party script to fill in names, or keep Playwright.

The original recommendation follows.

Evidence: `spikes/06-reader/README.md`, a bake-off on the 5 corpus pages in hidden and suspended views. This decision unblocks most of M3: the injected script, refs, the snapshot read, and click and fill by ref.

**Recommended default:**
1. **Primary reader: Playwright's snapshot script**, vendored and pinned, run in a private isolated world.
   - Agents already know its output shape. It behaves the same hidden and suspended.
   - **Fallback:** WebKit's text-extraction tree, used only if the script fails to install.
2. **A ref acts as a point:** resolve it, scroll it into view, take the centre of its first visible rect, hit-test there, then send the trusted click.
   - This never missed when the hit test passed: 1,380 of 1,380.
   - WebKit's own node ids are used only where WebKit needs a node: typing and choosing a `<select>` option.
3. **Refs live for one page load:** they are dropped on every navigation or reload, and a stale ref fails with "not found".
4. **Text mode is the page's own `innerText`** (1 to 20 ms).
   - Don't ship WebKit's Markdown output: it failed the fidelity bar on all 5 pages.
   - Markdown mode (`ofs-5uz.5`) needs another route, or should be dropped.
5. **Cost:**
   - a 334 KB script (Apache-2.0);
   - 11 to 18 ms to install per page;
   - 12 to 22 ms per snapshot on ordinary pages, 107 ms on Wikipedia;
   - large snapshots spill to a file, as text already does.

**Alternatives:**
- Make WebKit's text extraction primary: it's 1.8 to 5.8 times faster on most pages, but its refs miss wrapped links (69 of 90 on Wikipedia) and include unrendered entries.
- Use both readers side by side behind a flag. That costs more code for the same agent-facing result.

## After the M2 sitting

The settle signal, when a page goes live, the 1Password route, formula signing, and the persistence model. Each appears here with a recommended default once its spike data exists.

## Tasks that need you present (not decisions)

- **The M2 sitting, about 61 minutes, `docs/m2-sitting.md`:**
  - real sign-ins on GitHub, UniFi cloud and Azure Portal under three hiding modes;
  - watching a page get revealed and hidden;
  - one Claude Code crash-and-retry check;
  - one `/clear` check;
  - the M1 exit look at Mission Control and App Expose, with an optional Screen Recording grant.

  It is ready to run whenever you have an hour.
- **Spike 4, 1Password (`spikes/04-1password/RUNBOOK.md`, about 2 to 4 hours, mostly waiting):**
  - you approve the DesktopAuth and data-sharing prompts;
  - you create a throwaway test item that has a password and a one-time code.
- **Before M10:** name the Azure value that the Azure dogfood task reads back, and confirm the copyright holder for the MIT license (you or the org).
- **Whenever convenient:** restart the Mac. `footprint`, `vmmap` and `sample` have hung system-wide since 2026-12-17 about 20:13. `ofs-hd3` rechecks them after the restart.
