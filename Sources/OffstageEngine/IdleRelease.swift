import Foundation

// Idle tier 2 and its restore (ofs-3jg.8, ofs-3jg.11; docs/architecture.md, "Idle tier 2 and restore"): the engine's half.
// Tier 2 releases a session's views so their web content processes exit, and keeps the session's store, so its logins (and
// its session-only cookies) stay; the registry keeps what each released tab needs to open again, and the session's next
// call reopens them from it.

/// One tab idle tier 2 released: what a restore needs to open it again, with the same id.
public struct ReleasedTab: Sendable, Equatable, Codable {
    public var tab: TabID
    /// Where the tab stood among the session's tabs, oldest first, when it was released; a restore puts it back there.
    public var index: Int
    public var url: URL?
    public var title: String?
    /// The engine's opaque history state for the tab (WebKit's `interactionState`: the back and forward list, with the form
    /// state each page saved); nil when the tab had no page. A restore hands it back as it is; nothing reads it.
    public var history: Data?
    /// Whether a secret ever went into a page of this tab, before an earlier release and restore too. Its history state may
    /// then hold what was typed into a text field, so it stays in memory for the restore and is never written to disk. A
    /// restore hands it back to the engine, which keeps it for the reopened tab, so the tab's next release says it again.
    public var historyHoldsSecret: Bool

    public init(tab: TabID, index: Int, url: URL?, title: String?, history: Data?, historyHoldsSecret: Bool) {
        self.tab = tab
        self.index = index
        self.url = url
        self.title = title
        self.history = history
        self.historyHoldsSecret = historyHoldsSecret
    }
}

/// A tab idle tier 2 left loaded, and why, in Offstage's words (never page text).
public struct KeptTab: Sendable, Equatable, Codable {
    public var tab: TabID
    public var reason: String

    public init(tab: TabID, reason: String) {
        self.tab = tab
        self.reason = reason
    }
}

/// What idle tier 2 did in one session: the tabs it released and the ones it left loaded.
public struct IdleRelease: Sendable, Equatable {
    public var released: [ReleasedTab]
    public var kept: [KeptTab]
    /// The web content processes that served the released pages, as far as the engine could tell (pid, 0 when unknown).
    /// WebKit ends each once its last page is released; the store and the shared network process stay.
    public var releasedProcesses: [Int]
    public var elapsedMilliseconds: Double

    public init(released: [ReleasedTab], kept: [KeptTab], releasedProcesses: [Int] = [], elapsedMilliseconds: Double) {
        self.released = released
        self.kept = kept
        self.releasedProcesses = releasedProcesses
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

/// What a restore did for one tab.
public struct RestoredTab: Sendable, Equatable, Codable {
    public enum Outcome: String, Sendable, Equatable, Codable {
        /// Opened from its history state: the same address, with back and forward and the form state pages saved.
        case history
        /// Its history state could not be used, so the tab opened at its recorded address, with no back or forward.
        case address
        /// It had no page when it was released, so it opened blank.
        case blank
        /// The tab is open again, but its page did not load (`problem` says why).
        case failed
    }

    public var tab: TabID
    public var outcome: Outcome
    /// Where the tab is now.
    public var url: URL?
    /// Why the tab came back short of its history, in Offstage's words; nil when it came back whole.
    public var problem: String?
    /// The page had committed but was still loading when the restore stopped waiting for it.
    public var isStillLoading: Bool
    /// False when the tab could not be opened again at all: the engine has no such tab.
    public var isOpen: Bool

    public init(tab: TabID, outcome: Outcome, url: URL?, problem: String? = nil, isStillLoading: Bool = false, isOpen: Bool = true) {
        self.tab = tab
        self.outcome = outcome
        self.url = url
        self.problem = problem
        self.isStillLoading = isStillLoading
        self.isOpen = isOpen
    }
}

/// What one restore did: each tab's outcome, in the order the tabs were given.
public struct TabRestore: Sendable, Equatable {
    public var tabs: [RestoredTab]
    public var elapsedMilliseconds: Double

    public init(tabs: [RestoredTab], elapsedMilliseconds: Double) {
        self.tabs = tabs
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

/// Idle tier 2 and its restore, for engines that can release a session's views and keep its store. Its own protocol, like
/// `SessionIdleHosting`: for an engine without it, tier 2 only logs.
public protocol SessionIdleUnloading: BrowserEngine {
    /// Releases every view of the session that can be released safely, so its web content process exits, and returns what
    /// a restore needs for each (`ReleasedTab`); the session and its store stay, so logins and session-only cookies
    /// survive, and its event streams go on. A released tab is not reported closed: it is gone from `tabs(in:)` until
    /// `restoreReleasedTabs` opens it again with the same id. A tab that cannot be released safely is left loaded, with the
    /// reason (`KeptTab`): a dialog or file chooser held, a fill lock, a call or navigation running, a popup or a page with
    /// popups, unsubmitted form input, a history a restore could send a form again from, a download running.
    ///
    /// `stillIdle` is asked once the session's turn comes and again right before the first view is released, with nothing
    /// awaited between that check and the release: false skips it, nothing is released, and the answer is nil. Refused
    /// (`invalidRequest`) while the person has the session revealed.
    func releaseViewsWhenIdle(_ session: SessionID, stillIdle: @escaping @Sendable () -> Bool) async throws(EngineError) -> IdleRelease?

    /// Opens the released tabs again in the session, hidden, each with its id and at its place, from its history state (the
    /// current page loads again, on the same store), and waits for their loads. A tab whose history state cannot be used
    /// opens at its address; one whose page does not load stays open and says why. A tab already open is left alone. A
    /// reopened tab keeps its `historyHoldsSecret` for the rest of its life: a later release reports it again.
    func restoreReleasedTabs(_ tabs: [ReleasedTab], in session: SessionID) async throws(EngineError) -> TabRestore
}
