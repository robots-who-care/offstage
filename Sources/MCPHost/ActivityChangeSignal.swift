import Synchronization

/// Says that what the menubar shows about the sessions may have changed: a call started, ended
/// or changed phase, a helper attached or detached, or a session ended.
///
/// The app sets one handler. `fire()` copies the handler out under a short lock and calls it with
/// no lock held, so a handler may call back into the registry. The handler must be cheap and must
/// not block; the app's only enqueues a coalesced refresh on the main queue (ofs-ml8.1).
public final class ActivityChangeSignal: Sendable {
    private let handler = Mutex<(@Sendable () -> Void)?>(nil)

    public init() {}

    /// Sets (or with nil clears) the handler. Replaces any earlier one.
    public func setHandler(_ handler: (@Sendable () -> Void)?) {
        self.handler.withLock { $0 = handler }
    }

    /// Calls the handler, if any, outside every lock of the caller's own: call it after `withLock` returns.
    public func fire() {
        let current = handler.withLock { $0 }
        current?()
    }
}
