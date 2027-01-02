import SPIGuard
import WebKit
import OffstageEngine

/// Builds the per-tab WKWebView: the session's data store, `.suspend` scheduling, its own user
/// content controller with the reader and DOM-quiet scripts in the agent's private content world and the local network rule
/// list and page guard, Safari's user agent, muted audio, no camera or microphone API, beep attribution, the native popup
/// suppression, the clipboard gate and the DOM paste gate. Hosting (hidden or live) is `TabHost`'s job.
@MainActor
enum WebViewFactory {
    /// Big enough that common layouts do not switch to their narrow form.
    static let viewportSize = CGSize(width: 1280, height: 800)

    /// The agent's private content world (ofs-vhe.2), where page scripts cannot see or tamper with
    /// Offstage's scripts. Everything Offstage runs in a page runs here, apart from the native popup
    /// guard, which keeps its own world: the reader script (in every frame from document start, see
    /// `configure`), the input actor, picker refusal, the element marker's finder, the text reader
    /// and the checks' own scripts (`WebKitEngine.evaluate(_:arguments:in:timeout:)`, `@_spi(Check)`).
    /// Configured with public macOS 27 switches:
    /// - `jsHandleCreationEnabled`: `window.webkit.createJSHandle`, for the uid join's candidates and
    ///   for frame windows (`ReaderFrames`);
    /// - `allowAccessingClosedShadowRoots`: `shadowRoot` returns closed roots, and also WebKit's
    ///   user-agent roots (mode `user-agent`), which the reader script skips;
    /// - `autofillScriptingEnabled`: the autofill capabilities (`HTMLInputElement.autofilled` and
    ///   the like) for the fill paths;
    /// - `legacyBuiltinOverridesEnabled` off (it defaults to on, as in the page world): a page
    ///   element named like a `document` member (`<form name="querySelector">`) no longer shadows
    ///   it here, so a page cannot break these scripts that way. Named access to other names
    ///   (`document.someForm`) still works.
    ///
    /// Left off: node snapshots, element user info, inspectable. A world made from a configuration
    /// has no name and cannot be looked up again, so this one is kept for the process's life.
    ///
    /// The agent's own scripts never run here: the `evaluate` tool's isolated world is `evaluateWorld`.
    static let agentWorld: WKContentWorld = {
        let configuration = WKContentWorld.Configuration()
        configuration.jsHandleCreationEnabled = true
        configuration.allowAccessingClosedShadowRoots = true
        configuration.autofillScriptingEnabled = true
        configuration.legacyBuiltinOverridesEnabled = false
        return WKContentWorld(configuration: configuration)
    }()

    /// The world of the agent's scripts (`evaluate` in `ScriptWorld.isolated`, ofs-5uz.7): a world of its own, so a
    /// script cannot read or replace what runs in `agentWorld` (the reader script, the DOM-quiet observer, the point
    /// route's guards), and page scripts cannot see it. One world for every web view, like `agentWorld`: a world's
    /// globals belong to each frame's document, so pages share nothing through it, and an unnamed world cannot be
    /// released or looked up again, so one per view would only pile up.
    ///
    /// It takes the two switches of `agentWorld` that help a script read the page (public macOS 27 API, the package's
    /// minimum, so there is nothing to guard or fall back from):
    /// - `allowAccessingClosedShadowRoots`: `shadowRoot` returns closed roots, and WebKit's user-agent roots too
    ///   (mode `user-agent`, inside `<input>` and `<details>`);
    /// - `legacyBuiltinOverridesEnabled` off: a page element named like a `document` member
    ///   (`<form name="querySelector">`) does not shadow it here, as it does in the page world.
    ///
    /// Left off: JS handles (a handle cannot come back as a JSON result), autofill scripting (only Offstage's fill
    /// paths need it), node snapshots, element user info, inspectable.
    static let evaluateWorld: WKContentWorld = {
        let configuration = WKContentWorld.Configuration()
        configuration.allowAccessingClosedShadowRoots = true
        configuration.legacyBuiltinOverridesEnabled = false
        return WKContentWorld(configuration: configuration)
    }()

