import AppKit
import CoreGraphics
import Foundation
import WebKit

/// Keeps the run invisible and bounded (offstage-refs' RunGuard): every 100 ms it asks the window server for this
/// process's windows on screen and stops the run with status 3 on the first one; it counts activations, stops when the
/// process that started it is gone, and stops with status 2 when one page passes its deadline (a script that never
/// answers would otherwise hold the run).
@MainActor
enum BarGuard {
    private static var timer: Timer?
    private static var observer: NSObjectProtocol?
    private static var parent: pid_t = 0
    private(set) static var activations = 0
    static var deadline: ContinuousClock.Instant?

    static func start() {
        parent = getppid()
        check(during: "start")
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                check(during: "poll")
                if parent > 1, getppid() != parent {
                    FileHandle.standardError.write(Data("offstage-reader-bar: the process that started this run is gone; stopping\n".utf8))
                    exit(2)
                }
                if let deadline, ContinuousClock.now > deadline {
                    FileHandle.standardError.write(Data("offstage-reader-bar: a page ran past its 40-minute deadline; stopping\n".utf8))
                    exit(2)
                }
            }
        }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                          queue: .main) { _ in
            MainActor.assumeIsolated { activations += 1 }
        }
    }

    /// Exits with status 3 when the window server lists a window of this process on screen.
    static func check(during step: String) {
        let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let windows = listed.filter { window in
            (window[kCGWindowOwnerPID as String] as? Int32) == getpid()
                && (window[kCGWindowLayer as String] as? Int ?? 0) < statusBarLevel
                && (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.01
        }
        guard windows.isEmpty else {
            FileHandle.standardError.write(Data("offstage-reader-bar: ABORT: \(windows.count) window(s) of this process on screen during \(step)\n".utf8))
            exit(3)
        }
    }
}

/// Every load stays on loopback: block everything, then allow loopback hosts, `*.localhost` (the corpus replay's
/// virtual hosts), data, blob and about URLs (offstage-refs' LoopbackFence, the reader tests' rules).
@MainActor
enum BarFence {
    private static let rules = #"""
    [
      {"trigger": {"url-filter": ".*"}, "action": {"type": "block"}},
      {"trigger": {"url-filter": "^https?://[^/]*\\.localhost[:/]"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^https?://localhost[:/]"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^https?://127\\.0\\.0\\.1[:/]"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^https?://\\[::1\\][:/]"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^data:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^blob:"}, "action": {"type": "ignore-previous-rules"}},
      {"trigger": {"url-filter": "^about:"}, "action": {"type": "ignore-previous-rules"}}
    ]
    """#
    private static var compiled: WKContentRuleList?

    static func ruleList() async throws -> WKContentRuleList {
        if let compiled { return compiled }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-reader-bar-fence", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: directory),
              let list = try await store.compileContentRuleList(forIdentifier: "loopback-only", encodedContentRuleList: rules) else {
            throw BarArguments.Failure(message: "offstage-reader-bar: the loopback fence did not compile")
        }
        compiled = list
        return list
    }
}
