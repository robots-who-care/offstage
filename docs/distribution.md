# Distribution via Homebrew

Date: 2026-12-17. Researched against Homebrew 7.0.21 on this Mac; nothing was installed or tapped. Raw findings: `research/evidence/round6-homebrew-and-offstage-name.json`. Decision context: `decisions.md` (Homebrew only, never the Mac App Store).

The formula and cask below are untested sketches.

## Recommendation: two stages

**Short version.** Homebrew 7 no longer lets you skip Gatekeeper. `--no-quarantine` was deprecated in 5.0.0 and fully removed in 6.0.14. Every cask download is now quarantined, including casks from your own tap. So before you join the paid program, an unsigned or ad-hoc cask would be blocked at first launch. A **formula that builds from source** avoids this, because nothing quarantined is ever downloaded. After you have a Developer ID, switch to a **notarized cask**.

### Stage 1 (now): source-build formula in `github.com/<you>/homebrew-offstage`

What I verified:
- Swift formulae with only the Command Line Tools are an officially documented pattern. They use `uses_from_macos "swift" => :build` and `std_swift_args`. Full Xcode is needed only if you add `depends_on xcode:`, so don't.
- A formula can put `Offstage.app` in its keg. It cannot install into `/Applications` or `~/Library`, because the sandbox blocks writes there. Homebrew never links .app bundles anywhere (`linkapps` is long gone), so the user opens it from `$(brew --prefix offstage)/Offstage.app` or symlinks it into `~/Applications`.
- homebrew/core rejects formulae whose main output is a .app. That is irrelevant for a personal tap.
- Since Homebrew 6.0, a third-party tap needs trust. Users install with `brew install <you>/offstage/offstage`, which trusts just that formula.

What I inferred (test these):
- A locally built app has no quarantine attribute, so no Gatekeeper prompt.
- The Apple Development identity can't be used inside the brew build sandbox (confirmed 2026-12-27, open item 1), so sign ad hoc. The cost is that the code hash changes on every upgrade. TCC grants, Keychain "Always Allow" entries and the Login Items approval may reset after each `brew upgrade`. Test this early.
- Build **without hardened runtime**. Then library validation doesn't apply, and the 1Password dylib `dlopen` works without any entitlement.

Sketch of `Formula/offstage.rb` (untested):

```ruby
class Offstage < Formula
  desc "Invisible browser sessions for Claude Code over MCP"
  homepage "https://github.com/<you>/offstage"
  url "https://github.com/<you>/offstage/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "<sha>"
  license "MIT"
  head "https://github.com/<you>/offstage.git", branch: "main"

  depends_on macos: :golden_gate    # macOS 27; confirmed 2026-12-17 (see open item 3)
  depends_on arch: :arm64
  depends_on "go" => :build         # only if the 1Password c-archive is built here
  uses_from_macos "swift" => :build

  def install
    system "swift", "build", *std_swift_args, "--disable-sandbox"
    app = prefix/"Offstage.app/Contents"
    (app/"MacOS").mkpath
    cp ".build/release/Offstage", app/"MacOS/Offstage"
    cp ".build/release/offstage-mcp", app/"MacOS/offstage-mcp"
    cp "Resources/Info.plist", app/"Info.plist"
    system "codesign", "--force", "--sign", "-", prefix/"Offstage.app"
    bin.write_exec_script app/"MacOS/offstage-mcp"
  end

  def caveats
    <<~EOS
      Start the app:      open "#{opt_prefix}/Offstage.app"
      Add to Claude Code: claude mcp add --scope user offstage -- #{HOMEBREW_PREFIX}/bin/offstage-mcp
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/offstage-mcp --version")
  end
end
```

Background launch has two options:
- A `service do run [opt_prefix/"Offstage.app/Contents/MacOS/Offstage"]; keep_alive true; end` block works with `brew services`. The plist points at `opt_prefix`, so it survives upgrades. Launching the Mach-O directly bypasses LaunchServices, which may matter for an LSUIElement app.
- SMAppService inside the app is the better choice. It shows up in Login Items, and it carries over unchanged to the cask in stage 2, because casks have no `service` stanza. I would use SMAppService from day one and treat `service do` as optional.

### Stage 2 (after the paid membership): notarized cask

Sign with Developer ID and `codesign -o runtime --timestamp`. Notarize and staple. Publish a .zip or .dmg on GitHub Releases. Entitlements: only `com.apple.security.cs.disable-library-validation` (for the 1Password dylib), plus `apple-events` only if the app really sends Apple Events. Don't enable App Sandbox.

Sketch of `Casks/offstage.rb`:

```ruby
cask "offstage" do
  arch arm: "arm64"
  version "0.1.0"
  sha256 "<sha>"

  url "https://github.com/<you>/offstage/releases/download/v#{version}/Offstage-#{version}.zip"
  name "Offstage"
  desc "Invisible browser sessions for Claude Code over MCP"
  homepage "https://github.com/<you>/offstage"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: ">= :golden_gate"  # macOS 27; confirmed 2026-12-17
  depends_on arch: :arm64

  app "Offstage.app"
  binary "#{appdir}/Offstage.app/Contents/MacOS/offstage-mcp"

  uninstall quit: "com.<you>.offstage"   # add launchctl: / login_item: as needed

  zap trash: [
    "~/Library/Application Support/Offstage",
    "~/Library/Caches/com.<you>.offstage",
    "~/Library/HTTPStorages/com.<you>.offstage",
    "~/Library/Preferences/com.<you>.offstage.plist",
    "~/Library/WebKit/com.<you>.offstage",
  ]

  caveats "Register with Claude Code: claude mcp add --scope user offstage -- #{HOMEBREW_PREFIX}/bin/offstage-mcp"
end
```

