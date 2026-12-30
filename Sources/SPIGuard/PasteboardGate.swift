import AppKit
import ObjectiveC
import os
import Synchronization

/// Keeps every write a page makes to a system pasteboard inside Offstage (ofs-vhe.32; docs/architecture.md, "Clipboard").
///
/// A page cannot reach the pasteboard server itself: WebKit's WebContent sandbox denies the lookup of
/// `com.apple.pasteboard.1`. Every copy, cut, `navigator.clipboard` write and Find-pasteboard write is a synchronous message
/// to `WebPasteboardProxy` in this process, which writes through WebCore's `PlatformPasteboard(name)`, and that gets its
/// `NSPasteboard` from `+pasteboardWithName:`. So this gate:
///
/// 1. **Redirects.** `+pasteboardWithName:` and `+generalPasteboard` return a private pasteboard (`+pasteboardWithUniqueName`,
///    one per board) for the general, Find, font and ruler names. WebKit writes there, the page sees success, and the
///    system pasteboards never change.
/// 2. **Signals.** The public `NSPasteboard` write methods are replaced once per process. On a private pasteboard each
///    calls the original and tells `observer` (`Event`), so the engine can attribute the write and read it back.
/// 3. **Backstops.** On an instance that is still a system pasteboard (a reference cached before the redirect, a path
///    that bypasses `+pasteboardWithName:`) the write is dropped and reported as false or 0, counted, logged and listed
///    in `problems`, so the menubar shows it.
///
/// Every method it replaces is public API, apart from `setDataProvider:forTypes:`, which NSPasteboard implements without
/// declaring it (NSPasteboardItem declares it) and which is replaced only when present. Only the replacement is unusual,
/// and only SPIGuard may change method implementations. Nothing here reads or writes a system pasteboard: the install checks the redirect by identity, and
/// the backstop never calls through.
///
/// **The person's own editing (ofs-fs8).** One deliberate way through: `forPersonEditing(_:)`, which the text fields of
/// Offstage's own windows wrap around a copy, cut or paste the person gave (HostShell's `PersonFieldEditor`). While it
/// runs, on the main thread only, the general pasteboard is the system's again, and writes to it pass; the Find, font and
/// ruler names stay redirected. No page can write inside it: every page write is a message WebKit handles on the main
/// thread, and the scope holds the main thread for one synchronous editing command. M7 adds another way for a session a
/// person has taken over (`ClipboardPolicy`).
public enum PasteboardGate {
    /// The system pasteboards the gate keeps pages away from.
    public enum Board: String, Sendable, Equatable, CaseIterable, Codable {
        case general, find, font, ruler

        /// The system pasteboard's name.
        public var systemName: NSPasteboard.Name {
            switch self {
            case .general: .general
            case .find: .find
            case .font: .font
            case .ruler: .ruler
            }
        }

        /// The board a system pasteboard name stands for; nil for any other name.
        public init?(systemName: String) {
            guard let board = Self.allCases.first(where: { $0.systemName.rawValue == systemName }) else { return nil }
            self = board
        }
    }

    /// Whether the gate is in place.
    public struct Status: Sendable, Equatable, Codable {
        public enum State: String, Sendable, Codable {
            /// `install()` has not run: no web view exists yet.
            case notInstalled
            /// Every system name is redirected and every write method replaced.
            case protecting
            /// Something could not be replaced or the redirect did not take: pages could reach the system clipboard,
            /// so the engine opens no pages (fail closed).
            case failed
        }

        public let state: State
        public let detail: String

        public init(state: State, detail: String) {
            self.state = state
            self.detail = detail
        }

        public var isProtecting: Bool { state == .protecting }
    }

    /// What happened on a private pasteboard. Sent on the main thread, synchronously inside the write.
    public enum Event: Sendable, Equatable {
        /// A write is about to replace the board's contents (`clearContents`, `declareTypes:owner:`,
        /// `prepareForNewContentsWithOptions:`): the last chance to read what it held.
        case willReset(Board)
        /// A write on the board finished.
        case didWrite(Board)
    }

