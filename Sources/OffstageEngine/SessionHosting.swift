/// How a session's pages are hosted while an agent drives them: hidden while driven, live on demand.
public enum HostingMode: String, Sendable, Equatable, Codable {
    /// The default: no window, WebKit's `.suspend` scheduling policy. Spike 1 showed every
    /// input route works this way, and it costs about half of a live page.
    case hidden
    /// A borderless window far beyond every display with occlusion detection off, so the page
    /// renders and reports itself visible. For screenshots, pages that wait on rendering and sites that
    /// stall while hidden (going live on demand). Never shown to the user.
    case live
}

/// What one tab's hosting switch did (ofs-3jg.3; docs/architecture.md, "Hosting switch").
public struct HostingSwitchReport: Sendable, Equatable, Codable {
    /// How the page reached its new hosting.
    public enum Method: String, Sendable, Equatable, Codable {
        /// It was already there; nothing changed.
        case unchanged
        /// The same web view moved: into the live host window, or out of it. A once-live view moved out in place stays
        /// hidden but never reaches `suspended` (the idle-transition spike), so `willSuspend` is false then.
        case inPlace = "in-place"
        /// A fresh web view on the same store and configuration took over, with the tab's history restored.
        case replaced
    }

    public var tab: TabID
    public var from: HostingMode
    public var to: HostingMode
    public var method: Method
    /// Why a live page went hidden in place instead of being replaced, or why a page going live needed a replacement (or
    /// a second rendering probe). Offstage's words only, never page text. Nil when the default path ran at once.
    public var reason: String?
    /// For a page that went live: what it reported right after (`visible` or `hidden`), and its animation-frame rate over
    /// a short probe. Nil when the probe could not run (a held dialog pauses the page) or for a page that went hidden.
    public var visibility: String?
    public var framesPerSecond: Double?
    /// For a replacement: main-frame navigations the restore ran (1 for an ordinary page, 0 for a tab with no page).
    public var restoreNavigations: Int?
    /// For a replacement: the scroll position the page had, and whether the restored page is back at it.
    public var scrollX: Double?
    public var scrollY: Double?
    public var scrollRestored: Bool?
    /// Whether the page can now reach `suspended`: true for a hidden page in a view that was never live.
    public var willSuspend: Bool
    public var elapsedMilliseconds: Double

    public init(tab: TabID, from: HostingMode, to: HostingMode, method: Method, reason: String? = nil, visibility: String? = nil,
                framesPerSecond: Double? = nil, restoreNavigations: Int? = nil, scrollX: Double? = nil, scrollY: Double? = nil,
                scrollRestored: Bool? = nil, willSuspend: Bool, elapsedMilliseconds: Double) {
        self.tab = tab
        self.from = from
        self.to = to
        self.method = method
        self.reason = reason
        self.visibility = visibility
        self.framesPerSecond = framesPerSecond
        self.restoreNavigations = restoreNavigations
        self.scrollX = scrollX
        self.scrollY = scrollY
        self.scrollRestored = scrollRestored
        self.willSuspend = willSuspend
        self.elapsedMilliseconds = elapsedMilliseconds
    }

    private enum CodingKeys: String, CodingKey {
        case tab, from, to, method, reason, visibility, framesPerSecond, restoreNavigations, scrollX, scrollY, scrollRestored
        case willSuspend, elapsedMilliseconds
    }

    // The tab id is a plain string in JSON (the dev hook's answer and the e2e results), as tab ids are everywhere else.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tab = TabID(try container.decode(String.self, forKey: .tab))
        from = try container.decode(HostingMode.self, forKey: .from)
        to = try container.decode(HostingMode.self, forKey: .to)
        method = try container.decode(Method.self, forKey: .method)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
        visibility = try container.decodeIfPresent(String.self, forKey: .visibility)
        framesPerSecond = try container.decodeIfPresent(Double.self, forKey: .framesPerSecond)
        restoreNavigations = try container.decodeIfPresent(Int.self, forKey: .restoreNavigations)
        scrollX = try container.decodeIfPresent(Double.self, forKey: .scrollX)
        scrollY = try container.decodeIfPresent(Double.self, forKey: .scrollY)
        scrollRestored = try container.decodeIfPresent(Bool.self, forKey: .scrollRestored)
        willSuspend = try container.decode(Bool.self, forKey: .willSuspend)
        elapsedMilliseconds = try container.decode(Double.self, forKey: .elapsedMilliseconds)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tab.rawValue, forKey: .tab)
        try container.encode(from, forKey: .from)
        try container.encode(to, forKey: .to)
        try container.encode(method, forKey: .method)
        try container.encodeIfPresent(reason, forKey: .reason)
        try container.encodeIfPresent(visibility, forKey: .visibility)
        try container.encodeIfPresent(framesPerSecond, forKey: .framesPerSecond)
        try container.encodeIfPresent(restoreNavigations, forKey: .restoreNavigations)
        try container.encodeIfPresent(scrollX, forKey: .scrollX)
        try container.encodeIfPresent(scrollY, forKey: .scrollY)
        try container.encodeIfPresent(scrollRestored, forKey: .scrollRestored)
        try container.encode(willSuspend, forKey: .willSuspend)
        try container.encode(elapsedMilliseconds, forKey: .elapsedMilliseconds)
    }
}

