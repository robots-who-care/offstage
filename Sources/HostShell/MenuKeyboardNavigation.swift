import AppKit

/// Tells, from the highlight changes AppKit makes in an open menu, when the person has begun moving the highlight with
/// the keys: the arrow keys, or typing the first letters of an item (ofs-1q4). The status menu then shows the plain
/// Pause Agents (or Resume Agents) item under the icon row, a standard row the keys reach and Return chooses, since the
/// row's buttons take no keys; the card's answers can turn into standard rows on the same signal (ofs-a69).
///
/// A highlight that moves onto an item while the pointer has not moved at all since the last highlight (or since the menu
/// opened), with no mouse button down, came from the keys, as `MenuHighlightHold` and `MenuAnswerGate` read it: the pointer
/// moving the highlight always moves between two highlights, and AppKit highlighting the item under a click has a button
/// down. Not in the first `settling` seconds after the menu opened or its items changed under the resting pointer (the
/// person's answer swapped the card): AppKit then highlights what lies under the pointer by itself. A highlight the app
/// makes itself (a notification's, ofs-4hx) is not handed here. Once seen, it holds until the menu closes. Pure logic over
/// the pointer's place, the highlighted item, the mouse button and the time, so the tests drive it with stand-ins.
struct MenuKeyboardNavigation: Equatable {
    static let settling: TimeInterval = MenuHighlightHold.settling

    /// When the menu opened, or its items last changed under the pointer; nil while it is closed.
    private(set) var settlingSince: Date?
    /// Where the pointer was at the last highlight, or when the menu opened or its items changed.
    private(set) var lastPointer: CGPoint = .zero
    /// Whether the keys have moved the highlight since the menu opened.
    private(set) var isDetected = false

    /// The menu opened with the pointer at `pointer`.
    mutating func menuOpened(pointer: CGPoint, now: Date) {
        self = MenuKeyboardNavigation()
        settlingSince = now
        lastPointer = pointer
    }

    /// The open menu's items changed under the resting pointer: what AppKit highlights there next is its own.
    mutating func itemsChanged(pointer: CGPoint, now: Date) {
        guard settlingSince != nil else { return }
        settlingSince = now
        lastPointer = pointer
    }

    mutating func menuClosed() {
        self = MenuKeyboardNavigation()
    }

    /// The menu is about to highlight an item (`item` true) or nothing, with the pointer at `pointer` and a mouse button
    /// down or not. True for the highlight that first shows the keys at work; false for every other, and while closed.
    mutating func highlighted(item: Bool, pointer: CGPoint, now: Date, mouseButtonDown: Bool) -> Bool {
        guard let settlingSince, !isDetected else { return false }
        defer { lastPointer = pointer }
        guard item, !mouseButtonDown, pointer == lastPointer, now.timeIntervalSince(settlingSince) >= Self.settling else { return false }
        isDetected = true
        return true
    }
}