    public typealias Observer = @MainActor (Event) -> Void

    /// Told of every page write to a private pasteboard: the engine's clipboard capture.
    @MainActor public static var observer: Observer?

    /// Installs the gate once per process and returns its status; later calls return the same status. Call it before
    /// any web view exists (`WebViewFactory` does, and the app at launch).
    @MainActor @discardableResult
    public static func install() -> Status {
        let current = status
        guard current.state == .notInstalled else { return current }
        let result = performInstall()
        state.withLock { $0.status = result }
        if !result.isProtecting { log.error("clipboard gate failed: \(result.detail, privacy: .public)") }
        return result
    }

    /// The gate's status now.
    public static var status: Status { state.withLock { $0.status } }

    /// What is wrong, for the menubar: the gate failed, or its backstop caught a write the redirect missed.
    public static var problems: [String] {
        state.withLock { state in
            var problems: [String] = []
            if state.status.state == .failed { problems.append("the clipboard gate is not in place (\(state.status.detail))") }
            if state.blockedCount > 0 {
                problems.append("the clipboard gate's backstop dropped \(state.blockedCount) write\(state.blockedCount == 1 ? "" : "s") that missed its redirect")
            }
            return problems
        }
    }

    /// Writes the backstop dropped since launch: writes that reached a system pasteboard instance. Zero unless something
    /// bypassed the redirect.
    public static var blockedWriteCount: Int { state.withLock { $0.blockedCount } }

    /// The last few dropped writes, as "selector on pasteboard name".
    public static var recentBlockedWrites: [String] { state.withLock { $0.recentBlocked } }

    /// The private pasteboard that stands in for `board`; nil before a successful install.
    @MainActor public static func captureBoard(_ board: Board) -> NSPasteboard? {
        captures?.boards[board]
    }

    /// Empties `board`'s private pasteboard without telling the observer: the engine does this once it has read a write,
    /// so no other session's page can read it back.
    @MainActor public static func clearCaptureBoard(_ board: Board) {
        guard let pasteboard = captures?.boards[board] else { return }
        state.withLock { $0.clearing += 1 }
        defer { state.withLock { $0.clearing -= 1 } }
        pasteboard.clearContents()
    }

    // MARK: The person's own editing

    /// Runs `body`, one editing command a person gave in a text field of Offstage's own windows (copy, cut, paste, or the
    /// check of whether one is possible), with the general pasteboard handed back to them: a copy reaches the system
    /// clipboard and a paste reads it, as in any Mac app. It is the person's own action in their own window, so it is
    /// not a page's write and is never captured for an agent.
    ///
    /// Only the main thread sees the change, and only until `body` returns: `+generalPasteboard` and
    /// `+pasteboardWithName:` give the system general pasteboard (or `personEditingStandIn`), and writes to it pass the
    /// backstop. The Find, font and ruler names stay redirected. A write that reaches one of the private pasteboards
    /// meanwhile is dropped and counted as a backstop drop, so a person's text can never land where the engine reads a
    /// page's write. Nothing else may call this: a page's write, an agent's action and Offstage's own code outside the
    /// person's text fields stay behind the gate.
    @MainActor
    public static func forPersonEditing<Result>(_ body: () throws -> Result) rethrows -> Result {
        state.withLock { $0.personEditing += 1 }
        defer { state.withLock { $0.personEditing -= 1 } }
        return try body()
    }

    /// True while `forPersonEditing(_:)` runs, on the main thread; false on every other thread.
    public static var isPersonEditing: Bool {
        Thread.isMainThread && state.withLock { $0.personEditing > 0 }
    }

