import Foundation
import OffstageEngine

/// What the `close` tool asks of the session registry (ofs-3jg.12): release every page of the caller's session, keep the
/// session's profile and its logins, and forget what belongs to the browser that ended.
public protocol SessionClosing: Sendable {
    /// Ends the caller's browser session: its pages close and their WebContent processes exit (a hard unload), its spill
    /// folder is pruned and its idle tier 2 record goes. The Claude session stays attached, on the same profile, so its next
    /// call that needs a page builds a new browser session on the profile's store.
    ///
    /// Nothing is closed while another call of the session is running: the implementation checks right before it drops the
    /// browser, with nothing waited on between the check and the drop, so a call already running is never cut short and one
    /// that begins later finds the browser closed and opens a new one. Throws an `EngineError` when the caller has no
    /// session.
    func closeSession(for caller: CallerIdentity) async throws(EngineError) -> SessionCloseOutcome
}

/// What `SessionClosing.closeSession` came to.
public enum SessionCloseOutcome: Sendable, Equatable {
    /// The browser session was closed.
    case closed(SessionCloseResult)
    /// Nothing was closed: this many other calls of the session were still running.
    case refused(runningCalls: Int)
}

/// What `SessionClosing.closeSession` released, for the tool's reply.
public struct SessionCloseResult: Sendable, Equatable {
    /// The tabs the session had open, those idle tier 2 had already released included (their records went too).
    public var tabs: Int
    /// How many of `tabs` idle tier 2 had already released: their processes had ended before the close.
    public var idleUnloadedTabs: Int
    /// Whether the session's cookies stay on disk in its profile's store; false for a session that keeps no saved logins,
    /// whose cookies went with its pages.
    public var keptLogins: Bool
    /// Whether the session had a browser session at all.
    public var hadBrowser: Bool

    public init(tabs: Int, idleUnloadedTabs: Int = 0, keptLogins: Bool, hadBrowser: Bool = true) {
        self.tabs = tabs
        self.idleUnloadedTabs = idleUnloadedTabs
        self.keptLogins = keptLogins
        self.hadBrowser = hadBrowser
    }
}
