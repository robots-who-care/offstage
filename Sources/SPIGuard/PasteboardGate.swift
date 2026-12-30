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
/// thread, and the scope holds the main thread for one synchronous editing command.
///
/// **A revealed page (ofs-ml8.14).** Two more named ways, for a page the person is using in a reveal window, both built on
/// that scope: `lendPersonClipboard(allowingPastesInto:count:)` copies the person's clipboard onto a private pasteboard of
/// its own (a loan board) for the duration of one paste the person gave there, and `writeToPersonClipboard(_:)` puts a
/// write the engine attributed to the revealed session alone on the system clipboard. The capture pasteboards never hold
/// the person's clipboard. See `lendPersonClipboard(allowingPastesInto:count:)` for what keeps every other page away from
/// a loan.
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
    /// so no other session's page can read it back. For the general board it also keeps the loan board's change count
    /// ahead of the general board's (`freshenLoanBoard`), so a loan rarely has to catch up.
    @MainActor public static func clearCaptureBoard(_ board: Board) {
        guard let pasteboard = captures?.boards[board] else { return }
        state.withLock { $0.clearing += 1 }
        defer { state.withLock { $0.clearing -= 1 } }
        pasteboard.clearContents()
        if board == .general, state.withLock({ $0.loan == nil }) { _ = freshenLoanBoard(limit: 64) }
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
    /// page's write. Nothing else may call this, beside the gate's own entries for a revealed page
    /// (`lendPersonClipboard(allowingPastesInto:count:)`, `writeToPersonClipboard(_:)`): a page's write, an agent's action
    /// and Offstage's own code outside the person's text fields stay behind the gate.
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

    // MARK: A revealed page's paste and copy (ofs-ml8.14)

    /// One loan of the person's clipboard to a paste they gave in a revealed page (`lendPersonClipboard(allowingPastesInto:count:)`).
    /// End it once the paste is over; ending it again, or after the gate ended the loan itself, does nothing.
    @MainActor
    public final class PersonClipboardLoan {
        let serial: Int
        private var ended = false

        init(serial: Int) { self.serial = serial }

        /// Gives the loan back: when no other holder of the same loan is left, the loan board is emptied and the general
        /// name goes back to the capture board.
        public func end() {
            guard !ended else { return }
            ended = true
            PasteboardGate.release(serial)
        }

        /// True until `end()`, unless the gate ended the loan first (a page's write reached the loan board, or the
        /// reveal ended).
        public var isOpen: Bool { !ended && PasteboardGate.state.withLock { $0.loan?.serial == serial } }
    }

    /// How a loan's board gets its change count.
    public enum LoanCount: Sendable {
        /// Past every change count a page could hold for the general name (`freshenLoanBoard`): for a paste command, which
        /// WebKit grants at the moment it is sent and the page reads right after.
        case fresh
        /// Equal to the general capture board's: for a page's `navigator.clipboard.read` or `readText` the person allowed
        /// in WebKit's Paste menu. The page noted the general pasteboard's change count when it asked, before the menu,
        /// and WebKit rejects the read if the count it reads at differs, so the loan's board must stand in at that count.
        /// The board is a new one for each such loan, brought up to the count and released after.
        case matchingCapture
    }

    /// Lends the person's clipboard to one paste they gave in a page they see in a reveal window (ofs-ml8.14): the general
    /// pasteboard's items, every type, are copied (inside `forPersonEditing(_:)`, so the system clipboard or
    /// `personEditingStandIn`) onto a loan board, a private pasteboard of the gate's own, and until the loan ends
    /// `+pasteboardWithName:` and `+generalPasteboard` give the loan board for the general name on the main thread, where
    /// WebKit's pasteboard messages are handled. The caller then sends the paste (WebKit grants the revealed page's process
    /// access to the loan board's contents at that moment) and ends the loan once the paste is over.
    ///
    /// What keeps every other page away from the person's clipboard while a loan is open:
    ///
    /// - **Reads need WebKit's grant.** A web process reads a pasteboard only at a change count it wrote or was granted
    ///   (`WebPasteboardProxy`), and the paste's grant goes to the revealed page's process alone. A page cannot ask for a
    ///   grant: DOM paste requests are off in hidden views and `execCommand('paste')` is off everywhere. A `.fresh` loan
    ///   also starts at a change count no process holds, so the grant replaces WebKit's record instead of joining it.
    /// - **No other view gets a paste command.** WebKit grants access to whichever view a paste command is sent to, so
    ///   while a loan is open a paste command sent to a view that `allows` does not admit is refused before WebKit sees it
    ///   (`PasteCommandGuard`, `refusesPasteCommand(into:)`). Without that guard no loan is made.
    /// - **No write mixes with it.** A write that reaches the loan board (a page's, made while the general name pointed
    ///   there) ends the loan first, emptied, and is then made on the general capture board, where the engine captures
    ///   it as any page write. The capture boards never hold the person's clipboard.
    ///
    /// A loan asked for while one is open joins it (a key held down sends several pastes); the board is emptied when the
    /// last holder ends it. Returns nil, and lends nothing, when the gate is not protecting, the paste command guard is not
    /// in place, or the board cannot be given its change count. Main thread only; nothing else may call it.
    @MainActor
    public static func lendPersonClipboard(allowingPastesInto allows: @escaping @MainActor (NSView) -> Bool,
                                           count: LoanCount = .fresh) -> PersonClipboardLoan? {
        guard status.isProtecting, PasteCommandGuard.isInstalled, let fresh = captures?.lent,
              let general = captures?.boards[.general] else { return nil }
        // A loan open for the other kind of count is not joined: a `.fresh` paste would get the matched board's count, which
        // a hidden page's process may hold, and a matched read would get a board at no count it noted.
        let wantsMatched: Bool
        if case .matchingCapture = count { wantsMatched = true } else { wantsMatched = false }
        if state.withLock({ $0.loan.map { $0.matched != wantsMatched } ?? false }) { return nil }
        if let serial = state.withLock({ state -> Int? in
            guard var loan = state.loan else { return nil }
            loan.holders += 1
            state.loan = loan
            return loan.serial
        }) {
            return PersonClipboardLoan(serial: serial)
        }
        let board: NSPasteboard
        switch count {
        case .fresh:
            guard freshenLoanBoard(limit: freshenLimit) else {
                log.error("clipboard gate could not give the loan board a change count no page has seen, so nothing was lent")
                return nil
            }
            board = fresh
        case .matchingCapture:
            let target = general.changeCount
            let matched = NSPasteboard.withUniqueName()
            state.withLock { _ = $0.lentNames.insert(matched.name.rawValue) }
            writeLoanBoard {
                while matched.changeCount < target - 1, target - matched.changeCount <= matchedCatchUpLimit { matched.clearContents() }
            }
            guard matched.changeCount == target - 1 else {
                log.error("clipboard gate could not bring a loan board to the general pasteboard's change count, so nothing was lent")
                writeLoanBoard { matched.releaseGlobally() }
                forgetLoanName(matched)
                return nil
            }
            board = matched
        }
        let items: [NSPasteboardItem] = forPersonEditing {
            (NSPasteboard.general.pasteboardItems ?? []).map { item in
                let copy = NSPasteboardItem()
                for type in item.types {
                    if let data = item.data(forType: type) { copy.setData(data, forType: type) }
                }
                return copy
            }
        }
        writeLoanBoard {
            board.clearContents()
            if !items.isEmpty { board.writeObjects(items) }
        }
        if case .matchingCapture = count, board.changeCount != general.changeCount {
            log.error("clipboard gate's loan board missed the general pasteboard's change count, so nothing was lent")
            writeLoanBoard {
                board.clearContents()
                board.releaseGlobally()
            }
            forgetLoanName(board)
            return nil
        }
        loanAllows = allows
        matchedBoard = board === fresh ? nil : board
        let serial = state.withLock { state in
            state.loanSerial += 1
            state.loan = Loan(serial: state.loanSerial, holders: 1, matched: board !== fresh)
            state.divertingLoanWrites = false
            state.loansMade += 1
            return state.loanSerial
        }
        return PersonClipboardLoan(serial: serial)
    }

    /// Ends the open loan at once, whoever holds it (the reveal ended, so everything is private again).
    @MainActor
    public static func endPersonClipboardLoan() {
        guard state.withLock({ $0.loan != nil }) else { return }
        closeLoan()
    }

    /// True while a loan is open.
    public static var isPersonClipboardLent: Bool { state.withLock { $0.loan != nil } }

    /// Whether a paste command sent to `view` must be refused now: a loan is open and `view` is not one it admits. Counted
    /// and logged when true. `PasteCommandGuard` asks this before WebKit sees the command.
    @MainActor
    public static func refusesPasteCommand(into view: NSView?) -> Bool {
        guard state.withLock({ $0.loan != nil }) else { return false }
        if let view, loanAllows?(view) == true { return false }
        state.withLock { $0.refusedPasteCommands += 1 }
        log.notice("clipboard gate refused a paste command into a view the person is not using, while their clipboard was lent")
        return true
    }

    /// Paste commands refused since launch because a loan was open for another view.
    public static var refusedPasteCommandCount: Int { state.withLock { $0.refusedPasteCommands } }

    /// Loans ended early because a page's write reached the loan board.
    public static var abandonedLoanCount: Int { state.withLock { $0.abandonedLoans } }

    /// Loans made since launch (a loan joined while open counts once).
    public static var loansMade: Int { state.withLock { $0.loansMade } }

    /// Tests only: the `.fresh` loan board, to check what it holds during and after a loan.
    @MainActor public static var loanBoard: NSPasteboard? { captures?.lent }

    /// Tests only: the board the open loan lends, `.fresh` or `.matchingCapture`.
    @MainActor public static var openLoanBoard: NSPasteboard? { lentGeneral() }

    /// Puts `items` on the person's clipboard (inside `forPersonEditing(_:)`: the system general pasteboard, or
    /// `personEditingStandIn`), replacing what it held. The engine calls it for a write a page the person is using in a
    /// reveal window made, once it has attributed the write to that session alone (`ClipboardPolicy.personClipboard`).
    /// Nothing else may call it. Returns whether the write took.
    @MainActor @discardableResult
    public static func writeToPersonClipboard(_ items: [NSPasteboardItem]) -> Bool {
        guard status.isProtecting else { return false }
        return forPersonEditing {
            let board = NSPasteboard.general
            board.clearContents()
            return items.isEmpty || board.writeObjects(items)
        }
    }

    /// The most empty writes a `.matchingCapture` loan makes to bring its new board to the capture board's change count
    /// (about 0.2 s on the main thread); a larger gap makes no loan, and the read is rejected.
    static let matchedCatchUpLimit = 5_000

    /// The most empty writes a loan makes to catch the loan board's change count up (about 40 µs each).
    static let freshenLimit = 20_000

    /// Empties the loan board until its change count is past the general capture board's, at most `limit` times; returns
    /// whether it is past. WebKit lets a page's process read a pasteboard name at the one change count it last granted
    /// or saw written there, and every count a page could have been given for the general name is the general capture
    /// board's now or earlier (a page's write) or an earlier loan's (the loan board's count only grows). A loan seeded
    /// past both therefore starts at a count no process holds, so the paste's grant replaces WebKit's record instead of
    /// joining it, and only the revealed page's process can read the loan.
    @MainActor
    private static func freshenLoanBoard(limit: Int) -> Bool {
        guard let lent = captures?.lent, let general = captures?.boards[.general] else { return false }
        let target = general.changeCount
        var steps = 0
        writeLoanBoard {
            while lent.changeCount <= target, steps < limit {
                lent.clearContents()
                steps += 1
            }
        }
        return lent.changeCount > target
    }

    /// Runs `body`, the gate's own writes to the loan board, which pass.
    @MainActor
    private static func writeLoanBoard(_ body: () -> Void) {
        state.withLock { $0.loanBoardWrites += 1 }
        defer { state.withLock { $0.loanBoardWrites -= 1 } }
        body()
    }

    /// One holder gave `serial` back; the loan closes with its last holder.
    @MainActor
    private static func release(_ serial: Int) {
        let last = state.withLock { state -> Bool in
            guard var loan = state.loan, loan.serial == serial else { return false }
            loan.holders -= 1
            state.loan = loan.holders > 0 ? loan : nil
            return loan.holders <= 0
        }
        if last { emptyLoanBoard() }
    }

    @MainActor
    private static func closeLoan() {
        state.withLock { $0.loan = nil }
        emptyLoanBoard()
    }

    @MainActor
    private static func emptyLoanBoard() {
        loanAllows = nil
        let matched = matchedBoard
        matchedBoard = nil
        // Releasing a pasteboard empties it through the same write methods, so it runs as the gate's own write too.
        writeLoanBoard {
            captures?.lent.clearContents()
            matched?.clearContents()
            matched?.releaseGlobally()
        }
        if let matched { forgetLoanName(matched) }
    }

    /// Drops a released `.matchingCapture` board's name from the set of loan names, which would otherwise grow with every
    /// such loan.
    private static func forgetLoanName(_ board: NSPasteboard) {
        state.withLock { _ = $0.lentNames.remove(board.name.rawValue) }
    }

    /// A page's write reached the loan board: the loan ends, emptied, before the write is made elsewhere. Called inside
    /// the write, on whatever thread made it (WebKit's are on the main thread).
    private static func abandonLoan() {
        let wasOpen = state.withLock { state -> Bool in
            let open = state.loan != nil
            state.loan = nil
            if open {
                state.abandonedLoans += 1
                state.divertingLoanWrites = true
            }
            state.loanBoardWrites += 1
            return open
        }
        defer { state.withLock { $0.loanBoardWrites -= 1 } }
        captures?.lent.clearContents()
        if Thread.isMainThread { matchedBoard?.clearContents() }
        if wasOpen { log.notice("a page's write reached the loan board, so the person's paste was cut short and the write captured instead") }
    }

    /// The open loan's board, for the main thread; nil otherwise.
    private static func lentGeneral() -> NSPasteboard? {
        guard Thread.isMainThread, let loan = state.withLock({ $0.loan }) else { return nil }
        return loan.matched ? matchedBoard : captures?.lent
    }

    /// What a loan admits, set with it on the main thread.
    @MainActor private static var loanAllows: (@MainActor (NSView) -> Bool)?

    /// The open `.matchingCapture` loan's board. Read and written on the main thread only.
    nonisolated(unsafe) private static var matchedBoard: NSPasteboard?

    private struct Loan {
        let serial: Int
        var holders: Int
        /// A `.matchingCapture` loan, on `matchedBoard`.
        let matched: Bool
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
        /// The loan boards' names (ofs-ml8.14): the `.fresh` one, and every `.matchingCapture` one made.
        var lentNames: Set<String> = []
        /// The open loan of the person's clipboard, or nil.
        var loan: Loan?
        var loanSerial = 0
        var loansMade = 0
        /// The gate's own writes to the loan board in progress (seeding and emptying it), which pass.
        var loanBoardWrites = 0
        var abandonedLoans = 0
        /// A page's write ended the loan: the rest of it goes to the capture board too, until the next loan.
        var divertingLoanWrites = false
        var refusedPasteCommands = 0
    }

    private static let state = Mutex(State())
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SPIGuard", category: "clipboard")

    /// The private pasteboards, set once on the main thread before any method is replaced and never changed: one capture
    /// board per system board, and the loan board (ofs-ml8.14), which holds the person's clipboard during a paste they
    /// gave in a revealed page and nothing else.
    private final class CaptureBoards: @unchecked Sendable {
        let boards: [Board: NSPasteboard]
        let lent: NSPasteboard
        init(_ boards: [Board: NSPasteboard], lent: NSPasteboard) {
            self.boards = boards
            self.lent = lent
        }
    }

    nonisolated(unsafe) private static var captures: CaptureBoards?

    // MARK: Install

    @MainActor
    private static func performInstall() -> Status {
        var boards: [Board: NSPasteboard] = [:]
        for board in Board.allCases { boards[board] = NSPasteboard.withUniqueName() }
        let lent = NSPasteboard.withUniqueName()
        let names = Dictionary(boards.map { ($0.value.name.rawValue, $0.key) }, uniquingKeysWith: { first, _ in first })
        guard names.count == Board.allCases.count, !names.keys.contains(where: { Board(systemName: $0) != nil }),
              names[lent.name.rawValue] == nil, Board(systemName: lent.name.rawValue) == nil else {
            return Status(state: .failed, detail: "the private pasteboards did not get unique names")
        }
        // A `.matchingCapture` loan board reaches the general capture board's change count from below, through at least one
        // emptying, so that count starts above zero (ofs-ml8.14).
        boards[.general]?.clearContents()
        captures = CaptureBoards(boards, lent: lent)
        state.withLock {
            $0.captureNames = names
            $0.lentNames = [lent.name.rawValue]
        }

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
        // The person's paste in a revealed page needs it (ofs-ml8.14); without it no loan is made, and nothing else changes.
        let pasteGuard = PasteCommandGuard.install()
        let pasteDetail = pasteGuard.isEmpty ? "no paste command guard, so no person's paste in a revealed page"
            : "paste commands guarded (\(pasteGuard.count) selectors)"
        return Status(state: .protecting, detail: "general, find, font and ruler redirected to private pasteboards; \(writeSelectors.count) write methods watched; \(pasteDetail)")
    }

    // MARK: The redirect

    private typealias NamedFactory = @convention(c) (AnyObject, Selector, NSString?) -> NSPasteboard?
    private typealias GeneralGetter = @convention(c) (AnyObject, Selector) -> NSPasteboard?

    /// The general name inside a person's edit gives the system general pasteboard (or the stand-in), by the original
    /// factory, and on the main thread during a loan the loan board; every other system name, and the general name
    /// otherwise, gives its private pasteboard.
    private static func replaceNamedFactory() -> Bool {
        let selector = NSSelectorFromString("pasteboardWithName:")
        guard let method = class_getClassMethod(NSPasteboard.self, selector) else { return false }
        let original = unsafeBitCast(method_getImplementation(method), to: NamedFactory.self)
        let replacement: @convention(block) (AnyObject, NSString?) -> NSPasteboard? = { receiver, name in
            if let name, let board = Board(systemName: name as String) {
                if board == .general, let person = personGeneralName() { return original(receiver, selector, person as NSString) }
                if board == .general, let lent = lentGeneral() { return lent }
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
            if let lent = lentGeneral() { return lent }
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
        /// inside a person's edit, or the gate's own write to the loan board.
        case pass
        case capture(Board)
        /// A page's write that reached the loan board: made on the board's capture board instead, and captured there.
        case divert(Board)
        case block
    }

    /// A private pasteboard's write is captured, except inside a person's edit, where it is dropped (a person's text
    /// never goes where the engine reads a page's). A page's write to the loan board ends the loan and is made on the
    /// general capture board instead. The system general pasteboard (or the stand-in) passes inside a person's edit; any
    /// other system pasteboard, and the general one otherwise, is dropped.
    private static func route(of receiver: AnyObject, _ selector: Selector) -> Route {
        guard let pasteboard = receiver as? NSPasteboard else { return .pass }
        let name = pasteboard.name.rawValue
        let (capture, standIn, personEditing, isLent, ownLoanWrite, loanState) = state.withLock {
            ($0.captureNames[name], $0.personStandIn, $0.personEditing > 0, $0.lentNames.contains(name), $0.loanBoardWrites > 0,
             ($0.loan != nil, $0.divertingLoanWrites))
        }
        let isPersonEditing = personEditing && Thread.isMainThread
        if isLent {
            if ownLoanWrite { return .pass }
            if isPersonEditing { return block("\(NSStringFromSelector(selector)) on the loan board during a person's edit") }
            // Only a page writes here uninvited, and only while the general name points here: then the loan ends, and the
            // person's clipboard is emptied off the board first, so nothing of it is ever captured. The rest of that write
            // follows it to the capture board. With no loan open and no such write going on, nothing reaches the board
            // through the general name, so the write is left alone on the private board.
            let (loanOpen, diverting) = loanState
            guard loanOpen || diverting else { return .pass }
            if loanOpen { abandonLoan() }
            return .divert(.general)
        }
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

    /// Runs `write` (the original, on the pasteboard it is given) on a private pasteboard with the events around it, drops
    /// it on a system one, and runs it untouched on any other. A write diverted from the loan board runs on the capture
    /// board instead of its receiver.
    private static func gate<Result>(_ receiver: AnyObject, _ selector: Selector, resets: Bool, dropped: Result,
                                     _ write: (AnyObject) -> Result) -> Result {
        switch route(of: receiver, selector) {
        case .pass:
            return write(receiver)
        case .block:
            return dropped
        case .capture(let board):
            if resets { notify(.willReset(board)) }
            let result = write(receiver)
            notify(.didWrite(board))
            return result
        case .divert(let board):
            guard let target = captures?.boards[board] else { return dropped }
            if resets { notify(.willReset(board)) }
            let result = write(target)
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
                gate(receiver, selector, resets: true, dropped: 0) { original($0, selector) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        for (name, resets) in [("declareTypes:owner:", true), ("addTypes:owner:", false)] {
            guard let (selector, method) = originalMethod(name) else { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: TypesOwner.self)
            let replacement: @convention(block) (AnyObject, NSArray?, AnyObject?) -> Int = { receiver, types, owner in
                gate(receiver, selector, resets: resets, dropped: 0) { original($0, selector, types, owner) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        if let (selector, method) = originalMethod("prepareForNewContentsWithOptions:") {
            let original = unsafeBitCast(method_getImplementation(method), to: Options.self)
            let replacement: @convention(block) (AnyObject, UInt) -> Int = { receiver, options in
                gate(receiver, selector, resets: true, dropped: 0) { original($0, selector, options) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        for name in ["setData:forType:", "setString:forType:", "setPropertyList:forType:"] {
            guard let (selector, method) = originalMethod(name) else { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: ObjectForType.self)
            let replacement: @convention(block) (AnyObject, AnyObject?, NSString?) -> Bool = { receiver, object, type in
                gate(receiver, selector, resets: false, dropped: false) { original($0, selector, object, type) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        if let (selector, method) = originalMethod("writeObjects:") {
            let original = unsafeBitCast(method_getImplementation(method), to: Objects.self)
            let replacement: @convention(block) (AnyObject, NSArray?) -> Bool = { receiver, objects in
                gate(receiver, selector, resets: false, dropped: false) { original($0, selector, objects) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        if let (selector, method) = originalMethod("setDataProvider:forTypes:") {
            let original = unsafeBitCast(method_getImplementation(method), to: ProviderTypes.self)
            let replacement: @convention(block) (AnyObject, AnyObject?, NSArray?) -> Bool = { receiver, provider, types in
                gate(receiver, selector, resets: false, dropped: false) { original($0, selector, provider, types) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        for name in ["writeFileContents:", "writeFileWrapper:"] {
            guard let (selector, method) = originalMethod(name) else { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: OneObject.self)
            let replacement: @convention(block) (AnyObject, AnyObject?) -> Bool = { receiver, object in
                gate(receiver, selector, resets: false, dropped: false) { original($0, selector, object) }
            }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
    }
}