    /// Tests only: a pasteboard that stands in for the system general pasteboard. `forPersonEditing(_:)` hands it out in
    /// place of the system one, and the gate treats it exactly as it treats the system one: outside the scope a write to
    /// it is dropped by the backstop. Nil (the default) is the system general pasteboard. Set it before the first
    /// person's edit of a test, so a test never touches the person's clipboard.
    public static var personEditingStandIn: NSPasteboard.Name? {
        get { state.withLock { $0.personStandIn }.map { NSPasteboard.Name(rawValue: $0) } }
        set { state.withLock { $0.personStandIn = newValue?.rawValue } }
    }

    /// The general pasteboard's name for a person's edit running on this thread now: the stand-in's or the system's.
    /// Nil outside `forPersonEditing(_:)` and off the main thread.
    private static func personGeneralName() -> String? {
        guard Thread.isMainThread else { return nil }
        return state.withLock { $0.personEditing > 0 ? ($0.personStandIn ?? Board.general.systemName.rawValue) : nil }
    }

    // MARK: State

    private struct State {
        var status = Status(state: .notInstalled, detail: "not installed: no web view has been made")
        var captureNames: [String: Board] = [:]
        var blockedCount = 0
        var recentBlocked: [String] = []
        var clearing = 0
        /// Open `forPersonEditing(_:)` calls (main thread only).
        var personEditing = 0
        /// `personEditingStandIn`'s name.
        var personStandIn: String?
    }

    private static let state = Mutex(State())
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SPIGuard", category: "clipboard")

    /// The private pasteboards, set once on the main thread before any method is replaced and never changed.
    private final class CaptureBoards: @unchecked Sendable {
        let boards: [Board: NSPasteboard]
        init(_ boards: [Board: NSPasteboard]) { self.boards = boards }
    }

    nonisolated(unsafe) private static var captures: CaptureBoards?

    // MARK: Install

    @MainActor
    private static func performInstall() -> Status {
        var boards: [Board: NSPasteboard] = [:]
        for board in Board.allCases { boards[board] = NSPasteboard.withUniqueName() }
        let names = Dictionary(boards.map { ($0.value.name.rawValue, $0.key) }, uniquingKeysWith: { first, _ in first })
        guard names.count == Board.allCases.count, !names.keys.contains(where: { Board(systemName: $0) != nil }) else {
            return Status(state: .failed, detail: "the private pasteboards did not get unique names")
        }
        captures = CaptureBoards(boards)
        state.withLock { $0.captureNames = names }

        // The backstop and the signal first, so no write slips between the redirect and them.
        replaceWriteMethods()
        var missing: [String] = []
        if !replaceNamedFactory() { missing.append("+[NSPasteboard pasteboardWithName:]") }
        if !replaceGeneralGetter() { missing.append("+[NSPasteboard generalPasteboard]") }
        guard missing.isEmpty else { return Status(state: .failed, detail: "missing \(missing.joined(separator: ", "))") }

        // By identity only: nothing is read from or written to any pasteboard here.
        for board in Board.allCases where NSPasteboard(name: board.systemName) !== boards[board] {
            return Status(state: .failed, detail: "NSPasteboard(name: .\(board.rawValue)) still returns the system pasteboard")
        }
        guard NSPasteboard.general === boards[.general] else {
            return Status(state: .failed, detail: "NSPasteboard.general still returns the system pasteboard")
        }
        return Status(state: .protecting, detail: "general, find, font and ruler redirected to private pasteboards; \(writeSelectors.count) write methods watched")
    }

    // MARK: The redirect

    private typealias NamedFactory = @convention(c) (AnyObject, Selector, NSString?) -> NSPasteboard?
    private typealias GeneralGetter = @convention(c) (AnyObject, Selector) -> NSPasteboard?

