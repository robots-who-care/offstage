import Foundation
import Synchronization

// WebContent crash recovery (ofs-3jg.13; docs/architecture.md, "WebContent crash recovery"): the engine's half. A page's process
// can end without Offstage's doing (a crash, or the system reclaiming its memory). The tab is marked; the next call that
// touches the session reloads it on the same store, with the same tab id, from the history state WebKit still held when the
// process ended, or else from its address.

/// How many page processes ended on their own over the app's run, for `status`. Offstage's own endings (a hard unload, tier 2 or
/// 3, a close) never count: those detach the tab's delegates first, so nothing reaches the tab.
public enum WebContentCrashTally {
    private static let count = Mutex(0)

    public static var total: Int { count.withLock { $0 } }

    public static func note() { count.withLock { $0 += 1 } }
}

/// What a crash recovery did for one tab; the outcomes are those of a restore.
public struct RecoveredTab: Sendable, Equatable {
    public var tab: TabID
    public var outcome: RestoredTab.Outcome
    /// Where the tab is now.
    public var url: URL?
    /// Why the tab came back short, in Offstage's words; nil when it came back whole.
    public var problem: String?

    public init(tab: TabID, outcome: RestoredTab.Outcome, url: URL?, problem: String? = nil) {
        self.tab = tab
        self.outcome = outcome
        self.url = url
        self.problem = problem
    }
}

/// What one recovery reloaded, in the order of the session's tabs; empty when no tab had crashed.
public struct CrashRecovery: Sendable, Equatable {
    public var tabs: [RecoveredTab]
    public var elapsedMilliseconds: Double

    public init(tabs: [RecoveredTab], elapsedMilliseconds: Double) {
        self.tabs = tabs
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

/// Crash recovery, for engines that can tell a page's process ended on its own. Its own protocol, like `SessionIdleUnloading`:
/// for an engine without it, a crashed page stays as WebKit leaves it.
public protocol SessionCrashRecovering: BrowserEngine {
    /// Reloads every tab of the session whose process ended on its own, each in its own view on the session's store, with its
    /// id and place: from the history state kept at the crash (back and forward, the current page loaded again), or at its
    /// address when WebKit does not take that state. Waits for the loads; page calls on those tabs wait for them too. Empty
    /// when no tab crashed, or when the person has the session revealed: no page is loaded in their window under them (WebKit
    /// does not reload a crashed page on its own either, so it stays blank until they reload it there or hand it back). Other
    /// sessions and their processes are untouched.
    func recoverCrashedTabs(in session: SessionID) async throws(EngineError) -> CrashRecovery
}
