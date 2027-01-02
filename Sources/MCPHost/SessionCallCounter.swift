import Foundation
import Synchronization

/// The calls of each Claude session that are running now, as the host counts them (`ConnectionServerFactory`): from the
/// moment a call arrives until its reply is made, so a steps call counts for its whole run, between its steps too, and a
/// reply's spill file is written before its call stops counting. `close` calls are not counted, so two closes at once both
/// go on. The `close` tool's registry half reads it (`SessionRegistry.closeSession`) so it never cuts a running call short.
final class SessionCallCounter: Sendable {
    private let counts = Mutex<[String: Int]>([:])

    init() {}

    /// Counts a call of `claudeSessionID` from now until the returned function is called.
    func began(_ claudeSessionID: String) -> @Sendable () -> Void {
        counts.withLock { $0[claudeSessionID, default: 0] += 1 }
        return { [self] in
            counts.withLock { counts in
                let left = (counts[claudeSessionID] ?? 1) - 1
                counts[claudeSessionID] = left > 0 ? left : nil
            }
        }
    }

    /// How many calls of the session are running.
    func running(in claudeSessionID: String) -> Int {
        counts.withLock { $0[claudeSessionID] ?? 0 }
    }
}
