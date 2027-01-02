import AppKit
import ObjectiveC
import Synchronization

/// The test process's own guard against a real clipboard write (ofs-vhe.32), independent of the product's
/// `PasteboardGate`: it replaces the public `NSPasteboard` write methods before the product's gate exists, so it sits
/// below the gate, at the lowest layer public API reaches in this process (below it are only AppKit's private
/// primitives and the pasteboard server). A write that reaches a system pasteboard instance (general, Find, font, ruler)
/// is dropped here and recorded in `caught`, and every test fails on a nonzero count.
///
/// **What it can see.** It is independent of the gate in code, not in coverage. It wraps the same selectors, and the
/// gate's backstop, wrapped around it, drops a write on a system instance without calling through, so for those
/// selectors the net fires only if the gate's replacement is missing (a selector the gate could not find, or no gate).
/// A write the backstop drops fails the test through `PasteboardGate.blockedWriteCount` instead (`Untouched`). So every
/// write from this process through a public write method that reaches a system pasteboard instance fails the test, by
/// the backstop or by the net.
///
/// The change counts come from the pasteboard server, so they move for a write by any path, public or private, in any
/// process, and the person's copying during a run moves them too. Their contents are never read (that would bring the
/// person's copied text into the test process, and a program's read of the general pasteboard can make the system ask the
/// person to allow it), so nothing tells those writers apart: a change neither the net nor the backstop caught is
/// recorded as another process's and does not fail the test (ofs-kww). The one write that can hide there is one from this
/// process below the public write methods (AppKit's private primitives); WebKit writes through the public methods.
///
/// It keeps the system pasteboard instances it found before the gate went in, to read their change counts (metadata
/// only: nothing here reads a pasteboard's contents).
enum ClipboardSafetyNet {
    /// True once installed. Touch it before anything makes a web view.
    static let isInstalled: Bool = install()

    /// Whether the net went in before the product's gate, as it must to sit below it.
    nonisolated(unsafe) private(set) static var wentInFirst = false

    /// Writes the net dropped: "selector on pasteboard name".
    static var caught: [String] { caughtWrites.withLock { $0 } }

    /// The change counts of the real general and Find pasteboards.
    static var changeCounts: ChangeCounts {
        ChangeCounts(general: realGeneral?.changeCount ?? -1, find: realFind?.changeCount ?? -1)
    }

    struct ChangeCounts: Equatable, CustomStringConvertible {
        let general: Int
        let find: Int
        var description: String { "general \(general), find \(find)" }
    }

    private static let caughtWrites = Mutex<[String]>([])
    nonisolated(unsafe) private static var realGeneral: NSPasteboard?
    nonisolated(unsafe) private static var realFind: NSPasteboard?
    private static let systemNames: Set<String> = [
        NSPasteboard.Name.general.rawValue, NSPasteboard.Name.find.rawValue,
        NSPasteboard.Name.font.rawValue, NSPasteboard.Name.ruler.rawValue,
    ]

    private static func install() -> Bool {
        // Before the product's gate, so these are the system instances. The gate replaces the class methods the
        // product uses to get them; the net replaces only instance methods.
        wentInFirst = NSPasteboard(name: .general).name == .general
        realGeneral = NSPasteboard(name: .general)
        realFind = NSPasteboard(name: .find)
        replaceWriteMethods()
        return true
    }

    private static func isSystem(_ receiver: AnyObject, _ selector: Selector) -> Bool {
        guard let pasteboard = receiver as? NSPasteboard, systemNames.contains(pasteboard.name.rawValue) else { return false }
        caughtWrites.withLock { $0.append("\(NSStringFromSelector(selector)) on \(pasteboard.name.rawValue)") }
        return true
    }

    private static func method(_ selector: Selector) -> Method? {
        class_getInstanceMethod(NSPasteboard.self, selector)
    }

