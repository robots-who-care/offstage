import AppKit
import OffstageEngine
import SPIGuard
import WebKit
@_spi(Check) import WebKitEngine

/// Main-frame navigations the engine reported for a session's tab.
struct NavigationCounters {
    var committed = 0
    var finished = 0
    var failed = 0
    var redirects = 0

    mutating func record(_ event: EngineEvent) {
        switch event {
        case .navigationCommitted: committed += 1
        case .navigationFinished: finished += 1
        case .navigationFailed: failed += 1
        case .redirected: redirects += 1
        default: break
        }
    }

    var json: [String: Any] {
        ["committed": committed, "finished": finished, "failed": failed, "redirects": redirects]
    }
}

/// One probe session: its own `WebKitEngine` (so tier 3 can drop the engine and, with it, the
/// last reference to the store object), one engine session and one tab, hosted per its config.
@MainActor
final class ProbeSession {
    let name: String
    let config: HostingConfig
    let store: StoreSlot
    private(set) var engine: WebKitEngine
    private(set) var sessionID: SessionID
    private(set) var tabID: TabID
    private(set) var placement = Placement.windowless
    private(set) var counters = NavigationCounters()
    /// Counts tabs opened in this session; tiers 2 and 3 replace the tab.
    private(set) var tabGeneration = 0
    /// The store object, held weakly so tier 3 can watch it go away.
    private(set) weak var dataStore: WKWebsiteDataStore?
    let parking = WindowParking()
    private var eventTask: Task<Void, Never>?

    private init(name: String, config: HostingConfig, store: StoreSlot, engine: WebKitEngine, sessionID: SessionID) {
        self.name = name
        self.config = config
        self.store = store
        self.engine = engine
        self.sessionID = sessionID
        tabID = TabID("none")
    }

    /// A session with one tab, hosted per `config` before the tab loads anything.
    static func open(name: String, config: HostingConfig, store: StoreSlot) async throws -> ProbeSession {
        let engine = WebKitEngine()
        let sessionID = try await engine.createSession(SessionOptions(storage: store.storage))
        let session = ProbeSession(name: name, config: config, store: store, engine: engine, sessionID: sessionID)
        try await session.openTab()
        return session
    }

    /// The tab's web view, from the engine.
    var webView: WKWebView {
        get throws(EngineError) { try engine.webView(of: tabID) }
    }

    // MARK: Tabs and configuration

    /// Opens the session's tab and applies the configuration before its first load.
    func openTab() async throws {
        tabID = try await engine.openTab(in: sessionID)
        tabGeneration += 1
        let webView = try self.webView
        dataStore = webView.configuration.websiteDataStore
        switch config {
        case .windowless:
            placement = .windowless
        case .offscreen:
            parking.park(webView, occlusionDetection: true)
            placement = .offscreen
        case .live:
            // Timer throttling applies at once on a created view (the idle-transition spike);
            // process suppression is a creation-time setting there, so it may not.
            try SPIConfiguration.setHiddenPageThrottling(false, in: webView.configuration.preferences)
            try await engine.setHostingMode(.live, for: sessionID)
            placement = .engineLive
        }
        await observeEvents()
    }

    // MARK: Placement

    /// Moves the page between no window, the parked window and the display. `occlusionDetection`
    /// applies when a new parked window is made.
    func move(to target: Placement, occlusionDetection: Bool) throws {
        guard placement != .engineLive else {
            throw ProbeError.refused("config c pages are hosted by the engine; reveal works on configs a and b")
        }
        let webView = try self.webView
        switch target {
        case .windowless: parking.unpark(webView)
        case .offscreen: parking.park(webView, occlusionDetection: occlusionDetection)
        case .visible:
            let previous = placement
            placement = .visible  // first, so the window watchdog allows it the moment it lands
            do {
                try parking.show(webView, title: "Offstage probe: \(name) (revealed for the M2 sitting)")
            } catch {
                placement = previous
                throw error
            }
        case .engineLive: throw ProbeError.invalid("engine-live is not a reveal target")
        }
        placement = target
    }

    /// Re-applies the reveal state after a main-frame load: the popup guard is per document.
    func afterMainFrameLoad() {
        guard placement == .visible, let webView = try? self.webView else { return }
        NativePopupSuppression.setRevealed(true, for: webView)
    }

    // MARK: Unload tiers

    /// Tier 2: closes the tab (its view and page state) and keeps the store. With
    /// `.terminateProcesses` the engine also kills the page's process and, as nothing else in
    /// this session's engine is loaded, the network process.
    func releasePages(depth: UnloadDepth) async throws {
        if let webView = try? self.webView { parking.unpark(webView) }
        placement = .windowless
        eventTask?.cancel()
        try await engine.unload(sessionID, depth: depth)
    }

    /// Tier 3: releases the pages, then drops this session's engine so the store object can go,
    /// and opens a new engine session on the same store. `carrying` cookies are imported into
    /// the new session first (the export the product plans before a tier-3 release).
    func releaseStore(depth: UnloadDepth, carrying cookies: [CookieRecord]) async throws -> [String: Any] {
        try await releasePages(depth: depth)
        engine = WebKitEngine()
        let started = ContinuousClock.now
        while dataStore != nil, started.duration(to: .now) < .seconds(10) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let released = dataStore == nil
        let waited = started.duration(to: .now).milliseconds
        sessionID = try await engine.createSession(SessionOptions(storage: store.storage))
        if !cookies.isEmpty {
            try await engine.importState(SessionState(cookies: cookies, tabURLs: []), into: sessionID, timeout: .seconds(10))
        }
        try await openTab()
        return ["storeObjectReleased": released, "releaseWaitMs": waited, "carriedCookies": cookies.count]
    }

    /// Writes the store's cookies to disk through the guarded SPI (ofs-1t4.22) and returns the
    /// milliseconds it took.
    func flushCookies(timeout: Duration) async throws -> Double {
        let dataStore = try webView.configuration.websiteDataStore
        let started = ContinuousClock.now
        try await SPIConfiguration.flushCookiesToDisk(of: dataStore, timeout: timeout)
        return started.duration(to: .now).milliseconds
    }

    /// Ends the session for good.
    func close() async {
        try? await releasePages(depth: .releasePages)
    }

    // MARK: Events

    private func observeEvents() async {
        eventTask?.cancel()
        guard let stream = try? await engine.events(for: sessionID) else { return }
        eventTask = Task { [weak self] in
            for await event in stream { self?.counters.record(event) }
        }
    }
}
