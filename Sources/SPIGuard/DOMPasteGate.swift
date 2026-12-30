import AppKit
import ObjectiveC
import OffstageSPI
import os
import Synchronization
import WebKit

/// Keeps WebKit's native Paste menu for DOM paste requests off the user's screen (ofs-vhe.34; docs/architecture.md,
/// "DOM paste").
///
/// `navigator.clipboard.read` and `readText` with transient activation ask the app for paste access, and every Offstage
/// click, key press and evaluate call gives a page transient activation. On macOS WebKit answers the request by building a
/// one-item "Paste" menu and popping it up with `+[NSMenu popUpContextMenu:withEvent:forView:]` at the pointer, against the
/// web view's window's content view (none for a windowless view), unless the pasteboard already holds the requesting
/// origin's own data (`WebViewImpl::requestDOMPasteAccess`). WebKit asks no delegate first: `WKUIDelegatePrivate` has no
/// DOM paste method on macOS, in WebKit's source or in the runtime protocol on macOS 27. So the gate has two layers:
///
/// 1. **Requests off** (SPI, `permissions.dom-paste-requests-off`). `turnOffRequests(in:)` switches WebKit's internal
///    feature `DOMPasteAccessRequestsEnabled` off on a configuration's preferences before its web view is made: the engine's
///    factory does it for every tab and popup, and `LaunchProbe` for its own web view. `LocalFrame::requestDOMPasteAccess`
///    then refuses before it asks the app, both calls reject with `NotAllowedError`, and no menu is built.
/// 2. **Menu backstop** (public API, replaced once per process, as only SPIGuard may). `+popUpContextMenu:withEvent:forView:`
///    and its `withFont:` variant refuse a context menu the predicate claims (the engine's: a hidden session's view, or no
///    view at all) as if the person had dismissed it: the menu is never shown, and its delegate is told it closed
///    (`menuDidClose:`), which is how WebKit learns the paste was denied. Without that call the page's request, a
///    synchronous message to this process, would wait for an answer. Every refusal is counted. Every other menu goes
///    through untouched, the menubar's included. A context menu with no view is refused for the whole process, a revealed
///    session's included, so a menu meant for a person must be popped up against a view (see `ClipboardReadPolicy`).
///
/// The gate protects while at least one layer is in place. With neither, the engine makes no web view (fail closed).
@MainActor
public enum DOMPasteGate {
    /// One of the gate's two layers.
    public enum Layer: String, Sendable, Equatable, Codable, CaseIterable {
        /// WebKit's DOM paste requests are switched off on every web view the engine makes.
        case requestsOff = "requests-off"
        /// The context-menu backstop refuses a hidden session's menus.
        case menuBackstop = "menu-backstop"
    }

    /// Which layers are in place.
    public struct Status: Sendable, Equatable, Codable {
        public enum State: String, Sendable, Codable {
            /// `install(refusingMenusFor:)` has not run: no web view exists yet.
            case notInstalled
            /// At least one layer is in place.
            case protecting
            /// Neither layer is in place: a page's clipboard read could put a menu on the screen, so the engine makes no
            /// web view (fail closed).
            case failed
        }

        public let state: State
        public let layers: [Layer]
        public let detail: String

        public init(state: State, layers: [Layer], detail: String) {
            self.state = state
            self.layers = layers
            self.detail = detail
        }

        public var isProtecting: Bool { state == .protecting }

        public func has(_ layer: Layer) -> Bool { layers.contains(layer) }
    }

    /// Decides, for the view a context menu is about to be shown for (nil when AppKit is given none), whether to refuse it.
    public typealias Predicate = @MainActor (NSView?) -> Bool

    /// The key of WebKit's feature flag for DOM paste requests (`UnifiedWebPreferences.yaml`).
    public static let requestsFeatureKey = "DOMPasteAccessRequestsEnabled"

    /// Installs the menu backstop once per process and returns the gate's status. Later calls replace the predicate and do
    /// not patch again. Call it before any web view exists (the engine's factory does, and the app at launch).
    @discardableResult
    public static func install(refusingMenusFor predicate: @escaping Predicate) -> Status {
        currentPredicate = predicate
        if !didInstall {
            didInstall = true
            backstopProblem = replaceContextMenuEntryPoints()
        }
        let result = status
        if !result.isProtecting, !didLogFailure {
            didLogFailure = true
            log.error("DOM paste gate failed: \(result.detail, privacy: .public)")
        }
        return result
    }

