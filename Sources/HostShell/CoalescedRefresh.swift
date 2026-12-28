import Dispatch
import Synchronization

/// Turns any number of refresh requests, from any thread, into one refresh per main-queue turn.
///
/// `request()` marks a refresh pending and, only when none was pending, enqueues one run on the
/// main queue; requests that arrive before it runs are absorbed. The run clears the mark first, so
/// a change that lands while the refresh executes schedules the next one. Nothing here activates the
/// app or touches a window: the action is the shell's `refreshStatusIcon` (ofs-ml8.1).
public final class CoalescedRefresh: Sendable {
    public typealias Schedule = @Sendable (@escaping @Sendable () -> Void) -> Void

    private let pending = Mutex(false)
    private let schedule: Schedule
    private let action: @Sendable () -> Void

    /// - Parameters:
    ///   - schedule: Enqueues a block to run later; the main queue by default. Tests pass a stand-in.
    ///   - action: The refresh, which must run on the main thread when `schedule` is the default.
    public init(
        schedule: @escaping Schedule = { DispatchQueue.main.async(execute: $0) },
        action: @escaping @Sendable () -> Void
    ) {
        self.schedule = schedule
        self.action = action
    }

    /// Asks for a refresh. Cheap and safe from any thread, with no lock held while it enqueues.
    public func request() {
        let first = pending.withLock { pending -> Bool in
            if pending { return false }
            pending = true
            return true
        }
        guard first else { return }
        schedule { [self] in
            pending.withLock { $0 = false }
            action()
        }
    }
}
