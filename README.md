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

## Read-only sessions

A session can be made read-only: its pages load and can be read, clicked and filled, but they can't send writes. An agent turns it on with `read_only: true` on `navigate` (on its own, or with the page to open, which then loads read-only from its first request). A profile can start all its sessions read-only: for now, set `"readOnly": true` in that profile's entry in Offstage's `settings.json` (the Settings window has no switch for it yet). No agent can turn it off. You turn it off from the session's row in the menu bar menu (Turn Off Read-Only, under the row, which reads "Read-only"). `offstage-mcp status` shows it too.

While a session is read-only, Offstage:

- refuses every navigation whose method isn't GET or HEAD (form posts, in frames and new windows too, and a redirect that would post again);
- refuses a page's fetch and XHR requests that write (POST, PUT, PATCH, DELETE), beacons, link pings, new WebSockets, workers, service workers, WebRTC, WebTransport and event streams;
- refuses the agent's own scripts (`evaluate`), `sign_in` and `fill_totp`;
- reports each refusal in the agent's next reply: the method, how the page tried, and the address's origin, never the data;
- reports any write that still went out, if one gets past every layer.

Turning it on loads each open page again, so connections the page opened earlier end. A page that is the answer to a form post isn't loaded again (that would post the form again), and neither is a page you have open in a window. Their earlier connections stay open until they load another page.

**What it can't refuse:**

- GET requests that change something: a logout link, a "delete" link, a tracking image. Offstage can't tell them from reads.
- Data sent out in a GET: in the address, or an image's URL. Read-only doesn't stop a page from leaking what it shows.
- A write a page's script gets out some way Offstage doesn't know of. Offstage reports it after it has gone out, but can't stop it.
- Requests WebKit makes by itself, such as security reports and prefetches.

Pages that need a worker or an event stream to show their content may not work while a session is read-only.

## Local network

A website open in an agent session can't reach devices on your local network: its requests to a private address (10.x, 172.16-31.x, 192.168.x, 100.64-127.x, 169.254.x, IPv6 unique-local and link-local addresses, `.local` and `home.arpa` names, and single-word host names such as `router`) are refused, including those it makes from its workers, and so are its links, forms and pop-ups that lead there. This keeps a page's script from probing your network or sending commands to your router. Requests to your own Mac (`localhost`, 127.0.0.1) work as usual.

Video calls and other WebRTC connections on websites go through the site's relay server only: a website can't use WebRTC to reach a device on your network directly, and a connection that needs a direct path, with no relay, doesn't work.

An agent can still open a local address itself with navigate. The first time it does, macOS asks whether Offstage may find and connect to devices on your local network. That is what the prompt usually means, but a website can still raise it in the ways below. Once a local page is open, it works as it would in a browser.

What it can't catch:

- Any name a website requests that leads to a private address, such as a device maker's name for your device or a site whose own name points at your network. The check reads addresses as written, not where they lead.
- WebTransport connections a website opens from a worker.
- While a website sets up a WebRTC connection, macOS may still show the prompt.

macOS's Local Network permission still applies to all of these: nothing reaches your network unless you allow it.

## Sessions without saved logins

Each profile keeps its own saved logins: its sessions share one WebKit store, so a sign-in lasts across sessions and restarts. A session can keep none instead: its browser starts signed out, and its cookies and site data are gone when the session ends. An agent asks for this with `saved_logins: false` on its first `navigate`, before the session's browser opens; once the browser is open on the profile's saved logins, the call is refused and loads no page. A profile can keep none for all its sessions: for now, set `"savedLogins": false` in that profile's entry in Offstage's `settings.json`. While `settings.json` can't be read, every new browser keeps none. `offstage-mcp status` shows why a session keeps none.

At each launch, Offstage looks for stores of its own that nothing uses anymore. It considers only folders in its own WebKit data folder that it recorded creating, never a profile's store, a store in use or a store changed in the last day, and leaves everything else alone. It moves at most 10 per launch into `store-holding` in its state folder, logging each one's name and size, and deletes them 7 days later. Until then, a store can be moved back by hand while Offstage is not running.

## Shortcuts

Offstage works with the Shortcuts app through links and commands. Native Shortcuts actions will come with a later, prebuilt release.

**Links**, for Shortcuts' Open URL action (or `open` in Terminal). Each one does what the matching item in Offstage's menu bar menu does:

| Link | What it does |
|---|---|
| `offstage://reveal?session=<name or id>` | Shows that session's page in a window, as choosing its row in the menu does. The value is the session's name, its full id, or the 6-character id the menu shows. A value that matches no session, or more than one, does nothing. |
| `offstage://settings` | Opens Settings. Add `?pane=general`, `profiles`, `advanced` or `about` to open a pane. |
| `offstage://pause` | Pause Agents. |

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

Links and commands aren't a lock: any app or script on your Mac can open a link or run a command, an agent's shell included. That's why no link resumes: a link can pause agents, but only Resume Agents in the menu ends a pause, so an agent can't lift it. `offstage://resume` does nothing, and Offstage's log names the app or process that opened it.

## Private WebKit API

Offstage is distributed outside the Mac App Store, so it uses private WebKit API (SPI) where the public API has no route, such as text extraction, trusted input and process control. The SPI is declared in one module (`Sources/OffstageSPI`), every call goes through guards in `Sources/SPIGuard`, and each has a public fallback or reports a missing capability. A WebKit update can still change or remove any of it.

### Frames

Reads include the content of frames from other sites, and their elements get refs: clicks, fills, key presses, waits and `sign_in` work inside them, with input that pages see as trusted. `sign_in` matches a saved login to the frame's own site, not the top page's, and refuses a login for another site. Text that must be typed key by key (a one-time code split over several boxes, or a per-key fill) goes only into the top page, not into a frame, and a field in a frame that refuses pastes gets no key-by-key retry; a one-time code for a single field in a frame goes in like any other fill. When a macOS update removes the private WebKit piece a frame needs, the tools say "cross-origin frame not reachable" and `Offstage --capabilities` lists what is missing.

## What this repository leaves out

This is a filtered export of the development repository, not its history. Planning and process documents (the roadmap, the decision log, research and evaluation notes, milestone checklists) are kept in the development repository, as are its raw evidence and prototype folders, the raw harness results and the recorded corpus. Code comments and `docs/architecture.md` state the measured facts in place instead of citing them; the harness recreates its results folder and the corpus recorder its data folder when they run.

## Third-party notices

- **Lucide** icons (`assets/menubar/`): ISC License, in `assets/menubar/LICENSE-lucide.txt` and `LICENSE-lucide-extended.txt` (Lucide Extended).
- **Playwright's injected script** (`harness/vendor/playwright/`), used only by the development harness as a reference reader: Apache License 2.0, with Playwright's `LICENSE` and `NOTICE` in that folder. Its origin and version are in its `README.md`.
- **Swift packages** from `Package.resolved`: their license texts go into the app's `Acknowledgments.txt` (`scripts/bundle.zsh`).

## License

MIT; see [`LICENSE`](LICENSE).

Offstage is an independent project. It is not affiliated with or endorsed by Anthropic.
