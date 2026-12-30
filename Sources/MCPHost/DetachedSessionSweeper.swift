import Dispatch
import Foundation
import Synchronization

/// Ends detached sessions when their keep time runs out: a pass every minute and one whenever the keep time setting
/// changes. A pass is `SessionRegistry.sweepExpiredSessions`, so each ended session goes through `end` (its browser is
/// unloaded and its spill folder pruned), and a session the person has open in a window (`isShown`) stays until it is
/// hidden, when the next pass ends it. The log gets counts only: no session id, name, folder or profile.
public final class DetachedSessionSweeper: Sendable {
    /// How often the timer runs a pass.
    public static let interval: Duration = .seconds(60)

    private let registry: SessionRegistry
    private let isShown: @Sendable (String) -> Bool
    private let log: @Sendable (String) -> Void
    private let timer = Mutex<DispatchSourceTimer?>(nil)

    public init(registry: SessionRegistry, isShown: @escaping @Sendable (String) -> Bool = { _ in false },
                log: @escaping @Sendable (String) -> Void) {
        self.registry = registry
        self.isShown = isShown
        self.log = log
    }

    /// Starts the timer: the first pass a minute from now, since sessions detached at launch have their whole keep time.
    public func start() {
        let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        source.schedule(deadline: .now() + Self.interval.timeInterval, repeating: Self.interval.timeInterval)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            Task { await self.sweep() }
        }
        timer.withLock { current in
            current?.cancel()
            current = source
        }
        source.resume()
    }

    public func stop() {
        timer.withLock { current in
            current?.cancel()
            current = nil
        }
    }

    /// One pass, as the timer runs it.
    @discardableResult
    public func sweep() async -> SessionRegistry.ExpirySweep {
        let sweep = await registry.sweepExpiredSessions(isShown: isShown)
        record(sweep, changed: nil)
        return sweep
    }

    /// The keep time changed: detached sessions take the new time, then a pass.
    @discardableResult
    public func keepTimeChanged() async -> SessionRegistry.ExpirySweep {
        let (sweep, changed) = await registry.keepTimeChanged(isShown: isShown)
        record(sweep, changed: changed)
        return sweep
    }

    private func record(_ sweep: SessionRegistry.ExpirySweep, changed: Int?) {
        // A quiet pass says nothing: the timer runs every minute.
        guard changed != nil || !sweep.ended.isEmpty || sweep.skippedShown > 0 else { return }
        var line = "sessions: keep time pass ended \(sweep.ended.count), left \(sweep.skippedShown) shown, \(sweep.kept) still kept"
        if let changed { line += ", \(changed) end dates changed" }
        log(line)
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}
