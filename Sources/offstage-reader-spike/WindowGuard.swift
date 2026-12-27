import CoreGraphics
import Darwin
import Foundation

/// Aborts the run the moment a window of this process is on a display. The spike's pages are
/// windowless; the user is working on this Mac while it runs.
@MainActor
enum WindowGuard {
    private static var timer: Timer?

    /// Checks now and then every 100 ms until the process exits.
    static func start() {
        check(during: "start")
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated { check(during: "poll") }
        }
    }

    /// Exits with status 3 when the window server lists a window of this process on a display.
    static func check(during step: String) {
        let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let own = list.filter {
            ($0[kCGWindowOwnerPID as String] as? Int32) == getpid()
                && ($0[kCGWindowLayer as String] as? Int ?? 0) < statusBarLevel
                && ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0.01
        }
        guard own.isEmpty else {
            FileHandle.standardError.write(Data("ABORT: \(own.count) window(s) of this process on screen during \(step)\n".utf8))
            exit(3)
        }
    }
}
