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

// Idle tier 3 (ofs-3jg.10; docs/architecture.md, "Idle tier 3, Unload Now and the relaunch restore"): the engine's half. The
// session's pages go as at tier 2 if still loaded, its cookies are written, and the engine lets go of the session and of its
// data store object, so the store's network session ends once nothing else holds it. Persistent cookies and site storage stay
// on disk for a new store object; session-only cookies go with the old one, as after a browser restart.

/// What became of the shared network process at a store release.
public enum NetworkProcessOutcome: String, Sendable, Equatable, Codable {
    /// No session of any engine in the process had a page loaded or released tabs waiting, so it was ended (a hard unload).
    case ended
    /// Another session has a page loaded, or released tabs whose store holds session-only cookies in it, so it keeps running.
    case keptForOtherSessions = "kept_for_other_sessions"
    /// Nothing else needs it, but the engine cannot end it (the private call is missing); it ends once the last store object
    /// of the process is gone.
    case leftToWebKit = "left_to_webkit"
}

/// What one store release did (`SessionStoreReleasing.releaseStoreWhenIdle`).
public struct StoreRelease: Sendable, Equatable {
    /// The tabs this pass released first, as tier 2 releases them (the ones tier 2 had left loaded, or all of them when the
    /// session went straight from loaded to tier 3).
    public var released: [ReleasedTab]
    /// Tabs that had to stay loaded, with why: while one does, the store stays too.
    public var kept: [KeptTab]
    /// Whether the engine let go of the session and its store object. False when a tab stayed loaded, or the session stopped
    /// being idle after its pages were released (`problem` says which).
    public var storeReleased: Bool
    /// True when another session of the engine uses the same store object (a profile's store shared by two sessions), which
    /// therefore stays open for it; the released session lets go of it all the same.
    public var storeShared: Bool
    /// What became of the network process; nil when the store was not released.
    public var networkProcess: NetworkProcessOutcome?
    public var elapsedMilliseconds: Double
    /// Why the store stayed, in Offstage's words; nil when it was released.
    public var problem: String?

    public init(released: [ReleasedTab], kept: [KeptTab], storeReleased: Bool, storeShared: Bool = false,
                networkProcess: NetworkProcessOutcome? = nil, elapsedMilliseconds: Double, problem: String? = nil) {
        self.released = released
        self.kept = kept
        self.storeReleased = storeReleased
        self.storeShared = storeShared
        self.networkProcess = networkProcess
        self.elapsedMilliseconds = elapsedMilliseconds
        self.problem = problem
    }
}

/// Idle tier 3 and Unload Now, for engines that can let go of a session's store. Its own protocol, like
/// `SessionIdleUnloading`: for an engine without it, tier 3 only logs.
public protocol SessionStoreReleasing: SessionIdleUnloading {
    /// Releases the session's pages as `releaseViewsWhenIdle` does if any are still loaded, writes its persistent cookies, then
    /// forgets the session and lets go of its data store object: no cookie is exported or imported, so what comes back is what
    /// the store keeps on disk. A store object another session of the engine uses stays open for it. With no session of any
    /// engine in the process loaded (no page, no released tabs), the shared network process is ended where the engine can end
    /// it. The session id is unknown afterward; a later call makes a new session on the same storage and reopens the released
    /// tabs in it with `restoreReleasedTabs`.
    ///
    /// `stillIdle` is asked as `releaseViewsWhenIdle` asks it, and once more right before the store goes, with nothing awaited
    /// between that check and the release: false before any page was released answers nil; false after the pages went keeps
    /// the store (`storeReleased` false). A tab that must stay loaded keeps the store too. Refused (`invalidRequest`) while
    /// the person has the session revealed.
    func releaseStoreWhenIdle(_ session: SessionID, stillIdle: @escaping @Sendable () -> Bool) async throws(EngineError) -> StoreRelease?
}
