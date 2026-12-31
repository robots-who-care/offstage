import AppKit
import SPIGuard
import WebKit

/// Keeps WebKit's native pickers off the user's screen while a session is hidden: `<select>`
/// menus and the date, color and datalist pickers (bug ofs-vhe.24). AppKit places a select
/// menu on the real screen even when the web view's window is offscreen or absent, and a
/// tracking menu captures the user's keys and clicks.
///
/// One call, `install(on:)` before the web view's first load, sets up every layer:
///
/// 1. **Page guard** (public API). A document-start script in its own content world, in every
///    frame, cancels the default action of the trusted events that open a picker: a left
///    `mousedown` and ArrowUp, ArrowDown or Space key events on a menu-style `<select>`, Space
///    key events in a date or time field, the activation of a date, time or color input, and
///    a click on a text field with a datalist. WebKit then never asks the app for the picker.
///    A canceled select click still focuses the select, as the click would have. Agents
///    choose options with the select-menu interaction plus dispatched `input` and `change`
///    (harness/fixtures/notes/select-change.md).
/// 2. **App-side gates**, for what the page guard cannot see: a page calling `showPicker()`,
///    a select in a closed shadow root, text typed into a datalist field.
///    - `<select>` menus: `SPIGuard.PopupMenuGate` (private API) swallows the menu. When it is
///      unavailable there is no safe route: canceling at tracking start left a menu window on
///      the user's screen (ofs-b29). The engine then refuses to click a `<select>` in a hidden
///      session (`PickerRefusal`, a capability error), and the tracking cancellation below stays
///      installed only as a safety net that counts every menu it has to stop.
///    - the color popover: `SPIGuard.PopoverGate` swallows it and tells WebKit it closed.
///    - the date picker and datalist suggestions are child windows of the web view's window.
///      A windowless view has none, so they are never ordered in; a live session must be
///      hosted in `HostWindow`, which refuses them while the session is hidden.
///
/// Evidence and limits: harness/fixtures/notes/native-popups.md.
@MainActor
public enum NativePopupSuppression {
    /// Which app-side layer stops `<select>` menus in this process.
    public enum MenuRoute: String, Sendable {
        /// `SPIGuard.PopupMenuGate`: the menu is never shown.
        case menuGate = "menu-gate"
        /// No gate: a menu cannot be kept off the screen, so a hidden session must not click a
        /// `<select>`. A tracking-cancellation safety net stays installed and counts its catches.
        case unavailable = "unavailable"
    }

    /// The window for a live hidden session (offscreen, occlusion detection off). WebKit
    /// attaches the date picker and the datalist suggestion list as child windows of the web
    /// view's window; while this window hosts a hidden session it refuses them, so they are
    /// never ordered in. Measured without it: the suggestion list became a 10 x 10 window just
    /// below the main display's bottom-left corner, on screen for any display arranged there.
    ///
    /// One window holds every live view of a session (`SessionWindow`, ofs-ml8.2): a child window is refused while any of
    /// them is hidden, and the refusal goes to the view that most likely asked (`hiddenWebView(in:)`), since the window
    /// cannot tell which one did: a covered view without the first responder is credited to the view in front. Only the
    /// counters and notices depend on it, and with the picker request gate in place this layer only counts (the gate
    /// reports the picker with the exact view).
    open class HostWindow: NSWindow, SilentKeyWindow {
        override open func addChildWindow(_ childWindow: NSWindow, ordered place: NSWindow.OrderingMode) {
            guard let webView = NativePopupSuppression.hiddenWebView(in: self) else {
                super.addChildWindow(childWindow, ordered: place)
                return
            }
            NativePopupSuppression.refusedChildWindows += 1
            NativePopupSuppression.report(.unknown, by: .childWindow, webView: webView)
        }
    }

    // MARK: Reports (ofs-5uz.15)

    /// The picker a layer kept off the screen.
    public enum Picker: String, Sendable {
        case selectMenu, dateTime, color, datalist
        /// A child window of a live session's host window: the date picker or the suggestion list, which the window
        /// cannot tell apart.
        case unknown
        /// A popover anchored to the web view itself, not to a color well: WebKit's form validation bubble.
        case validationBubble
    }

    /// The layer that stopped it.
    public enum Layer: String, Sendable {
        /// The page guard canceled the trusted event that would have asked for the picker.
        case pageGuard
        /// `PopupMenuGate` swallowed a `<select>` menu.
        case menuGate
        /// `PopoverGate` swallowed a popover: the color picker's, or a form validation bubble.
        case popoverGate
        /// `HostWindow` refused a picker's child window.
        case childWindow
    }

