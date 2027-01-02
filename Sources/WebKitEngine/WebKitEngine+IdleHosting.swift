import OffstageEngine

// Idle tier 1 (ofs-3jg.5): the session-level switch to hidden, recorded as an automatic switch
// (`WebKitSession.returnToHiddenWhenIdle`, in HostingSwitch.swift).
extension WebKitEngine: SessionIdleHosting {
    public func returnToHiddenWhenIdle(_ session: SessionID, idleFor: Duration,
                                       stillIdle: @escaping @Sendable () -> Bool) async throws(EngineError) -> [HostingSwitchReport]? {
        try await self.session(session).returnToHiddenWhenIdle(idleFor: idleFor, stillIdle: stillIdle)
    }
}
