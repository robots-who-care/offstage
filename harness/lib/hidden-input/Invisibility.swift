import AppKit
import CoreGraphics

/// Checks that the harness stays out of the user's way: it never becomes the
/// active app and never puts a visible window on a display.
@MainActor
final class FocusWatch {
    /// How many times this process became the active app since the watch started.
    private(set) var activationCount = 0
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.activationCount += 1 }
        }
    }

    static func frontmostProcessID() -> pid_t? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }
}

/// Windows owned by this process that the window server reports as on screen,
/// with whether each could actually be seen (non-zero alpha, on a display).
func ownOnScreenWindows() -> [[String: Any]] {
    let options: CGWindowListOption = [.optionOnScreenOnly]
    guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    let displays = activeDisplayBounds()
    let ownProcessID = ProcessInfo.processInfo.processIdentifier
    return windows.compactMap { info in
        guard (info[kCGWindowOwnerPID as String] as? Int32) == ownProcessID,
              let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsInfo) else {
            return nil
        }
        let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
        let isOnDisplay = displays.contains { $0.intersects(bounds) }
        return [
            "bounds": NSStringFromRect(bounds),
            "alpha": alpha,
            "onDisplay": isOnDisplay,
            "visibleToUser": isOnDisplay && alpha > 0.01,
        ]
    }
}

private func activeDisplayBounds() -> [CGRect] {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
    return displays.map { CGDisplayBounds($0) }
}
