import AppKit
import CoreGraphics
import Foundation
import WebKit

/// Keeps the run invisible: the user works on this Mac while it clicks random elements of real pages. Every 100 ms,
/// and at every sample, it asks the window server for this process's windows on screen; one is enough to stop the run
/// with status 3 (the reader spike's and the probe's watchdog). It also counts the app becoming active, which a
/// `.prohibited` activation policy should make impossible, and stops the run when the process that started it is gone.
@MainActor
enum RunGuard {
    private static var timer: Timer?
    private static var observer: NSObjectProtocol?
    private static var parent: pid_t = 0
    private(set) static var activations = 0

    static func start() {
        parent = getppid()
        check(during: "start")
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                check(during: "poll")
                checkParent()
            }
        }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                          queue: .main) { _ in
            MainActor.assumeIsolated { activations += 1 }
        }
    }

    /// Exits with status 3 when the window server lists a window of this process on screen.
    static func check(during step: String) {
        let windows = ownWindowsOnScreen()
        guard windows.isEmpty else {
            FileHandle.standardError.write(Data("offstage-refs: ABORT: \(windows.count) window(s) of this process on screen during \(step): \(windows)\n".utf8))
            exit(3)
        }
    }

    /// Exits with status 2 when this process was handed to launchd: whatever started it (harness/refs.zsh) was killed
    /// outright and cannot stop it, and nobody is left to read its result. A hidden driver must not outlive its run.
    static func checkParent() {
        guard parent > 1, getppid() != parent else { return }
        FileHandle.standardError.write(Data("offstage-refs: the process that started this run (pid \(parent)) is gone; stopping\n".utf8))
        exit(2)
    }

    /// This process's windows the window server lists on screen, below the status bar level and not transparent.
    static func ownWindowsOnScreen() -> [String] {
        let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return listed.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? Int32) == getpid(),
                  (window[kCGWindowLayer as String] as? Int ?? 0) < statusBarLevel,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { return nil }
            return "window \(window[kCGWindowNumber as String] as? Int ?? -1)"
        }
    }
}

/// Every load of the oracle's tabs stays on loopback: a content rule list that blocks everything and then allows
/// loopback hosts, `*.localhost` (the corpus's virtual hosts), data, blob and about URLs. The corpus replay rewrites
/// recorded hosts to `*.localhost`; this catches anything else a page builds, top-level navigations included.
/// (The rules are the reader tests' fence, `ReaderPage`.)
@MainActor
enum LoopbackFence {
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
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("offstage-refs-fence", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let store = WKContentRuleListStore(url: directory),
              let list = try await store.compileContentRuleList(forIdentifier: "loopback-only", encodedContentRuleList: rules) else {
            throw RefArguments.Failure(message: "offstage-refs: the loopback fence did not compile")
        }
        compiled = list
        return list
    }
}