    /// The gate's status now. The request switch is read live from the SPI registry, so a degraded run reports it gone.
    public static var status: Status {
        guard didInstall else {
            return Status(state: .notInstalled, layers: [], detail: "not installed: no web view has been made")
        }
        let switchProblem = requestsSwitchProblem()
        var layers: [Layer] = []
        if switchProblem == nil { layers.append(.requestsOff) }
        if backstopProblem == nil { layers.append(.menuBackstop) }
        let switchText = switchProblem.map { "the request switch is unavailable (\($0))" }
            ?? "DOM paste requests are switched off on every web view (\(requestsFeatureKey))"
        let backstopText = backstopProblem.map { "the context-menu backstop is not installed (\($0))" }
            ?? "the context-menu backstop refuses a hidden session's menus"
        return Status(state: layers.isEmpty ? .failed : .protecting, layers: layers, detail: "\(switchText); \(backstopText)")
    }

    /// What is wrong, for the menubar: neither layer is in place, or the backstop had to refuse a menu while the request
    /// switch was on duty (it should have stopped every DOM paste menu before one was built).
    public static var problems: [String] {
        let current = status
        var problems: [String] = []
        if current.state == .failed { problems.append("the DOM paste gate is not in place (\(current.detail))") }
        let refused = refusedMenuCount
        if current.has(.requestsOff), refused > 0 {
            problems.append("the DOM paste gate's backstop refused \(refused) context menu\(refused == 1 ? "" : "s") for hidden sessions")
        }
        return problems
    }

    /// Context menus the backstop refused since launch. Readable from any thread.
    public nonisolated static var refusedMenuCount: Int { refusals.withLock { $0.count } }

    /// The last few refusals, as "menu title for view class".
    public nonisolated static var recentRefusals: [String] { refusals.withLock { $0.recent } }

    // MARK: The request switch

    /// Switches WebKit's DOM paste requests off on `preferences`, before a web view is made from them (or again when the
    /// person stops looking at it), and checks that the switch reads off.
    public static func turnOffRequests(in preferences: WKPreferences) throws(SPIError) {
        let feature = try requestsFeature()
        preferences._setEnabled(false, for: feature)
        guard !preferences._isEnabled(for: feature) else {
            throw .webKitFailure(operation: "switching DOM paste requests off", message: "\(requestsFeatureKey) still reads on")
        }
    }

    /// What a menu item WebKit built does with the pasteboard, as far as a person's paste is concerned (ofs-ml8.14).
    public enum PasteMenuItem: Sendable, Equatable {
        /// The one item of the Paste menu WebKit shows for a page's `navigator.clipboard.read` or `readText`: choosing it
        /// grants the page access to the general pasteboard's current contents.
        case domPasteRead
        /// A Paste item of WebKit's context menu (Paste, Paste and Match Style, and the like): choosing it sends the page
        /// a paste command.
        case contextPaste
    }

    /// Which of WebKit's paste items `item` is, or nil: the DOM paste menu's item by its action
    /// (`WKDOMPasteMenuDelegate`'s `_web_grantDOMPasteAccess`), a context menu's by its identifier (WebKit names its
    /// items `WKMenuItemIdentifier…`, the paste ones with "Paste" in the name). Nothing is called; the names are only
    /// compared, and an item WebKit renames is simply not recognized, so no clipboard is lent for it.
    public static func pasteMenuItem(_ item: NSMenuItem) -> PasteMenuItem? {
        if let action = item.action, NSStringFromSelector(action) == "_web_grantDOMPasteAccess" { return .domPasteRead }
        guard let identifier = item.identifier?.rawValue, identifier.hasPrefix("WKMenuItemIdentifier"), identifier.contains("Paste") else {
            return nil
        }
        return .contextPaste
    }

    /// Switches WebKit's DOM paste requests back on for a web view the person sees in a reveal window (ofs-ml8.14,
    /// `ClipboardReadPolicy.showToPerson`), and checks that the switch reads on. The page's request then shows WebKit's
    /// Paste menu, which passes the backstop because the view is the person's; the engine switches it off again when the
    /// reveal ends. Nothing else may call it.
    public static func allowRequests(in preferences: WKPreferences) throws(SPIError) {
        let feature = try requestsFeature()
        preferences._setEnabled(true, for: feature)
        guard preferences._isEnabled(for: feature) else {
            throw .webKitFailure(operation: "switching DOM paste requests on for a revealed page", message: "\(requestsFeatureKey) still reads off")
        }
    }