    /// One picker kept off the screen, and the web view it was for when the layer can tell (a windowless color well has
    /// no view to tell by). `frame` is the frame the page guard saw.
    public struct Refusal {
        public let picker: Picker
        public let layer: Layer
        public weak var webView: WKWebView?
        public let frame: WKFrameInfo?
    }

    /// Hears every refusal, on the main thread (the engine ties it to its tab and reports it, ofs-5uz.15). Nil keeps
    /// refusals counted only, as in the fixture driver.
    public static var refusalHandler: (@MainActor (Refusal) -> Void)?

    static func report(_ picker: Picker, by layer: Layer, webView: WKWebView?, frame: WKFrameInfo? = nil) {
        refusalHandler?(Refusal(picker: picker, layer: layer, webView: webView, frame: frame))
    }

    /// The page guard's messages: the picker it just stopped, from the guard's own content world, which page scripts
    /// cannot see or post to. The user content controller keeps it; it keeps nothing.
    final class GuardMessages: NSObject, WKScriptMessageHandler {
        static var name: String { PopupGuardScript.messageName }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            let picker: Picker? = switch message.body as? String {
            case "select": .selectMenu
            case "date": .dateTime
            case "color": .color
            case "datalist": .datalist
            default: nil
            }
            guard let picker else { return }
            NativePopupSuppression.report(picker, by: .pageGuard, webView: message.webView, frame: message.frameInfo)
        }
    }

    /// The content world the page guard runs in. Page scripts cannot see or remove it.
    public static let guardWorld = WKContentWorld.world(name: "offstage-popup-guard")

    /// Sets up every layer for `webView` and marks it hidden. Call it before the first
    /// navigation: the page guard applies to documents loaded afterward. Safe to call again;
    /// the app-side gates are installed once per process.
    ///
    /// - Returns: the route now stopping `<select>` menus in this process.
    @discardableResult
    public static func install(on webView: WKWebView) -> MenuRoute {
        let controller = webView.configuration.userContentController
        if !controller.userScripts.contains(where: { $0.source == PopupGuardScript.source }) {
            controller.addUserScript(PopupGuardScript.userScript(in: guardWorld))
            // Added with the script, so never twice on one controller (WebKit raises for a second handler of a name).
            controller.add(GuardMessages(), contentWorld: guardWorld, name: GuardMessages.name)
        }
        hiddenWebViews.add(webView)
        return installAppSideGates()
    }

    /// Lets native pickers through while the person is looking at the session, and stops them again when it is hidden
    /// (ofs-ml8.3). Three things follow the state:
    ///
    /// - the app-side gates: a revealed view leaves the hidden set, so its select menus, pickers, child windows and context
    ///   menus are not claimed and reach the person;
    /// - the page guard in the main frame's current document, switched at once;
    /// - the page guard in every later document, every frame included: while any revealed view uses the view's user content
    ///   controller (popups share their opener's), a document-start script in the guard's world turns the guard off as each
    ///   document starts (`revealedGuardSource`). Frames already loaded when the state changes keep the guard as it was; the
    ///   reveal switches them too (`PopupGuardFrames`), and the app-side gates stay the backstop for a frame that did not
    ///   answer.
    ///
    /// It is also the reveal state the NSEvent route obeys: while any session is revealed, the injection scope
    /// (`SPIGuard.InjectionScope.injecting`) refuses, so no NSEvent injection can make a hidden window key and take
    /// the person's key window (ofs-5uz.1). And it is what a file chooser asks (`isRevealed(_:)`, `FileChooserPolicy`),
    /// what the person's clipboard may be lent to (`RevealedEditing.admits`), and whether the page's DOM paste requests show
    /// the person WebKit's Paste menu (`DOMPasteRefusal.setShownToPerson`, ofs-ml8.14).
    public static func setRevealed(_ isRevealed: Bool, for webView: WKWebView) {
        if isRevealed {
            hiddenWebViews.remove(webView)
            revealedWebViews.add(webView)
        } else {
            revealedWebViews.remove(webView)
            hiddenWebViews.add(webView)
        }
        InjectionScope.setRevealed(isRevealed, for: webView)
        DOMPasteRefusal.setShownToPerson(isRevealed, for: webView)
        setRevealedGuardScript(for: webView)
        let script = "globalThis.\(PopupGuardScript.stateName).enabled = \(!isRevealed);"
        webView.evaluateJavaScript(ScriptSourceTap.sent(script), in: nil, in: guardWorld) { _ in }
    }

    /// True while `webView` is revealed to the person (`setRevealed(true, for:)`), and false for every other view, one that
    /// was never installed included, so nothing is shown to the person by default.
    public static func isRevealed(_ webView: WKWebView) -> Bool {
        revealedWebViews.contains(webView)
    }

    /// Every view revealed to the person now.
    public static var revealedViews: [WKWebView] { revealedWebViews.allObjects }

    /// Every hidden session view now.
    static var hiddenViews: [WKWebView] { hiddenWebViews.allObjects }

    /// Drops `webView` from the hidden set and the reveal state: the hosting switch replaced it (ofs-3jg.3), so nothing
    /// may still route to it or count it. Its user content controller keeps the page guard, which the replacement shares.
    public static func forget(_ webView: WKWebView) {
        hiddenWebViews.remove(webView)
        revealedWebViews.remove(webView)
        InjectionScope.setRevealed(false, for: webView)
        setRevealedGuardScript(for: webView)
    }

    /// The document-start script that turns the page guard off in every frame of every later document, in the guard's
    /// world, after the guard itself (user scripts at one injection time run in the order added, and the guard is added at
    /// install).
    static let revealedGuardSource = "if (globalThis.\(PopupGuardScript.stateName)) globalThis.\(PopupGuardScript.stateName).enabled = false;"

    /// Whether `webView`'s user content controller holds the revealed guard script now.
    static func hasRevealedGuardScript(_ webView: WKWebView) -> Bool {
        webView.configuration.userContentController.userScripts.contains { $0.source == revealedGuardSource }
    }

    /// Adds the revealed guard script to `webView`'s user content controller while any revealed view uses that controller,
    /// and takes it out once none does. Taking one script out means taking all out and adding the others back in their
    /// order; documents already loaded keep what they were given.
    private static func setRevealedGuardScript(for webView: WKWebView) {
        let controller = webView.configuration.userContentController
        let wanted = revealedWebViews.allObjects.contains { $0.configuration.userContentController === controller }
        // Copied element by element now: the array WebKit returns is a view of the controller's own list, which
        // `removeAllUserScripts` empties (measured: re-adding from it added nothing).
        let scripts = controller.userScripts.map { $0 }
        let present = scripts.contains { $0.source == revealedGuardSource }
        if wanted, !present {
            controller.addUserScript(WKUserScript(source: ScriptSourceTap.sent(revealedGuardSource), injectionTime: .atDocumentStart,
                                                  forMainFrameOnly: false, in: guardWorld))
        } else if !wanted, present {
            controller.removeAllUserScripts()
            for script in scripts where script.source != revealedGuardSource { controller.addUserScript(script) }
        }
    }

    /// The `<select>` menu route, once `install(on:)` has run.
    public private(set) static var menuRoute: MenuRoute?

    /// Menus the app-side layer has stopped since launch, by either layer.
    public static var suppressedMenuCount: Int {
        PopupMenuGate.suppressedMenuCount + trackingCancellations
    }

    /// Menus the safety net canceled after they began tracking. Each one was on screen for at
    /// least a frame, so anything above zero is a bug in the refusal above it.
    public static var safetyNetCancellationCount: Int { trackingCancellations }

    /// Why a hidden session must not click a `<select>`, or nil when the menu gate is in place.
    /// It reads the live SPI registry, so a degraded run (a stubbed selector, a failed route)
    /// refuses even if the gate was installed before it degraded. `PickerRefusal` turns the
    /// text into the engine's capability error.
    public static var menuRefusalDetail: String? { menuRefusalDetail(in: .processWide) }

    /// `menuRefusalDetail` for `webView`, judged in the SPI view it carries (`SPIFeatures.of`): an engine whose view lacks
    /// the gate refuses, as a process without it does.
    public static func menuRefusalDetail(for webView: WKWebView) -> String? {
        menuRefusalDetail(in: SPIFeatures.of(webView))
    }

    private static func menuRefusalDetail(in features: SPIFeatures) -> String? {
        guard menuRoute != .menuGate || !features.isUsable(.popupMenuGate) else { return nil }
        return "\(SPIFeature.popupMenuGate.rawValue) is unavailable, so a <select> menu in a hidden session would "
            + "open on your screen and Offstage refuses to click it. Set the value with a script and "
            + "dispatch input and change events instead"
    }

    /// Color popovers swallowed since launch.
    public static var suppressedPopoverCount: Int { PopoverGate.suppressedPopoverCount }

    /// Picker windows `HostWindow` refused to attach since launch.
    public private(set) static var refusedChildWindows = 0

    /// True while `webView` is hidden from the person: installed and not revealed (`setRevealed(_:for:)`). The NSEvent route
    /// sends only to a hidden web view's host window (ofs-5uz.3).
    public static func isHidden(_ webView: WKWebView) -> Bool {
        hiddenWebViews.contains(webView)
    }

    /// True when every web view `window` holds is hidden from the person (true for a window with none). A session window
    /// holds several (ofs-ml8.2): the NSEvent route sends to none while any of them is revealed.
    public static func everyWebViewIsHidden(in window: NSWindow) -> Bool {
        webViews(in: window).allSatisfy(hiddenWebViews.contains)
    }

    /// The web views directly in `window`'s content: the content view itself, or its subviews (a session window's stage).
    static func webViews(in window: NSWindow) -> [WKWebView] {
        guard let content = window.contentView else { return [] }
        if let webView = content as? WKWebView { return [webView] }
        return content.subviews.compactMap { $0 as? WKWebView }
    }

    /// True when `view` belongs to a hidden session: it is, or sits inside, a hidden web view,
    /// or it is in the same window as one.
    public static func isHiddenSessionView(_ view: NSView) -> Bool {
        hiddenSessionWebView(for: view) != nil
    }

    /// The hidden session's web view `view` belongs to: the web view itself or one it sits inside, else the hidden web view
    /// in its window. Nil when it belongs to none.
    public static func hiddenSessionWebView(for view: NSView) -> WKWebView? {
        var candidate: NSView? = view
        while let current = candidate {
            if let webView = current as? WKWebView, hiddenWebViews.contains(webView) { return webView }
            candidate = current.superview
        }
        if let window = view.window { return hiddenWebView(in: window) }
        return nil
    }

    // MARK: App-side gates

    private static let hiddenWebViews = NSHashTable<WKWebView>.weakObjects()
    /// The views revealed to the person now (ofs-ml8.3).
    private static let revealedWebViews = NSHashTable<WKWebView>.weakObjects()
    private static var trackingObserver: NSObjectProtocol?
    private static var trackingCancellations = 0

    /// The hidden web view `window` hosts, if any. A session window holds several (ofs-ml8.2), and what asks through the
    /// window (a child window, a view outside every web view) does not say which: the one whose page has the window's first
    /// responder, else the frontmost one, the view the window shows.
    fileprivate static func hiddenWebView(in window: NSWindow) -> WKWebView? {
        let hidden = hiddenWebViews.allObjects.filter { $0.window === window }
        guard hidden.count > 1 else { return hidden.first }
        var responder = window.firstResponder as? NSView
        while let current = responder {
            if let webView = current as? WKWebView, hidden.contains(webView) { return webView }
            responder = current.superview
        }
        let order = webViews(in: window)
        return hidden.max { (order.firstIndex(of: $0) ?? -1) < (order.firstIndex(of: $1) ?? -1) }
    }

    /// WebKit anchors the color popover to a color well it adds to the web view's window, or
    /// leaves in no window at all when the web view has none. A claimed popover is swallowed, so it is reported here,
    /// with its web view when the anchor names one.
    private static func isHiddenSessionPopoverAnchor(_ view: NSView) -> Bool {
        // WebKit anchors the color popover to its color well, and the validation bubble to the web view.
        let kind: Picker = view is NSColorWell ? .color : .validationBubble
        if let webView = hiddenSessionWebView(for: view) {
            report(kind, by: .popoverGate, webView: webView)
            return true
        }
        guard view.window == nil, view is NSColorWell else { return false }
        report(.color, by: .popoverGate, webView: nil)
        return true
    }

    /// The menu gate's predicate: a claimed menu is swallowed, so it is reported here, with its web view.
    private static func suppressesMenu(for view: NSView) -> Bool {
        guard let webView = hiddenSessionWebView(for: view) else { return false }
        report(.selectMenu, by: .menuGate, webView: webView)
        return true
    }

    private static func installAppSideGates() -> MenuRoute {
        if let menuRoute { return menuRoute }
        PopoverGate.install(suppressingPopoversFor: isHiddenSessionPopoverAnchor)
        let route: MenuRoute
        do {
            try PopupMenuGate.install(suppressingMenusFor: suppressesMenu)
            route = .menuGate
        } catch {
            route = .unavailable
        }
        // Installed on every route: with the gate it never fires, without it it is the last net.
        installTrackingCancellation()
        menuRoute = route
        return route
    }

    /// Safety net: cancels a WebKit popup menu as it begins tracking. It may be drawn for a
    /// frame first, which is why it is never a route. A WebKit select menu is recognized by
    /// the plain anchor view WebKit adds to the web view for as long as the menu is up, and by
    /// the popup cell's menu having automatic item enabling turned off.
    private static func installTrackingCancellation() {
        trackingObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
        ) { notification in
            // Menus begin tracking on the main thread, where the notification is posted.
            nonisolated(unsafe) let menu = notification.object as? NSMenu
            MainActor.assumeIsolated { cancelIfHiddenSessionMenu(menu) }
        }
    }

    private static func cancelIfHiddenSessionMenu(_ menu: NSMenu?) {
        guard let menu, !menu.autoenablesItems, hiddenWebViewHasPopupAnchor() else { return }
        menu.cancelTrackingWithoutAnimation()
        trackingCancellations += 1
    }

    private static func hiddenWebViewHasPopupAnchor() -> Bool {
        hiddenWebViews.allObjects.contains { webView in
            webView.subviews.contains { type(of: $0) == NSView.self }
        }
    }
}