    private static func replaceWriteMethods() {
        typealias NoArgument = @convention(c) (AnyObject, Selector) -> Int
        typealias TypesOwner = @convention(c) (AnyObject, Selector, NSArray?, AnyObject?) -> Int
        typealias Options = @convention(c) (AnyObject, Selector, UInt) -> Int
        typealias ObjectForType = @convention(c) (AnyObject, Selector, AnyObject?, NSString?) -> Bool
        typealias OneObject = @convention(c) (AnyObject, Selector, AnyObject?) -> Bool
        typealias ProviderTypes = @convention(c) (AnyObject, Selector, AnyObject?, NSArray?) -> Bool

        let clear = #selector(NSPasteboard.clearContents)
        if let found = method(clear) {
            let original = unsafeBitCast(method_getImplementation(found), to: NoArgument.self)
            let replacement: @convention(block) (AnyObject) -> Int = { receiver in
                isSystem(receiver, clear) ? 0 : original(receiver, clear)
            }
            method_setImplementation(found, imp_implementationWithBlock(replacement))
        }
        for selector in [#selector(NSPasteboard.declareTypes(_:owner:)), #selector(NSPasteboard.addTypes(_:owner:))] {
            guard let found = method(selector) else { continue }
            let original = unsafeBitCast(method_getImplementation(found), to: TypesOwner.self)
            let replacement: @convention(block) (AnyObject, NSArray?, AnyObject?) -> Int = { receiver, types, owner in
                isSystem(receiver, selector) ? 0 : original(receiver, selector, types, owner)
            }
            method_setImplementation(found, imp_implementationWithBlock(replacement))
        }
        let prepare = #selector(NSPasteboard.prepareForNewContents(with:))
        if let found = method(prepare) {
            let original = unsafeBitCast(method_getImplementation(found), to: Options.self)
            let replacement: @convention(block) (AnyObject, UInt) -> Int = { receiver, options in
                isSystem(receiver, prepare) ? 0 : original(receiver, prepare, options)
            }
            method_setImplementation(found, imp_implementationWithBlock(replacement))
        }
        for selector in [#selector(NSPasteboard.setData(_:forType:)), #selector(NSPasteboard.setString(_:forType:)),
                         #selector(NSPasteboard.setPropertyList(_:forType:))] {
            guard let found = method(selector) else { continue }
            let original = unsafeBitCast(method_getImplementation(found), to: ObjectForType.self)
            let replacement: @convention(block) (AnyObject, AnyObject?, NSString?) -> Bool = { receiver, object, type in
                isSystem(receiver, selector) ? false : original(receiver, selector, object, type)
            }
            method_setImplementation(found, imp_implementationWithBlock(replacement))
        }
        for selector in [#selector(NSPasteboard.writeObjects(_:)), #selector(NSPasteboard.writeFileContents(_:)),
                         #selector(NSPasteboard.write(_:))] {
            guard let found = method(selector) else { continue }
            let original = unsafeBitCast(method_getImplementation(found), to: OneObject.self)
            let replacement: @convention(block) (AnyObject, AnyObject?) -> Bool = { receiver, object in
                isSystem(receiver, selector) ? false : original(receiver, selector, object)
            }
            method_setImplementation(found, imp_implementationWithBlock(replacement))
        }
        // NSPasteboard implements setDataProvider:forTypes: without declaring it (NSPasteboardItem declares it): wrapped
        // only when present, like the product's gate does.
        let provider = NSSelectorFromString("setDataProvider:forTypes:")
        if let found = method(provider) {
            let original = unsafeBitCast(method_getImplementation(found), to: ProviderTypes.self)
            let replacement: @convention(block) (AnyObject, AnyObject?, NSArray?) -> Bool = { receiver, object, types in
                isSystem(receiver, provider) ? false : original(receiver, provider, object, types)
            }
            method_setImplementation(found, imp_implementationWithBlock(replacement))
        }
    }
}