/// Per-session and per-tab hosting. Its own protocol, like `SessionAudioControl`, so engines that host nothing are
/// unaffected. Two product triggers take a page live on their own, inside the engine, keeping their reports in
/// `SessionDiagnostics.automaticSwitches`: a screenshot whose hidden capture holds a video with no frame or a flat canvas
/// (`BrowserEngine.screenshot`, ofs-5uz.11), which goes live and back; and going live on demand (ofs-57v.15, ofs-24d),
/// where a hidden page that waits on rendering, when an action's target is missing or not ready, a wait is unmet, a settle
/// reached its cap, a screenshot is taken or a secret is filled (a read alone never), or a page on a host listed as stalling
/// while hidden goes live in place, and back to hidden in place when the tab loads a page on another host. The dev hook
/// `offstage-mcp --dev-hosting` is the only caller of this protocol in the app.
///
/// At most one page of a session is live after a switch to live: making a tab live takes every other live tab of the
/// session out of the session window first, in place and with no navigation. The one exception: a popup a live page opens
/// is hosted live with it (they share a process and an opener link), and returns to hidden with it. Every live page of a
/// session is in the session's one window, which exists only while one is (ofs-ml8.2).
public protocol SessionHostingControl: BrowserEngine {
    /// Hosts the session in `mode`. `.hidden` returns every tab to hidden, and tabs opened later open hidden. `.live` makes
    /// the session's newest tab live (the others leave the session window in place), and each tab opened later becomes the
    /// live one.
    func setHostingMode(_ mode: HostingMode, for session: SessionID) async throws(EngineError)

    /// The session's hosting mode: `.live` while one of its tabs is live or its next tab will open live, `.hidden`
    /// otherwise (and from creation).
    func hostingMode(of session: SessionID) async throws(EngineError) -> HostingMode

    /// Moves one tab to `mode`, returning what each switch did: the other live tabs of the session leaving the session
    /// window in place first (for `.live`, no navigation) or the tab's live popups with it (for `.hidden`), then this tab.
    /// Tabs opened later are hosted as before. Refused (`invalidRequest`) while a call into one of the pages whose hosting
    /// it would change runs. For `.hidden`, a hidden page whose view was live (it left the session window in place) is
    /// replaced when that is safe, and otherwise keeps its view with the reason, a running call included.
    func switchHosting(_ mode: HostingMode, ofTab tab: TabID) async throws(EngineError) -> [HostingSwitchReport]

    /// `setHostingMode(_:for:)`, returning what each tab's switch did. For `.live`, `liveTab` names the tab that becomes
    /// live (nil: the newest); `.hidden` ignores it.
    func switchHosting(_ mode: HostingMode, ofSession session: SessionID, liveTab: TabID?) async throws(EngineError) -> [HostingSwitchReport]

    /// One tab's hosting mode.
    func hostingMode(ofTab tab: TabID) async throws(EngineError) -> HostingMode

    /// Shows a live tab in its session's one window (ofs-ml8.2): the window holds every live page of the session (the live
    /// tab and its live popups) and shows one of them. No navigation. Refused for a tab hosted hidden.
    func showTab(_ tab: TabID) async throws(EngineError)
}

extension SessionHostingControl {
    public func switchHosting(_ mode: HostingMode, ofTab tab: TabID) async throws(EngineError) -> [HostingSwitchReport] {
        throw .invalidRequest("this engine switches whole sessions only")
    }

    public func switchHosting(_ mode: HostingMode, ofSession session: SessionID, liveTab: TabID?) async throws(EngineError) -> [HostingSwitchReport] {
        try await setHostingMode(mode, for: session)
        return []
    }

    public func hostingMode(ofTab tab: TabID) async throws(EngineError) -> HostingMode {
        throw .invalidRequest("this engine reports hosting per session only")
    }

    public func showTab(_ tab: TabID) async throws(EngineError) {
        throw .invalidRequest("this engine has no session windows")
    }
}