    /// The configuration for one tab. Every tab gets its own, so no controller is shared.
    static func makeConfiguration(dataStore: WKWebsiteDataStore, startsMuted: Bool,
                                  applicationName: String = SafariIdentity.applicationName,
                                  features: SPIFeatures = .processWide) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configure(configuration, startsMuted: startsMuted, applicationName: applicationName, features: features)
        return configuration
    }

    /// The per-tab settings, applied to a fresh configuration and to the copy WebKit hands over
    /// for a popup. Idempotent. The data store is left alone: a popup must keep its opener's.
    private static func configure(_ configuration: WKWebViewConfiguration, startsMuted: Bool, applicationName: String,
                                  features: SPIFeatures) {
        configuration.userContentController = WKUserContentController()
        // The reader script in every frame from document start; frames it misses get it lazily
        // (`ReaderScript.call`). A popup's configuration comes through here too.
        configuration.userContentController.addUserScript(ReaderScript.userScript())
        // The DOM-quiet settle signal (ofs-vhe.14), in the same world and frames; installed lazily as well.
        configuration.userContentController.addUserScript(DOMQuietScript.userScript())
        // The page's own fetch and XMLHttpRequest calls, for network quiet (ofs-78w): Proxies in the page's world, every
        // frame, announcing each request to the DOM-quiet script's counter. After it, so its listeners are already there.
        configuration.userContentController.addUserScript(PageRequestsScript.userScript())
        // The console capture (ofs-5uz.30), in the page's own world and the main frame only, because a page's `console` is
        // not reachable from any other world.
        configuration.userContentController.addUserScript(ConsoleCapture.userScript())
        // The local network fence (ofs-1r4): no public page's load reaches an address on the person's local network, and its
        // WebRTC and WebTransport connections, which skip the rule list, are held off it in the page's own world.
        LocalNetworkRules.install(on: configuration.userContentController)
        configuration.userContentController.addUserScript(LocalNetworkPageGuard.userScript())
        configuration.preferences.inactiveSchedulingPolicy = .suspend
        // Like a real browser, refuse window.open without a user gesture (ofs-deg). A trusted click
        // from the input actor is a gesture, so the popups a person would see still open.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // No element fullscreen (ofs-5uz.15): a fullscreen window would cover the user's screen. It is WebKit's default
        // outside Safari already; set here so it stays off whatever a later default is. requestFullscreen() then rejects.
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.applicationNameForUserAgent = applicationName
        PageAudioMuting.prepare(configuration, startsMuted: startsMuted, features: features)
        // No camera or microphone API at all, in tabs and popups alike: getUserMedia asks the system
        // (a TCC prompt) before the UI delegate can deny it (docs/architecture.md, "Page policies").
        // Without the SPI, WebKit's default (off outside Safari) stands, which
        // `PagePolicyTests.noCaptureAPI` checks.
        try? SPIConfiguration.disableMediaDevices(in: configuration.preferences, features: features)
        // Reading falls back to innerText when text extraction is unavailable.
        try? SPIConfiguration.enableTextExtraction(in: configuration.preferences, features: features)
    }

    /// The DOM paste gate's status as the factory reads it before each web view: the gate installed with the engine's
    /// predicate. Tests pass their own, to leave the request switch on or to see the factory refuse.
    typealias DOMPasteGateStatus = @MainActor () -> DOMPasteGate.Status

    /// What a session adds to a configuration before its view exists: the read-only switch's layers (ofs-5uz.32,
    /// `ReadOnlyMode.prepare`), which must be in place before the first load.
    typealias Preparation = @MainActor (WKWebViewConfiguration) -> Void

    /// A windowless web view with every per-view protection applied before its first load. `features` is the SPI view its
    /// guards read (the session's engine's, `SPIFeatures`), attached to the web view.
    static func makeWebView(dataStore: WKWebsiteDataStore, startsMuted: Bool,
                            domPasteGate: DOMPasteGateStatus = { DOMPasteRefusal.ensureInstalled() },
                            features: SPIFeatures = .processWide, prepare: Preparation = { _ in }) throws(EngineError) -> WKWebView {
        let configuration = makeConfiguration(dataStore: dataStore, startsMuted: startsMuted, features: features)
        prepare(configuration)
        return try makeWebView(configuration: configuration, startsMuted: startsMuted, domPasteGate: domPasteGate, features: features)
    }

    /// The web view for a page-opened popup. `configuration` is the one WebKit passed to
    /// `createWebViewWith`: the returned view must be built from it so `window.opener` and
    /// `postMessage` work, and it carries the opener's data store. The same protections as any
    /// tab apply before the popup's first load.
    static func makePopupWebView(configuration: WKWebViewConfiguration, startsMuted: Bool,
                                 domPasteGate: DOMPasteGateStatus = { DOMPasteRefusal.ensureInstalled() },
                                 features: SPIFeatures = .processWide, prepare: Preparation = { _ in }) throws(EngineError) -> WKWebView {
        configure(configuration, startsMuted: startsMuted, applicationName: SafariIdentity.applicationName, features: features)
        // After `configure`, which gave the popup a new user content controller.
        prepare(configuration)
        return try makeWebView(configuration: configuration, startsMuted: startsMuted, domPasteGate: domPasteGate, features: features)
    }

    /// A fresh web view to take over from `old` (the hosting switch, ofs-3jg.3). It is built from a copy of `old`'s
    /// configuration, which shares the data store (so logins carry over), the process pool, the preferences object and
    /// the user content controller: the reader and DOM-quiet scripts, the popup guard and its message handler, and
    /// anything else added to the controller. Every per-view protection then applies before its first load, as for any
    /// tab. The creation-time settings that decide whether a hidden page can be suspended are put back to WebKit's and the
    /// factory's before the view exists (`inactiveSchedulingPolicy` `.suspend`; hidden-page timer throttling and
    /// visibility-based process suppression on), since a flip on a loaded page does nothing to either
    /// (the idle-transition spike). A view for live hosting gets timer throttling off instead. It carries `old`'s SPI view.
    static func makeReplacementWebView(replacing old: WKWebView, startsMuted: Bool, hosting: HostingMode,
                                       domPasteGate: DOMPasteGateStatus, prepare: Preparation = { _ in }) throws(EngineError) -> WKWebView {
        let configuration = old.configuration
        let features = SPIFeatures.of(old)
        configuration.preferences.inactiveSchedulingPolicy = .suspend
        switch hosting {
        case .hidden: try? SPIConfiguration.setHiddenPageThrottling(true, in: configuration.preferences, features: features)
        case .live: try? SPIConfiguration.setHiddenPageTimerThrottling(false, in: configuration.preferences, features: features)
        }
        prepare(configuration)
        return try makeWebView(configuration: configuration, startsMuted: startsMuted, domPasteGate: domPasteGate, features: features)
    }

    private static func makeWebView(configuration: WKWebViewConfiguration, startsMuted: Bool,
                                    domPasteGate: DOMPasteGateStatus, features: SPIFeatures) throws(EngineError) -> WKWebView {
        // No page may reach the system clipboard (ofs-vhe.32): the gate goes in before the first web view, process-wide,
        // and without it no web view is made.
        let clipboardGate = ClipboardCapture.shared.ensureInstalled()
        guard clipboardGate.isProtecting else { throw ClipboardCapture.refusal(clipboardGate) }
        // No page's clipboard read may open WebKit's native Paste menu (ofs-vhe.34): DOM paste requests are switched off
        // on these preferences before the view exists, behind the process-wide context-menu backstop. With neither layer
        // no web view is made.
        try DOMPasteRefusal.apply(domPasteGate(), to: configuration.preferences)
        // Hidden views must never beep; the call is idempotent and AppKit-wide.
        AppKitPatches.suppressAlertBeeps()
        InputActivity.install()
        // No print operation or print panel, ever (ofs-5uz.15): the backstop behind the UI delegate's print answer.
        // Public API, idempotent and process-wide.
        PrintGate.install()
        // Text typed per key must arrive as typed (ofs-vhe.11): no smart quotes, dashes, text replacement or spelling
        // correction from the Mac's settings. Idempotent and process-wide.
        TextSubstitution.disableForProcess()
        let webView = WKWebView(frame: CGRect(origin: .zero, size: viewportSize), configuration: configuration)
        // First, so every guard on the view reads the engine's SPI view from here on.
        features.attach(to: webView)
        try PageAudioMuting.apply(startsMuted, to: webView)
        BeepAttribution.track(webView)
        NativePopupSuppression.install(on: webView)
        return webView
    }
}