    /// Whether pages made from `preferences` may ask for DOM paste access; nil when the switch cannot be read.
    public static func areRequestsEnabled(in preferences: WKPreferences) -> Bool? {
        guard let feature = try? requestsFeature() else { return nil }
        return preferences._isEnabled(for: feature)
    }

    // MARK: State

    private static var didInstall = false
    private static var didLogFailure = false
    /// Why the backstop is not installed; nil once it is.
    private static var backstopProblem: String? = "not installed"
    private static var currentPredicate: Predicate = { _ in false }
    /// WebKit's flag object, found once.
    private static var cachedFeature: _WKFeature?

    private struct Refusals {
        var count = 0
        var recent: [String] = []
    }

    private nonisolated static let refusals = Mutex(Refusals())
    private nonisolated static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SPIGuard", category: "dom-paste")

    private static func requestsFeature() throws(SPIError) -> _WKFeature {
        try SPIRegistry.require(.domPasteRequestsOff)
        if let cachedFeature { return cachedFeature }
        guard let feature = WKPreferences._features().first(where: { $0.key == requestsFeatureKey }) else {
            throw .unavailable(.domPasteRequestsOff, reasons: ["WebKit lists no feature flag \(requestsFeatureKey)"])
        }
        cachedFeature = feature
        return feature
    }

    private static func requestsSwitchProblem() -> String? {
        do {
            _ = try requestsFeature()
            return nil
        } catch {
            return error.description
        }
    }

    // MARK: The backstop

    private typealias ContextMenuFunction = @convention(c) (AnyObject, Selector, NSMenu?, NSEvent?, NSView?) -> Void
    private typealias ContextMenuBlock = @convention(block) (AnyObject, NSMenu?, NSEvent?, NSView?) -> Void
    private typealias FontContextMenuFunction = @convention(c) (AnyObject, Selector, NSMenu?, NSEvent?, NSView?, NSFont?) -> Void
    private typealias FontContextMenuBlock = @convention(block) (AnyObject, NSMenu?, NSEvent?, NSView?, NSFont?) -> Void

    /// Replaces the context-menu class methods. Returns why the backstop is not in place, or nil once it is. The plain
    /// method is the one WebKit's DOM paste menu uses, so it is required; the `withFont:` variant is replaced when present.
    private static func replaceContextMenuEntryPoints() -> String? {
        let plain = NSSelectorFromString("popUpContextMenu:withEvent:forView:")
        guard let method = class_getClassMethod(NSMenu.self, plain) else {
            return "+[NSMenu popUpContextMenu:withEvent:forView:] was not found"
        }
        let original = unsafeBitCast(method_getImplementation(method), to: ContextMenuFunction.self)
        let replacement: ContextMenuBlock = { receiver, menu, event, view in
            if refuses(menu, for: view) { return }
            original(receiver, plain, menu, event, view)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))

        let withFont = NSSelectorFromString("popUpContextMenu:withEvent:forView:withFont:")
        if let method = class_getClassMethod(NSMenu.self, withFont) {
            let original = unsafeBitCast(method_getImplementation(method), to: FontContextMenuFunction.self)
            let replacement: FontContextMenuBlock = { receiver, menu, event, view, font in
                if refuses(menu, for: view) { return }
                original(receiver, withFont, menu, event, view, font)
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        return nil
    }

    /// True when the predicate claims the menu's view: the menu is then dismissed unseen. AppKit shows menus on the main
    /// thread only, so a call from another thread is passed on untouched.
    private nonisolated static func refuses(_ menu: NSMenu?, for view: NSView?) -> Bool {
        guard let menu, Thread.isMainThread else { return false }
        // On the main thread, where AppKit calls it: the menu and view stay there.
        nonisolated(unsafe) let claimed = (menu: menu, view: view)
        return MainActor.assumeIsolated { refuseIfClaimed(claimed.menu, for: claimed.view) }
    }

    private static func refuseIfClaimed(_ menu: NSMenu, for view: NSView?) -> Bool {
        guard currentPredicate(view) else { return false }
        let description = "\"\(menu.title)\" for \(view.map { String(describing: type(of: $0)) } ?? "no view")"
        refusals.withLock { refusals in
            refusals.count += 1
            refusals.recent = Array((refusals.recent + [description]).suffix(10))
        }
        log.notice("DOM paste gate refused the context menu \(description, privacy: .public)")
        // A dismissed menu: the delegate hears it closed, and WebKit answers the page's request as denied.
        menu.delegate?.menuDidClose?(menu)
        return true
    }
}
