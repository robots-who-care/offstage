// swift-tools-version:6.2
//
// The Offstage product package. Build and test with the Command Line Tools only:
//
//   scripts/swiftpm.zsh build    # swift build -c release --disable-sandbox --scratch-path build/swiftpm --traits DevFixtureProvider
//   scripts/swiftpm.zsh test     # swift test, the same trait, plus a workaround for a swift-testing plugin flake
//
// The wrapper is the dev build: it enables the DevFixtureProvider trait (below). The Homebrew formula runs a plain
// `swift build` with no trait, so its app carries no fixture provider (scripts/check-no-fixture-provider.zsh).
//
// docs/architecture.md describes the targets and the module boundaries this manifest enforces.
import PackageDescription

/// Where scripts/build-opbridge.zsh writes the 1Password bridge's c-archive, libopbridge.a. Absolute, because the
/// linker flag that finds it is passed as is (unsafeFlags are allowed in a root package).
let opbridgeArchiveDirectory = Context.packageDirectory + "/build/opbridge"

let package = Package(
    name: "offstage",
    defaultLocalization: "en",
    platforms: [.macOS("27.0")],
    products: [
        .executable(name: "Offstage", targets: ["Offstage"]),
        .executable(name: "offstage-mcp", targets: ["offstage-mcp"]),
    ],
    // The dev build's switch (ofs-57v.3). With DevFixtureProvider on, the app links FixtureCredentials, the fixture
    // credential provider, and compiles the code under `#if DevFixtureProvider`. There are no default traits, so a build
    // that does not ask for it (the formula's `swift build`, any plain `swift build`) has none of it: fail safe.
    // scripts/swiftpm.zsh asks for it in every build and test run; `--enable-all-traits` would too, so the formula
    // must never pass that.
    traits: [
        .trait(name: "DevFixtureProvider",
               description: "Dev builds only: compile the fixture credential provider (harness/fixtures/creds.json) into the app."),
    ],
    dependencies: [
        // Exactly 1.0.0, as spike 5b ran it. Package.resolved
        // pins every transitive dependency.
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "1.0.0"),
        // The MCP Transport protocol is written against swift-log's Logger. Same version as the SDK's pin.
        .package(url: "https://github.com/apple/swift-log.git", from: "1.5.0"),
    ],
    targets: [
        // MARK: Executables

        /// The LSUIElement AppKit app: hosts sessions, the SPI guard and (later) the MCP servers. It links the 1Password
        /// bridge through OnePasswordCredentials (ofs-57v.2), so its process starts a Go runtime; nothing else runs at
        /// launch (no client, no SDK call). FixtureCredentials only with the DevFixtureProvider trait (ofs-57v.3).
        .executableTarget(
            name: "Offstage",
            dependencies: ["SPIGuard", "WebKitEngine", "MCPTools", "MCPHost", "History", "OffstageIdentity", "LaunchAgent", "HostShell", "OffstageEngine", "ToolSpill", "RelayWire",
                           "Credentials", "OnePasswordCredentials",
                           .target(name: "FixtureCredentials", condition: .when(traits: ["DevFixtureProvider"]))]
        ),
        /// The stdio relay Claude Code starts. Links neither WebKit nor the MCP SDK.
        .executableTarget(
            name: "offstage-mcp",
            dependencies: ["HelperRelay", "OffstageIdentity"]
        ),

        /// Runs the silence checks (beeps and page audio) against a hidden WebKitEngine session:
        /// scripts/test-silence.zsh.
        .executableTarget(
            name: "offstage-silence-check",
            dependencies: ["OffstageEngine", "WebKitEngine", "SPIGuard"]
        ),

        /// Drives hidden and live hosting against the fixture server: scripts/test-webview-factory.zsh.
        .executableTarget(
            name: "offstage-webview-check",
            dependencies: ["OffstageEngine", "WebKitEngine", "SPIGuard"]
        ),

        /// The M2 spike probe: a long-lived WebKitEngine host driven one command at a time over a
        /// unix socket (spikes 3, 7 and 10). Dev only, never bundled.
        .executableTarget(
            name: "offstage-probe",
            dependencies: ["OffstageEngine", "WebKitEngine", "SPIGuard"]
        ),

        /// Spikes 6 and 8, the reader bake-off: the vendored Playwright snapshot against WebKit's
        /// text extraction on hidden tabs (spike 6). Dev only, never bundled.
        .executableTarget(
            name: "offstage-reader-spike",
            dependencies: ["OffstageEngine", "WebKitEngine", "SPIGuard"]
        ),

        /// The ref-click oracle behind harness/refs.zsh (ofs-vhe.5): reads pages through the reader bridge in a hidden
        /// WebKitEngine session, clicks sampled refs and judges where each click landed. Dev only, never bundled.
        .executableTarget(
            name: "offstage-refs",
            dependencies: ["OffstageEngine", "WebKitEngine", "SPIGuard", "CorpusPreparation"]
        ),

        /// The reader bar, measured on the production read (ofs-vhe.6, harness/reader-bar.zsh):
        /// opens hidden tabs of the real WebKitEngine, compares the engine's snapshot read with Playwright's AI
        /// snapshot of the same document and judges the six bar items. Dev only, never bundled.
        .executableTarget(
            name: "offstage-reader-bar",
            dependencies: ["OffstageEngine", "WebKitEngine", "SPIGuard", "CorpusPreparation"]
        ),
        /// A corpus page's declared preparation steps (harness/corpus/pages.json, `prepare`: BBC's consent banner),
        /// parsed and applied from Offstage's private world after every load. Shared by the two dev-only harness drivers
        /// above (offstage-refs and offstage-reader-bar); no product depends on it, so it never reaches the bundle.
        .target(
            name: "CorpusPreparation",
            dependencies: ["WebKitEngine"]
        ),

        /// Captures each display and each Offstage window in memory while a live session shows the
        /// marker page, and fails if any capture holds the marker or an on-screen Offstage window lies
        /// on a display (an M1 exit criterion). Dev only,
        /// never bundled.
        .executableTarget(
            name: "offstage-capture-check",
            dependencies: ["OffstageIdentity"],
            linkerSettings: [.linkedFramework("ScreenCaptureKit")]
        ),

        // MARK: Private API

        /// Vendored private WebKit and AppKit declarations. Only SPIGuard may depend on it.
        .target(
            name: "OffstageSPI",
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("WebKit")]
        ),
        /// The guarded wrappers, the symbol table generated from the header, and the launch probe.
        .target(
            name: "SPIGuard",
            dependencies: ["OffstageSPI", "SPIHeaderScanner"],
            plugins: ["SPISymbolTablePlugin"]
        ),
        /// Reads the SPI header's declarations. Used by the generator and by the tests.
        .target(name: "SPIHeaderScanner"),
        .executableTarget(
            name: "spi-symbol-table",
            dependencies: ["SPIHeaderScanner"]
        ),
        .plugin(
            name: "SPISymbolTablePlugin",
            capability: .buildTool(),
            dependencies: ["spi-symbol-table"]
        ),

        // MARK: 1Password bridge (ofs-57v.1)

        /// The C API of the Go bridge over the 1Password SDK (`include/opbridge.h`) and the link to its c-archive,
        /// which scripts/build-opbridge.zsh builds offline into build/opbridge (scripts/swiftpm.zsh runs it first).
        /// Only what depends on this target links the archive, and with it a Go runtime: the app (through
        /// OnePasswordCredentials, ofs-57v.2), never offstage-mcp (scripts/check-boundaries.zsh). The SDK's WebAssembly
        /// core runs on wazero's interpreter, patched in by scripts/build-opbridge.zsh, because the compiler's code is
        /// killed under the app's hardened runtime (ofs-1t4.25; scripts/check-opbridge-hardened.zsh).
        .target(
            name: "COnePasswordBridge",
            linkerSettings: [
                .unsafeFlags(["-L", opbridgeArchiveDirectory]),
                .linkedLibrary("opbridge"),
                // What the Go runtime and standard library link on macOS (as spike 4 linked its archive).
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Security"),
                .linkedLibrary("resolv"),
            ]
        ),
        /// The Swift side of the bridge: build information, the WebAssembly self-test, and the SDK client and item
        /// calls, typed (`package` access, imported only by OnePasswordCredentials). The one module that imports
        /// COnePasswordBridge (scripts/check-boundaries.zsh); `go/` is the bridge's Go module.
        .target(
            name: "OnePasswordBridge",
            dependencies: ["COnePasswordBridge"],
            exclude: ["go"]
        ),

        // MARK: Credentials (ofs-57v.2)

        /// The credential-provider interface the tools and the fill lock talk to: candidates for an origin, a secret for
        /// a fill bound to a frame's origin, a one-time code, the approval state; `SecretValue` (redacted), the origin
        /// matcher (registrable domains under the public suffix list, ofs-57v.4), the screen-lock check and
        /// `credentials.json`. Names no password manager. `PublicSuffixData/` (the pinned list, its pin and its MPL-2.0
        /// license) is compiled in by PublicSuffixListPlugin rather than built as sources.
        .target(
            name: "Credentials",
            exclude: ["PublicSuffixData"],
            plugins: ["PublicSuffixListPlugin"]
        ),
        /// Compiles the pinned public suffix list into a Swift string constant. Used by PublicSuffixListPlugin.
        .executableTarget(name: "public-suffix-compile"),
        .plugin(
            name: "PublicSuffixListPlugin",
            capability: .buildTool(),
            dependencies: ["public-suffix-compile"]
        ),
        /// The 1Password provider over the bridge: one lazily created DesktopAuth client per app process, deadlines with
        /// a watchdog, the lock check and re-approval. The only module besides the bridge that names 1Password.
        .target(
            name: "OnePasswordCredentials",
            dependencies: ["Credentials", "OnePasswordBridge"]
        ),
        /// The fixture provider (ofs-57v.3): deterministic test items from harness/fixtures/creds.json, loopback pages
        /// only, RFC 6238 codes from the injected clock. Linked into the app only with the DevFixtureProvider trait, so
        /// the formula's app never carries it; a plain `swift build` still compiles this module (it builds every target)
        /// but links it into nothing.
        .target(
            name: "FixtureCredentials",
            dependencies: ["Credentials"]
        ),

        // MARK: Engine seam

        /// The engine protocol and its value types. Imports neither WebKit nor the SPI. Credentials for sign_in's engine
        /// calls (ofs-57v.8): the provider interface and its value types, never a provider.
        .target(name: "OffstageEngine", dependencies: ["Credentials"]),
        /// The only engine: WKWebView behind the protocol. `Reader/offstage-reader.js`, the reader
        /// script, `Settle/offstage-dom-quiet.js`, the DOM-quiet script, `Reader/offstage-script-input.js`,
        /// the script input route's dispatcher, `Reader/offstage-text-entry.js`, text entry's private-world half,
        /// `Reader/offstage-dom-reader.js`, the DOM reader fallback (ofs-xqd.23), and `Reader/offstage-markdown.js`, the
        /// read tool's markdown converter (ofs-5uz.5), and `Passkeys/offstage-passkey-page.js` and `offstage-passkey-world.js`,
        /// the passkey shim's two halves (ofs-0y0.18), are compiled in by ReaderScriptPlugin rather than built as sources.
        /// Credentials for the provider-resolved secret fill (ofs-57v.5), which binds the provider's answer to the target
        /// frame's origin: the interface only, no provider.
        .target(
            name: "WebKitEngine",
            dependencies: ["OffstageEngine", "SPIGuard", "Credentials"],
            exclude: ["Reader/offstage-reader.js", "Settle/offstage-dom-quiet.js", "Reader/offstage-script-input.js", "Reader/offstage-text-entry.js",
                      "Reader/offstage-dom-reader.js", "Reader/offstage-markdown.js",
                      "Passkeys/offstage-passkey-page.js", "Passkeys/offstage-passkey-world.js"],
            plugins: ["ReaderScriptPlugin"]
        ),
        /// Writes a JavaScript file into a Swift string constant. Used by ReaderScriptPlugin.
        .executableTarget(name: "script-embed"),
        .plugin(
            name: "ReaderScriptPlugin",
            capability: .buildTool(),
            dependencies: ["script-embed"]
        ),

        // MARK: Layers above the seam (never import WebKit)

        /// Credentials for sign_in (ofs-57v.8): the tool asks the app's provider for candidates; it names no provider.
        .target(
            name: "MCPTools",
            dependencies: ["OffstageEngine", "Credentials", .product(name: "MCP", package: "swift-sdk")]
        ),
        /// The history store (ofs-5mq.6): history.sqlite over the system SQLite (the SDK's SQLite3 module, no package).
        .target(
            name: "History",
            dependencies: ["OffstageEngine"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),

        // MARK: MCP plumbing between the helper and the app

        /// The helper-to-app wire format: hello, data and command messages as XPC dictionaries.
        .target(name: "RelayWire"),
        /// The relay logic behind `offstage-mcp`. No MCP SDK and no WebKit.
        .target(
            name: "HelperRelay",
            dependencies: ["OffstageIdentity", "RelayWire"]
        ),
        /// The app's listener, one swift-sdk Server per helper connection, and the attachment ledger.
        .target(
            name: "MCPHost",
            dependencies: [
                "MCPTools", "OffstageEngine", "OffstageIdentity", "RelayWire",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),

        // MARK: Shared

        /// Bundle id, helper identifier, Mach service name and the XPC peer requirement.
        .target(name: "OffstageIdentity"),

        /// Registers the launch agent with SMAppService and checks that launchd can start the app.
        .target(
            name: "LaunchAgent",
            dependencies: ["OffstageIdentity"],
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),

        /// The menubar shell: the private state folder, loggers, status item and invisibility counters. Credentials gives
        /// the session window's origin field the public suffix list (ofs-0rs).
        .target(
            name: "HostShell",
            dependencies: ["OffstageIdentity", "SPIGuard", "Credentials"],
            resources: [.process("Resources")]
        ),

        /// Keeps spilled tool output under the state folder (the response contract's 8,000-character rule).
        .target(
            name: "ToolSpill",
            dependencies: ["HostShell", "MCPTools"]
        ),

        // MARK: Tests (swift-testing; XCTest is not in the Command Line Tools)

        .testTarget(
            name: "SPIGuardTests",
            dependencies: ["SPIGuard", "SPIHeaderScanner", "Offstage"]
        ),
        .testTarget(
            name: "EngineSeamTests",
            dependencies: ["OffstageEngine", "MCPTools", "History"]
        ),
        // MCPTools for the redaction every reply goes through, which the app gives the history store.
        .testTarget(
            name: "HistoryTests",
            dependencies: ["History", "OffstageEngine", "MCPTools"]
        ),
        .testTarget(
            name: "ToolSpillTests",
            dependencies: ["ToolSpill", "MCPTools", "OffstageEngine", "HostShell", .product(name: "MCP", package: "swift-sdk")]
        ),
        // MCPHost and RelayWire for the session registry over the real engine (TabRequiredPageTests, ofs-5uz.28).
        // Credentials and FixtureCredentials for the provider-resolved secret fill on fixture pages (SecretFillTests,
        // ofs-57v.5): the fixture provider reads harness/fixtures/creds.json and contacts nothing.
        .testTarget(
            name: "WebKitEngineTests",
            dependencies: ["WebKitEngine", "OffstageEngine", "SPIGuard", "offstage-webview-check", "MCPTools", "MCPHost", "RelayWire",
                           "Credentials", "FixtureCredentials", .product(name: "MCP", package: "swift-sdk")]
        ),
        // Its own target, so its own process: WebKitEngineTests' suites stub the SPI registry and count timer leases
        // while others run (Tests/RefOracleTests/RefOracleTests.swift).
        .testTarget(
            name: "RefOracleTests",
            dependencies: ["offstage-refs", "CorpusPreparation", "WebKitEngine", "OffstageEngine", "SPIGuard"]
        ),
        // Its own target, so its own process: the clipboard tests' safety net replaces NSPasteboard's write methods before
        // the product's clipboard gate and before any web view, their menu net replaces NSMenu's pop-up entry points before
        // the product's DOM paste gate, and no other suite's pages share the capture (Tests/ClipboardTests/ClipboardTests.swift,
        // ofs-vhe.32; DOMPasteTests.swift, ofs-vhe.34).
        .testTarget(
            name: "ClipboardTests",
            dependencies: ["WebKitEngine", "OffstageEngine", "SPIGuard", "MCPTools", .product(name: "MCP", package: "swift-sdk")]
        ),
        // The reader bar driver (offstage-reader-bar, harness/reader-bar.zsh): items 3-5 on reachable lines, the previous
        // run's numbers and BBC's declared step (pure logic), and the census's shadow-aware hit test in hidden product
        // views (scripts only: no hover, click or key). `Fixtures/` holds a recorded run's fields, read from the repository
        // by path, not as a resource.
        .testTarget(
            name: "ReaderBarTests",
            dependencies: ["offstage-reader-bar", "CorpusPreparation", "WebKitEngine", "OffstageEngine", "SPIGuard"],
            exclude: ["Fixtures"]
        ),
        .testTarget(
            name: "LaunchAgentTests",
            dependencies: ["LaunchAgent"]
        ),
        .testTarget(
            name: "HostShellTests",
            dependencies: ["HostShell", "SPIGuard"]
        ),
        .testTarget(
            name: "HelperRelayTests",
            dependencies: ["HelperRelay", "RelayWire"]
        ),
        // ToolSpill and HostShell for a session's spill folder over the real store and pruner in a scratch state folder
        // (SpillLifecycleTests, ofs-3jg.22).
        // Credentials for the sign_in tool over a stand-in provider (SignInToolTests, ofs-57v.8).
        .testTarget(
            name: "MCPHostTests",
            dependencies: ["MCPHost", "MCPTools", "OffstageEngine", "OffstageIdentity", "RelayWire", "ToolSpill", "HostShell",
                           "Credentials", .product(name: "MCP", package: "swift-sdk")]
        ),
        .testTarget(
            name: "OffstageAppTests",
            dependencies: ["Offstage"]
        ),
        .testTarget(
            name: "OffstageProbeTests",
            dependencies: ["offstage-probe"]
        ),
        .testTarget(
            name: "OffstageIdentityTests",
            dependencies: ["OffstageIdentity"]
        ),
        .testTarget(
            name: "OffstageCaptureCheckTests",
            dependencies: ["offstage-capture-check"]
        ),
        // Links the bridge's c-archive, so its process (each test target runs in its own) starts a Go runtime.
        .testTarget(
            name: "OnePasswordBridgeTests",
            dependencies: ["OnePasswordBridge", "COnePasswordBridge"]
        ),
        .testTarget(
            name: "CredentialsTests",
            dependencies: ["Credentials"]
        ),
        // The provider against a stand-in bridge only: nothing here creates an SDK client or contacts 1Password. It links
        // the archive (through OnePasswordBridge), so its process starts a Go runtime too.
        .testTarget(
            name: "OnePasswordCredentialsTests",
            dependencies: ["OnePasswordCredentials", "Credentials", "OnePasswordBridge"]
        ),
        // The fixture provider against temporary fixture files and the checkout's creds.json, with a fixed clock. Links
        // no bridge and contacts nothing.
        .testTarget(
            name: "FixtureCredentialsTests",
            dependencies: ["FixtureCredentials", "Credentials"]
        ),
    ]
)
