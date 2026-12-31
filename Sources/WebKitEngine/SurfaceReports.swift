import AppKit
import OffstageEngine
import os
import SPIGuard
import WebKit

/// Ties each native surface a page asks for to its tab, and queues the notice the next reply on its session reports
/// (ofs-5uz.15; docs/architecture.md, "Native UI surfaces").
///
/// The UI and navigation delegates know their tab and report through `Reporter` directly. The app-side gates
/// (`NativePopupSuppression`'s layers, the DOM paste backstop, `PickerRequestGate`) see only views, so every tab
/// registers its web view here and `report(_:from:frame:)` finds the tab by view. A gate that sees no view (a context
/// menu WebKit popped for a windowless view, a color popover anchored to a well in no window when the picker request gate
/// is unavailable) is tied by timing instead: to the one tab with a page call open or ended within `timingWindow`. With
/// none or several, the refusal is counted (`unattributedCount`) and logged, never guessed.
@MainActor
enum SurfaceReports {
    /// How long after a page call ends a request with no view may still be tied to that call's tab. Pickers and menus
    /// come from the gesture's own handler, well inside it.
    static let timingWindow: Duration = .seconds(2)

    /// One tab's reporter: queues its notices on the session and tracks the tab's page calls for timing.
    @MainActor
    final class Reporter {
        let tab: TabID
        private weak var policies: (any TabPolicyReporting)?
        private(set) var openPageCalls = 0
        private(set) var lastPageCallEnded: ContinuousClock.Instant?

        init(tab: TabID, policies: (any TabPolicyReporting)?) {
            self.tab = tab
            self.policies = policies
        }

        func report(_ surface: NativeSurface, origin: String? = nil, isMainFrame: Bool? = nil,
                    attribution: SurfaceRefusal.Attribution = .exact) {
            reportedCount += 1
            policies?.record(.surfaceRefused(SurfaceRefusal(tab: tab, surface: surface, origin: origin, isMainFrame: isMainFrame,
                                                            attribution: attribution)))
        }

        /// Queues a passkey request's step for the session's next reply (ofs-5uz.34).
        func report(_ passkey: PasskeyNotice) {
            policies?.record(.passkey(passkey))
        }

        /// A call into the tab's page begins (`WebKitSession.whileUnblocked`).
        func pageCallBegan() { openPageCalls += 1 }

        func pageCallEnded() {
            openPageCalls = max(0, openPageCalls - 1)
            lastPageCallEnded = .now
        }

        /// True while a call into the page is open, or for `timingWindow` after one ended.
        func isActing(at now: ContinuousClock.Instant) -> Bool {
            if openPageCalls > 0 { return true }
            guard let lastPageCallEnded else { return false }
            return now - lastPageCallEnded <= timingWindow
        }
    }

    private static let reporters = NSMapTable<WKWebView, Reporter>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    /// Notices queued since launch, for any surface and tab.
    private(set) static var reportedCount = 0

    /// Refusals no tab could be tied to since launch (a viewless request with no single acting tab).
    private(set) static var unattributedCount = 0

    /// Whether `PickerRequestGate` is in place: then it, not `PopoverGate` or `HostWindow`, reports the color, date and
    /// datalist pickers it saw, so one request makes one notice.
    private(set) static var pickerRequestsSeen = false

    /// Tests only: narrows the tabs a viewless request may be tied to. Tests of several engines share this process, so
    /// a test that pops a viewless menu itself, or needs its own tab to be the only one acting, scopes it to its views.
    static var timingScope: ((WKWebView) -> Bool)?

    private static var isInstalled = false
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "surfaces")

    /// Ties `webView`'s requests to `reporter`'s tab until `unregister`. Installs the gates' hand-offs on first use.
    static func register(_ reporter: Reporter, for webView: WKWebView) {
        installOnce()
        reporters.setObject(reporter, forKey: webView)
    }

    static func unregister(_ webView: WKWebView) {
        reporters.removeObject(forKey: webView)
    }

    /// The registered reporter for `webView`.
    static func reporter(for webView: WKWebView) -> Reporter? {
        reporters.object(forKey: webView)
    }

    /// Reports `surface` for `webView`'s tab, or by timing when there is no view. `frame` names the origin when known.
    static func report(_ surface: NativeSurface, from webView: WKWebView?, frame: WKFrameInfo? = nil) {
        let origin = frame.flatMap { TabUIDelegate.text(of: $0.securityOrigin) }
        if let webView {
            guard let reporter = reporter(for: webView) else {
                // A hidden web view outside any tab (a test's bare factory view): nothing to tell.
                unattributedCount += 1
                return
            }
            reporter.report(surface, origin: origin, isMainFrame: frame?.isMainFrame)
            return
        }
        let now = ContinuousClock.now
        let views = reporters.keyEnumerator().allObjects.compactMap { $0 as? WKWebView }
        let acting = views.filter { timingScope?($0) ?? true }.compactMap(reporter(for:)).filter { $0.isActing(at: now) }
        guard acting.count == 1, let reporter = acting.first else {
            unattributedCount += 1
            log.notice("a \(String(describing: surface), privacy: .public) with no view was refused; \(acting.count) tabs were acting, so no tab is told")
            return
        }
        reporter.report(surface, origin: origin, isMainFrame: frame?.isMainFrame, attribution: .byTiming)
    }

    // MARK: Hand-offs

    private static func installOnce() {
        guard !isInstalled else { return }
        isInstalled = true
        NativePopupSuppression.refusalHandler = { refusal in
            if refusal.picker == .validationBubble {
                report(.validationMessage, from: refusal.webView, frame: refusal.frame)
                return
            }
            // With picker requests seen, the popover and child-window layers only count: the request was told already.
            if pickerRequestsSeen, refusal.layer == .popoverGate || refusal.layer == .childWindow { return }
            report(.picker(kind(of: refusal.picker)), from: refusal.webView, frame: refusal.frame)
        }
        do {
            try PickerRequestGate.install { picker, view in
                // A session a person is looking at shows its pickers; only a hidden session's request is refused. The color
                // picker is refused before WebKit builds it (it would make the shared color panel); the date picker and the
                // suggestion list are built and never attached (`HostWindow`, or no window at all).
                guard let webView = NativePopupSuppression.hiddenSessionWebView(for: view) else { return false }
                report(.picker(kind(of: picker)), from: webView)
                return true
            }
            pickerRequestsSeen = true
        } catch {
            log.error("picker requests are not seen (\(error.description, privacy: .public)); the gates that refuse pickers report them")
        }
    }

    static func kind(of picker: NativePopupSuppression.Picker) -> PickerKind {
        switch picker {
        case .selectMenu: .selectMenu
        case .dateTime: .dateTime
        case .color: .color
        case .datalist: .datalist
        case .unknown, .validationBubble: .unknown
        }
    }

    static func kind(of picker: PickerRequestGate.Picker) -> PickerKind {
        switch picker {
        case .color: .color
        case .dateTime: .dateTime
        case .datalist: .datalist
        }
    }
}
