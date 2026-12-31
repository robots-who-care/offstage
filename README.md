# Offstage

Offstage is a native macOS browser for agents: it gives Claude Code sessions, over MCP, web pages that stay out of your way. Each session gets invisible `WKWebView` pages:

- **Trusted input** that reaches the page as real clicks and keys, with no window on screen and no focus stolen.
- **1Password fills** for passwords and one-time codes, bound to the frame's real origin. Values never appear in the agent's context.
- **Menubar handoff:** you can open any session as a real window, step in (a CAPTCHA, an approval), and hide it again.
- **Persistent logins** per profile, with an opt-out.
- **Idle unload:** hidden pages are suspended and then dropped when no agent is using them.
- **History** of visits and tool calls.

How the code fits together is in [`docs/architecture.md`](docs/architecture.md).

## Status

Pre-release and under active development. Offstage is not installable yet: there is no release, and nothing here is supported. The plan is a Homebrew tap (a source formula first, a notarized cask later). It will never be on the Mac App Store.

## Requirements

- macOS 27 on Apple silicon.
- The Command Line Tools with Swift 6.4 (the MacOSX27.0.sdk). Xcode is not needed.

## Build and test

```zsh
scripts/swiftpm.zsh build                      # release build into build/swiftpm
scripts/swiftpm.zsh test                       # all tests (swift-testing)
scripts/swiftpm.zsh test --filter ReaderBridgeTests
```

The tests open hidden web views and serve fixture pages on loopback. They show no window and make no sound, and a full run takes several minutes. Tests that replay the recorded corpus (`harness/corpus/data`, third-party pages that are not published) are skipped. `harness/corpus/record.zsh` records the corpus again. The other scripts in `scripts/` and `harness/` are described in `docs/architecture.md` and in each script's header.

## Shortcuts

Offstage works with the Shortcuts app through links and commands. Native Shortcuts actions will come with a later, prebuilt release.

**Links**, for Shortcuts' Open URL action (or `open` in Terminal). Each one does what the matching item in Offstage's menu bar menu does:

| Link | What it does |
|---|---|
| `offstage://reveal?session=<name or id>` | Shows that session's page in a window, as choosing its row in the menu does. The value is the session's name, its full id, or the 6-character id the menu shows. A value that matches no session, or more than one, does nothing. |
| `offstage://settings` | Opens Settings. Add `?pane=general`, `profiles`, `advanced` or `about` to open a pane. |
| `offstage://pause` | Pause All Sessions. |

Write a space in a name as `%20`: `offstage://reveal?session=Docs%20research`. A link Offstage does not recognize does nothing.

**Commands**, for Shortcuts' Run Shell Script action. Run Shell Script doesn't search Homebrew's folder, so use the full path:

```zsh
/opt/homebrew/bin/offstage-mcp sessions          # one line per session: id, name, profile and state, separated by tabs
/opt/homebrew/bin/offstage-mcp sessions --json   # the same, as a JSON array
/opt/homebrew/bin/offstage-mcp status --json     # everything Offstage reports, as JSON
```

These only read. Each one starts Offstage if it isn't running.

**Example: reveal a session in one step.** A Shortcut with a single action, Open URL, set to `offstage://reveal?session=Docs%20research`. Give it a keyboard shortcut, or pin it to the menu bar.

**Example: pick a session from a list.**

1. Run Shell Script: `/opt/homebrew/bin/offstage-mcp sessions | cut -f2 | grep .` (the names of the named sessions)
2. Split Text, by New Lines
3. Choose from List
4. URL Encode the chosen item
5. Open URL: `offstage://reveal?session=` followed by the URL Encoded Text

Links and commands aren't a lock: any app or script on your Mac can open a link or run a command, an agent's shell included. That's why no link resumes: a link can pause every session, but only Resume All Sessions in the menu ends a pause, so an agent can't lift it. `offstage://resume` does nothing, and Offstage's log names the app or process that opened it.

## Private WebKit API

Offstage is distributed outside the Mac App Store, so it uses private WebKit API (SPI) where the public API has no route, such as text extraction, trusted input and process control. The SPI is declared in one module (`Sources/OffstageSPI`), every call goes through guards in `Sources/SPIGuard`, and each has a public fallback or reports a missing capability. A WebKit update can still change or remove any of it.

## What this repository leaves out

This is a filtered export of the development repository, not its history. Planning and process documents (the roadmap, the decision log, research and evaluation notes, milestone checklists) are kept in the development repository, as are its `research/` (raw evidence) and `spikes/` (prototypes) folders, raw harness results (`harness/results/`) and the recorded corpus (`harness/corpus/data/`). Code comments and `docs/architecture.md` still cite some of them, so those references point to files that are not here.

## Third-party notices

- **Lucide** icons (`assets/menubar/`): ISC License, in `assets/menubar/LICENSE-lucide.txt` and `LICENSE-lucide-extended.txt` (Lucide Extended).
- **Playwright's injected script** (`harness/vendor/playwright/`), used only by the development harness as a reference reader: Apache License 2.0, with Playwright's `LICENSE` and `NOTICE` in that folder. Its origin and version are in its `README.md`.
- **Swift packages** from `Package.resolved`: their license texts go into the app's `Acknowledgments.txt` (`scripts/bundle.zsh`).

## License

MIT; see [`LICENSE`](LICENSE).

Offstage is an independent project. It is not affiliated with or endorsed by Anthropic.
