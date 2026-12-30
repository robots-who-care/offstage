import AppKit
import ObjectiveC
import SPIGuard
import Synchronization

/// The clipboard tests' own guard against a native menu reaching the screen (ofs-vhe.34), independent of the product's
/// `DOMPasteGate`: test code that replaces AppKit's public menu entry points before the product's backstop exists, so it
/// sits below the backstop. Every menu that gets past the product to one of them is refused here, never shown, and
/// counted, and every test fails on a nonzero count:
///
/// - `+[NSMenu popUpContextMenu:withEvent:forView:]` (the call WebKit's DOM paste menu makes, `WebViewImpl.mm`) and its
///   `withFont:` variant, and `-[NSMenu popUpMenuPositioningItem:atLocation:inView:]`, the public ways to pop a menu up.
///   A refused menu's delegate is told it closed, as the product's backstop does, so a WebKit request waiting on the menu
///   is answered (denied) instead of hanging the page.
/// - Last, `NSMenu.didBeginTrackingNotification` (as `MenuWatch` in WebKitEngineTests counts it): a menu that began
///   tracking by any other path is cancelled at once and counted. It may have been drawn for a frame, which is why it is
///   only the last net.
///
/// The product's backstop, wrapped around the first layer, refuses a hidden session's menu without calling through, so
/// this net sees a menu only when the product let it pass.
///
/// One test-only mode (ofs-ml8.14, `RevealedClipboardTests`): while `chooser` is set, a context menu that reaches the first
/// layer is answered as the person choosing an item would, instead of being refused: the chooser names the item, which is
/// performed (`-[NSMenu performActionForItemAtIndex:]`, which posts the will-send notification first, as a real choice
/// does), and the delegate then hears the menu closed. Nothing is drawn either way. A chosen menu is counted apart
/// (`chosen`), not in `total`.
@MainActor
enum MenuSafetyNet {
    /// True once installed. Touch it before anything makes a web view.
    static let isInstalled: Bool = install()

    /// Whether the net went in before the product's backstop, as it must to sit below it.
    private(set) static var wentInFirst = false

    /// Menus the net refused or cancelled since it went in.
    nonisolated static var total: Int { caught.withLock { $0.count } }

    /// What it caught: "entry point: menu title for view class".
    nonisolated static var recent: [String] { caught.withLock { Array($0.suffix(10)) } }

    private nonisolated static let caught = Mutex<[String]>([])

    /// Tests only: picks the item to perform for a context menu that got past the product, or nil to refuse it as usual.
    static var chooser: (@MainActor (NSMenu, NSView?) -> Int?)?

    /// The menus the chooser answered since the net went in: "item title for view class".
    private(set) static var chosen: [String] = []
    private static var trackingObserver: NSObjectProtocol?

    private static func install() -> Bool {
        wentInFirst = DOMPasteGate.status.state == .notInstalled
        replaceContextMenu()
        replaceContextMenuWithFont()
        replacePositioningPopUp()
        trackingObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil
        ) { notification in
            // Menus begin tracking on the main thread, where the notification is posted.
            nonisolated(unsafe) let menu = notification.object as? NSMenu
            MainActor.assumeIsolated {
                menu?.cancelTrackingWithoutAnimation()
                record("tracking began", menu, nil)
            }
        }
        return true
    }

    private static func record(_ entry: String, _ menu: NSMenu?, _ view: NSView?) {
        let title = menu?.title ?? "no menu"
        let place = view.map { String(describing: type(of: $0)) } ?? "no view"
        caught.withLock { $0.append("\(entry): \"\(title)\" for \(place)") }
    }

    /// Refused: recorded, and the delegate hears the menu closed, as for a dismissed menu. AppKit pops menus up on the
    /// main thread; one from elsewhere is recorded and not touched.
    private nonisolated static func refuse(_ entry: String, _ menu: NSMenu?, _ view: NSView?) {
        guard Thread.isMainThread else {
            caught.withLock { $0.append("\(entry): off the main thread") }
            return
        }
        nonisolated(unsafe) let refused = (menu: menu, view: view)
        MainActor.assumeIsolated {
            record(entry, refused.menu, refused.view)
            if let menu = refused.menu { menu.delegate?.menuDidClose?(menu) }
        }
    }

    /// Performs the chooser's item for `menu`, if a chooser is set and names one. AppKit pops menus up on the main thread.
    private nonisolated static func choose(_ menu: NSMenu?, _ view: NSView?) -> Bool {
        guard Thread.isMainThread, let menu else { return false }
        nonisolated(unsafe) let offered = (menu: menu, view: view)
        return MainActor.assumeIsolated {
            guard let index = chooser?(offered.menu, offered.view), offered.menu.items.indices.contains(index) else { return false }
            let place = offered.view.map { String(describing: type(of: $0)) } ?? "no view"
            chosen.append("\(offered.menu.items[index].title) for \(place)")
            offered.menu.performActionForItem(at: index)
            offered.menu.delegate?.menuDidClose?(offered.menu)
            return true
        }
    }

    private static func replaceContextMenu() {
        let selector = NSSelectorFromString("popUpContextMenu:withEvent:forView:")
        guard let method = class_getClassMethod(NSMenu.self, selector) else { return }
        let replacement: @convention(block) (AnyObject, NSMenu?, NSEvent?, NSView?) -> Void = { _, menu, _, view in
            if choose(menu, view) { return }
            refuse("popUpContextMenu", menu, view)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    private static func replaceContextMenuWithFont() {
        let selector = NSSelectorFromString("popUpContextMenu:withEvent:forView:withFont:")
        guard let method = class_getClassMethod(NSMenu.self, selector) else { return }
        let replacement: @convention(block) (AnyObject, NSMenu?, NSEvent?, NSView?, NSFont?) -> Void = { _, menu, _, view, _ in
            refuse("popUpContextMenu withFont", menu, view)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    private static func replacePositioningPopUp() {
        let selector = #selector(NSMenu.popUp(positioning:at:in:))
        guard let method = class_getInstanceMethod(NSMenu.self, selector) else { return }
        let replacement: @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool = { menu, _, _, view in
            refuse("popUpMenuPositioningItem", menu, view)
            return false
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}
