import AppKit
import CoreGraphics
import Foundation
import WebKit
@_spi(Check) import WebKitEngine

/// Keeps the run invisible: the user works on this Mac while it clicks random elements of real pages. Every 100 ms,
/// and at every sample, it asks the window server for this process's windows on screen; one is enough to stop the run
/// with status 3 (the reader spike's and the probe's watchdog). It also counts the app becoming active, which a
/// `.prohibited` activation policy should make impossible, and stops the run when the process that started it is gone.
///
/// Which windows count (`countedWindows`): those the window server lists as ordered in, owned by this process, below the
/// status bar level and not transparent (alpha above 0.01). That is the product's `own_windows_on_display` rule and the
/// gate's "visible to the user" with one difference, kept on purpose: an opaque window counts here wherever it is, where
/// those also require it to meet a display. So the NSEvent route's live tab, whose session window is ordered in at alpha 0,
/// click-through and parked off every display (`SessionWindow`, `ParkedWindowGuard`), never counts, on a display or off
/// one, and any window that could be seen does, at once. Transparent windows on a display are left to the parking guard,
/// which moves the session window back after a display change, as the product counter and the gate leave them: counting
/// them would stop the run whenever a display sleeps.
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
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return countedWindows(in: listed, processID: getpid())
    }

    /// The windows of `listed` (the window server's on-screen list) that stop the run, described: owned by `processID`,
    /// below the status bar level and with alpha above 0.01, wherever they are (the type's notes).
    nonisolated static func countedWindows(in listed: [[String: Any]], processID: Int32) -> [String] {
        let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
        return listed.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? Int32) == processID,
                  (window[kCGWindowLayer as String] as? Int ?? 0) < statusBarLevel else { return nil }
            let alpha = window[kCGWindowAlpha as String] as? Double ?? 1
            guard alpha > 0.01 else { return nil }
            let bounds = (window[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
            let place = bounds.map { " at (\(Int($0.minX)), \(Int($0.minY))) \(Int($0.width))x\(Int($0.height))" } ?? ""
            return "window \(window[kCGWindowNumber as String] as? Int ?? -1)\(place) alpha \(alpha)"
        }
    }

    /// Where the window server has window `number` (its coordinates), or nil when it does not list it.
    static func windowServerBounds(of number: Int) -> CGRect? {
        guard number > 0,
              let listed = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(number)) as? [[String: Any]],
              let entry = listed.first(where: { ($0[kCGWindowNumber as String] as? Int) == number }),
              let bounds = entry[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// A live tab's session window as the engine parks it: the product's host window, transparent. AppKit counts it
    /// visible (it is ordered in, so the page reports itself visible), so the safety report's AppKit count leaves it out.
    static func isParkedHostWindow(_ window: NSWindow) -> Bool {
        window is NativePopupSuppression.HostWindow && window.alphaValue == 0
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
