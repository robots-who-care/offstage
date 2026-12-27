import AppKit
import Synchronization

/// Counts `NSMenu` tracking starts for as long as it lives (PickerRefusalTests, PointRouteTests): a `<select>` menu
/// that reached the screen would begin tracking.
final class MenuWatch: Sendable {
    private final class Tally: Sendable {
        let value = Mutex(0)
    }

    private let tally = Tally()
    nonisolated(unsafe) private let observer: NSObjectProtocol

    init() {
        let tally = tally
        observer = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { _ in
            tally.value.withLock { $0 += 1 }
        }
    }

    var trackingStarts: Int { tally.value.withLock { $0 } }
    deinit { NotificationCenter.default.removeObserver(observer) }
}
