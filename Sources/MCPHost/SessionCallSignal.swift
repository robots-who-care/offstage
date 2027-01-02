import Synchronization

/// Says that a tool call of a Claude session began or ended: what the idle clock (ofs-3jg.4) pauses on while a call is in
/// flight, and restarts from when the last one ends.
///
/// One observer, set once by the host. `fire` copies it out under a short lock and calls it with no lock held, so the
/// observer may take locks of its own; it must not block.
public final class SessionCallSignal: Sendable {
    private let observer = Mutex<(@Sendable (_ claudeSessionID: String, _ began: Bool) -> Void)?>(nil)

    public init() {}

    /// Sets (or with nil clears) the observer. Replaces any earlier one.
    public func setObserver(_ observer: (@Sendable (_ claudeSessionID: String, _ began: Bool) -> Void)?) {
        self.observer.withLock { $0 = observer }
    }

    /// Tells the observer, if any, that a call of `claudeSessionID` began (true) or ended (false).
    public func fire(_ claudeSessionID: String, began: Bool) {
        let current = observer.withLock { $0 }
        current?(claudeSessionID, began)
    }
}