Notes:
- Skip Sparkle. `brew upgrade` is enough. If you add it later, set `auto_updates true`.
- A tap cask is not audited for signing unless `--signing` is passed, but quarantine still applies. Only a properly notarized build installs without a prompt.
- Official homebrew/cask is unrealistic for now. It needs 225 or more stars for a self-submission and a repo older than 30 days, and it must pass Gatekeeper.

### Notarization and private API

I found no evidence that the notary service rejects private or SPI use. Private-API checks belong to App Store review. This rests on secondary sources, because Apple's forum thread returned a 429 error. WebKit SPI is a maintenance risk across macOS releases, not a notarization or hardened-runtime risk. `disable-library-validation` is accepted by notarization.

### Claude Code integration

Register the helper at the stable path `/opt/homebrew/bin/offstage-mcp`, never at a Cellar path. In stage 1 this is a symlink into the keg. In stage 2 it is a `binary` symlink into the app. Put the exact `claude mcp add` command in `caveats`. A better option is an `offstage-mcp register` subcommand, since brew can't write to `~/.claude`.

### Open items to test before relying on this

1. RESOLVED 2026-12-27 (spike 11, `ofs-1t4.12`): it works, with two changes to the sketch above. A minimal formula built Offstage from a local tap under Homebrew 7.0.22 with the Command Line Tools only.
   - **Network:** Homebrew 7 runs a formula's `fetch` method with network access and then `install` with every network operation denied. So `fetch` runs `swift package resolve`, and `install` builds with `--disable-automatic-resolution`. The Go c-archive builds offline from vendored modules (`GOFLAGS=-mod=vendor GOPROXY=off GOTOOLCHAIN=local`).
   - **Compiler shims:** superenv's clang shim replaces the SDK sysroot SwiftPM passes, and the Objective-C target (`OffstageSPI`) failed with no diagnostic. SwiftPM, `swiftc` and cgo must run with Homebrew's shims off `PATH` and `CC`, `CXX` and the flag variables unset.
   - **Signing:** the Apple Development identity is unreachable inside the sandbox (Homebrew denies reads of `~/Library/Keychains`), so the formula signs ad hoc, as the sketch assumed. `scripts/bundle.zsh adhoc` works inside the sandbox, with `ripgrep` as a build dependency.
   - **Result:** no quarantine attribute on the keg's app. It ran all 39 features in a 3 s report run, launched through LaunchServices, registered its launch agent (macOS showed the Background Items notification), and launchd started it through the agent in 136 ms.
   - `brew test` and `brew tap-new` are developer commands that turn on Homebrew's developer mode, so the caveats must not suggest them.
2. How much TCC and Keychain state resets across ad-hoc-signed upgrades.
3. RESOLVED 2026-12-17: the macOS 27 symbol is `:golden_gate`. `MacOSVersion::RELEASES` in Homebrew/brew `Library/Homebrew/macos_version.rb` (main) maps `golden_gate: "27"` and `tahoe: "26"`, and `SYMBOLS` includes it. `cmd/update.sh` echoes `golden_gate` for macOS 27. The commit "Preliminary macOS 27 (Golden Gate) support" (2cf6d634, 2026-06-08) first appears in Homebrew 6.0.0 (2026-06-11), so the minimum Homebrew is 6.0.0. Current is 7.0.21. Use `depends_on macos: :golden_gate` and `on_golden_gate`. I did not check bottle tag names; they follow the same symbol with an `arm64_` prefix, but this is unverified. Source: https://raw.githubusercontent.com/Homebrew/brew/main/Library/Homebrew/macos_version.rb
4. RESOLVED 2026-12-17: the September 2026 cutoff is a Homebrew policy, not an Apple one. The Homebrew 5.0.0 announcement (https://brew.sh/2025/11/12/homebrew-5.0.0/) says casks without codesigning are deprecated and that "We will disable all Homebrew/homebrew-cask casks that fail Gatekeeper checks in September 2026." Acceptable Casks (https://docs.brew.sh/Acceptable-Casks) requires that Gatekeeper-assessable artefacts pass Homebrew's Gatekeeper checks. (a) A formula that builds from source is not affected: nothing quarantined is downloaded, and the policy covers casks only. (b) A cask in a personal tap is not disabled by the policy, which targets the official homebrew/homebrew-cask tap. It is still quarantined on download, since `--no-quarantine` is gone, so an unsigned or ad-hoc cask is blocked by Gatekeeper at first launch. Evidence is thin on two points: I found no post-September report on whether official-tap disabling actually ran, and the personal-tap reading is my inference from the policy wording, not an explicit statement from Homebrew.

## Publishing the source repo

github.com/robots-who-care/offstage (public, MIT) holds a filtered export of the development repository, never its history (`decisions.md`, "Source repo" and "First push of the public repos"). The first export was pushed on 2026-12-27. To sync it:

1. Commit in the development repository first: the export reads `HEAD`.
2. Clone the public repo outside the development repository; `scripts/public-export.zsh` refuses any destination inside it.
3. Run `scripts/public-export.zsh <clone>`. It replaces everything but `.git` with `HEAD`'s allowlisted files, then runs `scripts/check-public-tree.zsh`. The check fails on excluded paths, home-folder paths, email addresses, private IPv4 addresses, private literals, files over 50 MB and links that leave the tree.
4. Read the diff in the clone for what no pattern catches: numbers from the user's own data, names of installed apps or accounts, network details, undisclosed security findings.
5. Commit under the identity the user chose (bead `ofs-7cz.2`), never the local git email. Push only with the user's approval.

The allowlist is `scripts/public-export/allowlist`: a new top-level path stays private until it is listed there. Subpaths that stay private are in `scripts/public-export/exclude`. New private literals go into `scripts/public-export/private-patterns.txt`, which is tracked in the development repository and never exported.
