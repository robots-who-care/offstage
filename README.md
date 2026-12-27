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

## Private WebKit API

Offstage is distributed outside the Mac App Store, so it uses private WebKit API (SPI) where the public API has no route, such as text extraction, trusted input and process control. The SPI is declared in one module (`Sources/OffstageSPI`), every call goes through guards in `Sources/SPIGuard`, and each has a public fallback or reports a missing capability. A WebKit update can still change or remove any of it.

## What this repository leaves out

This is a filtered export of the development repository, not its history. Planning and process documents (the roadmap, the decision log, research and evaluation notes, milestone checklists) are kept in the development repository, as are its `research/` (raw evidence) and `spikes/` (prototypes) folders, raw harness results (`harness/results/`) and the recorded corpus (`harness/corpus/data/`). Code comments and `docs/architecture.md` still cite some of them, so those references point to files that are not here.

## Third-party notices

- **Lucide** icons (`assets/menubar/`): ISC License, in `assets/menubar/LICENSE-lucide.txt` and `LICENSE-lucide-extended.txt` (Lucide Extended).
- **Playwright's injected script** (`harness/vendor/playwright/`), used only by the development harness as a reference reader: Apache License 2.0, with Playwright's `LICENSE` and `NOTICE` in that folder. Its origin and version are in its `README.md`.
- **Swift packages** from `Package.resolved`: their license texts go into the app's `Acknowledgements.txt` (`scripts/bundle.zsh`).

## License

MIT; see [`LICENSE`](LICENSE).

Offstage is an independent project. It is not affiliated with or endorsed by Anthropic.
