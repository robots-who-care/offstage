import AppKit
import CoreGraphics

/// Aborts the run when any window of this process can be seen on a display. The benchmark's
/// pages live in borderless windows parked far off every display; if one ever lands on screen
/// the user would see test content, so the run stops at once with exit status 3.
@MainActor
final class WindowGuard {
    /// How many polls found no visible window.
    private(set) var cleanPolls = 0
    private var timer: Timer?

    func start(intervalSeconds: TimeInterval = 0.25) {
        timer = Timer.scheduledTimer(withTimeInterval: intervalSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        let visible = WindowGuard.visibleOwnWindows()
        guard visible.isEmpty else {
            FileHandle.standardError.write(Data("memory-bench: a window of this process is on screen: \(visible); aborting\n".utf8))
            exit(3)
        }
        cleanPolls += 1
    }

    /// Bounds of this process's on-screen windows that intersect a display and are not transparent.
    static func visibleOwnWindows() -> [String] {
        let options: CGWindowListOption = [.optionOnScreenOnly]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        let displays = activeDisplayBounds()
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        return windows.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? Int32) == ownProcessID,
                  let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo) else { return nil }
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.01, displays.contains(where: { $0.intersects(bounds) }) else { return nil }
            return NSStringFromRect(bounds)
        }
    }

    private static func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        return displays.map { CGDisplayBounds($0) }
    }
}