/// The page guard's source and its user script. Kept apart from the installer so the fixture
/// driver compiles the very same script (harness/fixtures/build-driver.zsh).
enum PopupGuardScript {
    /// The guard's state object in its content world: `{ enabled, blocked }`.
    static let stateName = "__offstagePopupGuard"

    /// The message handler, in the guard's world only, that hears which picker the guard stopped (ofs-5uz.15).
    static let messageName = "offstagePopupGuard"

    @MainActor
    static func userScript(in world: WKContentWorld) -> WKUserScript {
        WKUserScript(source: ScriptSourceTap.sent(source), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }

    /// Capture listeners on the window, added before any page script runs, so a page listener
    /// cannot stop the event first. WebKit only opens a picker from a trusted event's default
    /// action (HTMLSelectElement::menuListDefaultEventHandler, the input types' DOMActivate
    /// handlers, TextFieldInputType::handleClickEvent), and a canceled event has none.
    static let source = """
        (() => {
          'use strict';
          const state = { enabled: true, blocked: 0 };
          Object.defineProperty(globalThis, '\(stateName)', { value: state });
          const dateTypes = new Set(['date', 'time', 'datetime-local', 'month', 'week']);
          const pickerTypes = new Set([...dateTypes, 'color']);
          const menuKeys = new Set(['ArrowDown', 'ArrowUp', 'Down', 'Up', ' ', 'Spacebar']);
          const innermost = event => event.composedPath()[0] || event.target;
          const isMenuList = el => el && el.tagName === 'SELECT' && !el.multiple && el.size <= 1
            && getComputedStyle(el).appearance !== 'base-select';
          const isInput = (el, types) => el && el.tagName === 'INPUT' && types.has(el.type);
          const block = event => { event.preventDefault(); state.blocked += 1; };
          // Tells the app which picker was stopped (ofs-5uz.15). The handler exists only in this world, so page scripts
          // cannot see or post to it; without one (the fixture driver) nothing is sent.
          const report = kind => { try { globalThis.webkit?.messageHandlers?.\(messageName)?.postMessage(kind); } catch (e) {} };
          addEventListener('mousedown', event => {
            if (!state.enabled || !event.isTrusted || event.button !== 0) return;
            const el = innermost(event);
            if (!isMenuList(el)) return;
            block(event);
            report('select');
            if (el.getRootNode().activeElement !== el) el.focus({ preventScroll: true });
          }, true);
          // A date field opens its picker on Space in any key event, keyup included. One key press is reported once.
          const guardKeys = event => {
            if (!state.enabled || !event.isTrusted) return;
            const el = innermost(event);
            const menu = isMenuList(el);
            const opens = menu ? menuKeys.has(event.key) : isInput(el, dateTypes) && event.key === ' ';
            if (!opens) return;
            block(event);
            if (event.type === 'keydown') report(menu ? 'select' : 'date');
          };
          for (const type of ['keydown', 'keypress', 'keyup']) addEventListener(type, guardKeys, true);
          addEventListener('DOMActivate', event => {
            const el = innermost(event);
            if (!state.enabled || !isInput(el, pickerTypes)) return;
            block(event);
            report(el.type === 'color' ? 'color' : 'date');
          }, true);
          addEventListener('click', event => {
            const el = innermost(event);
            if (!state.enabled || !el || el.tagName !== 'INPUT' || !el.list) return;
            block(event);
            report('datalist');
          }, true);
        })();
        """
}
