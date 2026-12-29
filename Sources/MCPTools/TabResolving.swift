import OffstageEngine

/// A tab and the engine session that owns it: what a tool needs to act on a caller's page.
public struct TabTarget: Sendable, Equatable {
    public var session: SessionID
    public var tab: TabID

    public init(session: SessionID, tab: TabID) {
        self.session = session
        self.tab = tab
    }
}

/// Finds the tab a call acts on. The session registry is the real implementation; it lives above
/// the tools, so tools see only this.
public protocol TabResolving: Sendable {
    /// The caller's tab: the one named by `requested` when given (it must belong to the caller),
    /// otherwise the session's current tab, opened first when the session has none.
    ///
    /// With no `requested` while the session has more than one open tab the agent opened, it throws
    /// a `TabRequiredRefusal` instead (ofs-5uz.28), before anything reaches a page. Every other
    /// failure is an `EngineError`.
    func resolveTab(for caller: CallerIdentity, requested: String?) async throws -> TabTarget
}
