/// Idle tier 1 (ofs-3jg.5; docs/architecture.md, "Idle timer and tier 1"): the engine's half. Its own protocol, like
/// `SessionHostingControl`, so engines that host nothing are unaffected; an engine that hosts per session without it gets
/// tier 1 through its session-level switch to hidden.
public protocol SessionIdleHosting: SessionHostingControl {
    /// Returns the session's pages to hidden hosting because the session was idle for `idleFor`: the session-level switch to
    /// hidden, so every page that is live, or whose view was live, gets a hidden view when that is safe and its process can
    /// suspend; a page the switch cannot move safely stays as the switch decides, with the reason. A page hidden in a view
    /// that was never live is left alone, with no report. Each report that changed something is kept among the session's
    /// automatic switches, its reason starting with the idle cause, and each replaced page tells the tab's next reply that
    /// it was loaded again (`PageNotice.pageReloaded`, `.idleTierOne`).
    ///
    /// `stillIdle` is asked once the switch's turn comes (after any switch already running) and before any page is touched:
    /// false (a call began on the session, or the person acted on it, since the tier was reached) skips the switch, and the
    /// answer is nil. Refused as the session-level switch is (the person has the session revealed, a live page has a call
    /// running).
    func returnToHiddenWhenIdle(_ session: SessionID, idleFor: Duration,
                                stillIdle: @escaping @Sendable () -> Bool) async throws(EngineError) -> [HostingSwitchReport]?
}
