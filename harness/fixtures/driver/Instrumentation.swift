import AppKit
import CoreGraphics
import WebKit

// App-side instruments wrapped around every case. None puts anything on screen;
// they exist to prove that nothing did, and to stop the run if something does.

/// Polls the window server from a background thread for any window of ours that a user
/// could see (non-zero alpha, on a display). A native popup menu is a window of this process.
/// If one appears the whole run is aborted at once (exit 5) so it cannot sit on the user's screen.
final class VisibleWindowWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var sightings: [String] = []
    private var isRunning = false

    var seen: [String] { lock.withLock { sightings } }

    func start() {
        lock.withLock { isRunning = true; sightings = [] }
        Thread.detachNewThread { [self] in
            while lock.withLock({ isRunning }) {
                poll()
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
    }

    func stop() { lock.withLock { isRunning = false } }

    private func poll() {
        let found = ownWindowsOverAnyDisplay()
        guard !found.isEmpty else { return }
        FileHandle.standardError.write(Data("fixture-driver: window visible to the user \(found); aborting\n".utf8))
        exit(5)
    }
}

/// Windows of this process that the window server lists as on screen, not transparent, and
/// overlapping any online display, as "<bounds> alpha=<a>". Spike 1's `ownOnScreenWindows()`
/// only counts active displays, so while the displays sleep it calls nothing visible (measured
/// 2026-12-17: CGGetActiveDisplayList returned 0 of 2 online displays); a window there would
/// still be on screen the moment they wake.
func ownWindowsOverAnyDisplay() -> [String] {
    var count: UInt32 = 0
    guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return [] }
    let displayBounds = displays.prefix(Int(count)).map { CGDisplayBounds($0) }
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    let ownProcessID = ProcessInfo.processInfo.processIdentifier
    return windows.compactMap { info in
        guard (info[kCGWindowOwnerPID as String] as? Int32) == ownProcessID,
              let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsInfo),
              let alpha = info[kCGWindowAlpha as String] as? Double, alpha > 0.01,
              displayBounds.contains(where: { $0.intersects(bounds) }) else { return nil }
        return "\(NSStringFromRect(bounds)) alpha=\(alpha)"
    }
}

/// Exits the process if one case runs far longer than any case should.
final class CaseDeadline: @unchecked Sendable {
    private let lock = NSLock()
    private var startedAt = Date()
    private var caseID = "none"

    func begin(_ id: String) { lock.withLock { startedAt = Date(); caseID = id } }

    func watch(limitSeconds: TimeInterval) {
        Thread.detachNewThread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 1)
                let (started, id) = lock.withLock { (startedAt, caseID) }
                guard Date().timeIntervalSince(started) > limitSeconds else { continue }
                FileHandle.standardError.write(Data("fixture-driver: case \(id) exceeded \(Int(limitSeconds)) s; exiting\n".utf8))
                exit(4)
            }
        }
    }
}

/// Reads, per case, what the native popup suppression did: the page guard's count of cancelled
/// events in the main frame, the app-side layer's count, and the safety net's cancellations.
@MainActor
final class PopupGuardProbe {
    private let webView: WKWebView
    private let appSideBefore = NativePopupSuppression.suppressedMenuCount
    private let popoversBefore = NativePopupSuppression.suppressedPopoverCount
    private let refusedBefore = NativePopupSuppression.refusedChildWindows
    private let safetyNetBefore = PopupSafetyNet.cancelledMenus.count

    init(webView: WKWebView) { self.webView = webView }

    /// `"popup_guard": "page-off"`: switches the page guard off in the main frame, so a case
    /// exercises the app-side layer alone.
    func disablePageGuard() async {
        _ = await evaluateInGuardWorld("\(PopupGuardScript.stateName).enabled = false; return true")
    }

    func report() async -> [String: Any] {
        let pageState = await evaluateInGuardWorld(
            "const s = globalThis.\(PopupGuardScript.stateName); return s ? { enabled: s.enabled, blocked: s.blocked } : null")
        return [
            "menuRoute": NativePopupSuppression.menuRoute?.rawValue ?? NSNull(),
            "pageGuard": pageState ?? NSNull(),
            "appSideSuppressed": NativePopupSuppression.suppressedMenuCount - appSideBefore,
            "popoversSuppressed": NativePopupSuppression.suppressedPopoverCount - popoversBefore,
            "childWindowsRefused": NativePopupSuppression.refusedChildWindows - refusedBefore,
            "safetyNetMenus": Array(PopupSafetyNet.cancelledMenus.dropFirst(safetyNetBefore)),
            "plainSubviews": webView.subviews.filter { type(of: $0) == NSView.self }.count,
            // Every window of ours the window server lists as on screen, visible or not: a picker
            // WebKit attached offscreen or at zero size shows up here without tripping the poll.
            "onScreenWindows": ownOnScreenWindows(),
        ]
    }

    private func evaluateInGuardWorld(_ body: String) async -> Any? {
        await awaitCallback(timeout: 4) { (done: @escaping (Any?) -> Void) in
            webView.callAsyncJavaScript(body, arguments: [:], in: nil, in: NativePopupSuppression.guardWorld) { result in
                switch result {
                case .success(let value): done(value)
                case .failure(let error): done(["error": error.localizedDescription])
                }
            }
        } ?? ["error": "timed out"]
    }
}