    /// The general name inside a person's edit gives the system general pasteboard (or the stand-in), by the original
    /// factory; every other system name, and the general name otherwise, gives its private pasteboard.
    private static func replaceNamedFactory() -> Bool {
        let selector = NSSelectorFromString("pasteboardWithName:")
        guard let method = class_getClassMethod(NSPasteboard.self, selector) else { return false }
        let original = unsafeBitCast(method_getImplementation(method), to: NamedFactory.self)
        let replacement: @convention(block) (AnyObject, NSString?) -> NSPasteboard? = { receiver, name in
            if let name, let board = Board(systemName: name as String) {
                if board == .general, let person = personGeneralName() { return original(receiver, selector, person as NSString) }
                if let capture = captures?.boards[board] { return capture }
            }
            return original(receiver, selector, name)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        return true
    }

    private static func replaceGeneralGetter() -> Bool {
        let selector = NSSelectorFromString("generalPasteboard")
        guard let method = class_getClassMethod(NSPasteboard.self, selector) else { return false }
        let original = unsafeBitCast(method_getImplementation(method), to: GeneralGetter.self)
        let replacement: @convention(block) (AnyObject) -> NSPasteboard? = { receiver in
            if let person = personGeneralName() {
                // A stand-in's name is no system name, so the replaced factory passes it to the original.
                return person == Board.general.systemName.rawValue ? original(receiver, selector) : NSPasteboard(name: NSPasteboard.Name(person))
            }
            return captures?.boards[.general] ?? original(receiver, selector)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
        return true
    }

    // MARK: The write methods

    /// Every public `NSPasteboard` method that changes a pasteboard's contents. The first three replace them.
    static let writeSelectors = [
        "clearContents", "declareTypes:owner:", "prepareForNewContentsWithOptions:",
        "addTypes:owner:", "setData:forType:", "setString:forType:", "setPropertyList:forType:", "writeObjects:",
        "setDataProvider:forTypes:", "writeFileContents:", "writeFileWrapper:",
    ]

    private enum Route {
        /// Not a system pasteboard and not ours (an app pasteboard, the drag pasteboard), or the general pasteboard
        /// inside a person's edit.
        case pass
        case capture(Board)
        case block
    }

    /// A private pasteboard's write is captured, except inside a person's edit, where it is dropped (a person's text
    /// never goes where the engine reads a page's). The system general pasteboard (or the stand-in) passes inside a
    /// person's edit; any other system pasteboard, and the general one otherwise, is dropped.
    private static func route(of receiver: AnyObject, _ selector: Selector) -> Route {
        guard let pasteboard = receiver as? NSPasteboard else { return .pass }
        let name = pasteboard.name.rawValue
        let (capture, standIn, personEditing) = state.withLock { ($0.captureNames[name], $0.personStandIn, $0.personEditing > 0) }
        let isPersonEditing = personEditing && Thread.isMainThread
        if let board = capture {
            guard isPersonEditing else { return .capture(board) }
            return block("\(NSStringFromSelector(selector)) on \(name) during a person's edit")
        }
        let isGeneral = name == Board.general.systemName.rawValue || name == standIn
        if isGeneral, isPersonEditing { return .pass }
        guard isGeneral || Board(systemName: name) != nil else { return .pass }
        return block("\(NSStringFromSelector(selector)) on \(name)")
    }

    /// Counts, logs and lists a dropped write.
    private static func block(_ description: String) -> Route {
        state.withLock { state in
            state.blockedCount += 1
            state.recentBlocked = Array((state.recentBlocked + [description]).suffix(10))
        }
        log.error("clipboard gate backstop dropped \(description, privacy: .public)")
        return .block
    }

    private static func notify(_ event: Event) {
        guard state.withLock({ $0.clearing == 0 }) else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated { observer?(event) }
        } else if case .didWrite = event {
            DispatchQueue.main.async { MainActor.assumeIsolated { observer?(event) } }
        }
    }

    /// Runs `write` (the original) on a private pasteboard with the events around it, drops it on a system one, and
    /// runs it untouched on any other.
    private static func gate<Result>(_ receiver: AnyObject, _ selector: Selector, resets: Bool, dropped: Result,
                                     _ write: () -> Result) -> Result {
        switch route(of: receiver, selector) {
        case .pass:
            return write()
        case .block:
            return dropped
        case .capture(let board):
            if resets { notify(.willReset(board)) }
            let result = write()
            notify(.didWrite(board))
            return result
        }
    }

    private static func originalMethod(_ name: String) -> (Selector, Method)? {
        let selector = NSSelectorFromString(name)
        guard let method = class_getInstanceMethod(NSPasteboard.self, selector) else { return nil }
        return (selector, method)
    }

    /// Replaces each write method NSPasteboard has. One it lacks cannot be called, so it needs no gate.
    private static func replaceWriteMethods() {
        typealias Reset = @convention(c) (AnyObject, Selector) -> Int
        typealias TypesOwner = @convention(c) (AnyObject, Selector, NSArray?, AnyObject?) -> Int
        typealias Options = @convention(c) (AnyObject, Selector, UInt) -> Int
        typealias ObjectForType = @convention(c) (AnyObject, Selector, AnyObject?, NSString?) -> Bool
        typealias Objects = @convention(c) (AnyObject, Selector, NSArray?) -> Bool
        typealias ProviderTypes = @convention(c) (AnyObject, Selector, AnyObject?, NSArray?) -> Bool
        typealias OneObject = @convention(c) (AnyObject, Selector, AnyObject?) -> Bool

        if let (selector, method) = originalMethod("clearContents") {
            let original = unsafeBitCast(method_getImplementation(method), to: Reset.self)
            let replacement: @convention(block) (AnyObject) -> Int = { receiver in
                gate(receiver, selector, resets: true, dropped: 0) { original(receiver, selector) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        for (name, resets) in [("declareTypes:owner:", true), ("addTypes:owner:", false)] {
            guard let (selector, method) = originalMethod(name) else { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: TypesOwner.self)
            let replacement: @convention(block) (AnyObject, NSArray?, AnyObject?) -> Int = { receiver, types, owner in
                gate(receiver, selector, resets: resets, dropped: 0) { original(receiver, selector, types, owner) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        if let (selector, method) = originalMethod("prepareForNewContentsWithOptions:") {
            let original = unsafeBitCast(method_getImplementation(method), to: Options.self)
            let replacement: @convention(block) (AnyObject, UInt) -> Int = { receiver, options in
                gate(receiver, selector, resets: true, dropped: 0) { original(receiver, selector, options) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        for name in ["setData:forType:", "setString:forType:", "setPropertyList:forType:"] {
            guard let (selector, method) = originalMethod(name) else { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: ObjectForType.self)
            let replacement: @convention(block) (AnyObject, AnyObject?, NSString?) -> Bool = { receiver, object, type in
                gate(receiver, selector, resets: false, dropped: false) { original(receiver, selector, object, type) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        if let (selector, method) = originalMethod("writeObjects:") {
            let original = unsafeBitCast(method_getImplementation(method), to: Objects.self)
            let replacement: @convention(block) (AnyObject, NSArray?) -> Bool = { receiver, objects in
                gate(receiver, selector, resets: false, dropped: false) { original(receiver, selector, objects) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        if let (selector, method) = originalMethod("setDataProvider:forTypes:") {
            let original = unsafeBitCast(method_getImplementation(method), to: ProviderTypes.self)
            let replacement: @convention(block) (AnyObject, AnyObject?, NSArray?) -> Bool = { receiver, provider, types in
                gate(receiver, selector, resets: false, dropped: false) { original(receiver, selector, provider, types) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        for name in ["writeFileContents:", "writeFileWrapper:"] {
            guard let (selector, method) = originalMethod(name) else { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: OneObject.self)
            let replacement: @convention(block) (AnyObject, AnyObject?) -> Bool = { receiver, object in
                gate(receiver, selector, resets: false, dropped: false) { original(receiver, selector, object) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
    }
}
