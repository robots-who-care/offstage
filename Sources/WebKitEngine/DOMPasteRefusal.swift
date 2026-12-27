import AppKit
import OffstageEngine
import os
import SPIGuard
import WebKit

/// The engine's side of `SPIGuard.DOMPasteGate` (ofs-vhe.34; docs/architecture.md, "DOM paste"): no page's
/// `navigator.clipboard.read` or `readText` may put WebKit's native Paste menu on the user's screen.
///
/// `WebViewFactory` installs the gate before every web view, tabs and popups alike, and applies it: WebKit's DOM paste
/// requests are switched off on the configuration's preferences, so both calls reject with `NotAllowedError` before the
/// app is asked. Behind that, the gate's context-menu backstop refuses any context menu for a hidden session's view, or for
/// no view at all, as dismissed. WebKit pops its Paste menu against the web view's window's content view, so a windowless
/// hidden view gives AppKit no view; Offstage's own UI never shows a context menu without one. With neither layer in
/// place the factory makes no web view.
@MainActor
public enum DOMPasteRefusal {
    /// Installs the gate with the engine's predicate; idempotent. The app calls it at launch, before any web view.
    @discardableResult
    public static func ensureInstalled() -> DOMPasteGate.Status {
        DOMPasteGate.install(refusingMenusFor: refusesMenu(for:))
    }

    /// The backstop's predicate: no view, or a view that is, sits inside, or shares a window with a hidden session's web
    /// view (`NativePopupSuppression.isHiddenSessionView`; a live session's offscreen `HostWindow` included). A session a
    /// person is looking at (`NativePopupSuppression.setRevealed`) is not claimed, but a menu with no view always is, for
    /// any session: M7's person-facing menus must carry a view or get an explicit exemption here (`ClipboardReadPolicy`).
    /// A claimed menu is dismissed unseen, so it is reported here as the page's context menu (ofs-5uz.15): to the hidden
    /// web view's tab, or for no view to the one tab acting at the time (`SurfaceReports`).
    static func refusesMenu(for view: NSView?) -> Bool {
        guard let view else {
            SurfaceReports.report(.contextMenu, from: nil)
            return true
        }
        guard let webView = NativePopupSuppression.hiddenSessionWebView(for: view) else { return false }
        SurfaceReports.report(.contextMenu, from: webView)
        return true
    }

    /// Applies the layers `status` names to the preferences of a configuration whose web view is about to be made, or
    /// refuses when neither is in place.
    static func apply(_ status: DOMPasteGate.Status, to preferences: WKPreferences) throws(EngineError) {
        guard status.isProtecting else { throw refusal(status) }
        // M7 seam (`ClipboardReadPolicy`): a session a person has taken over might keep the switch on for its web views.
        // Until then every web view gets it off.
        guard status.has(.requestsOff) else { return }
        do {
            try DOMPasteGate.turnOffRequests(in: preferences)
        } catch {
            guard status.has(.menuBackstop) else { throw refusal(status, because: error.description) }
            log.error("DOM paste requests stay on for a web view (\(error.description, privacy: .public)); the menu backstop stands")
        }
    }

    /// The refusal when neither layer is in place.
    static func refusal(_ status: DOMPasteGate.Status, because reason: String? = nil) -> EngineError {
        .capabilityUnavailable("the DOM paste gate is not in place (\(reason ?? status.detail)), so a page reading the clipboard could "
            + "open WebKit's Paste menu on your screen; Offstage opens no pages until it is")
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "dom-paste")
}
