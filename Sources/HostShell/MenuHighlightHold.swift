import AppKit

/// Keeps a notification's highlight on its item until the person moves the pointer (ofs-g0q).
///
/// A click on a notification opens the status menu with the pointer where the notification was, often over the menu's
/// top rows. AppKit highlights the item under the pointer as it begins tracking, and again at the slightest mouse event,
/// so the highlighted answer (Allow for This Session, Allow Once for a passkey's creation, Show Session for a handoff)
/// would be lost and Return would choose something else. While the pointer stays within `tolerance` of where the menu
/// opened, the highlight is put back whenever it moved; once the pointer moves further, the highlight follows it as in
/// any menu. A highlight that moves while the pointer has not moved at all, after the menu has settled, was moved by the
/// keys, and the hold ends there too. Pure logic over the pointer's place, the highlighted item and the time, so the tests
/// drive it with a fake pointer.
struct MenuHighlightHold: Equatable {
    /// How far, in points, the pointer may drift and still count as where the menu opened.
    static let tolerance: CGFloat = MenuPointerGuard.tolerance
    /// How long after the highlight was first made AppKit may still move it as it settles, whatever the pointer does.
    static let settling: TimeInterval = 0.5

    enum Step: Equatable {
        /// The item is highlighted: nothing to do.
        case keep
        /// Put the highlight back on the item.
        case reapply
        /// The hold is over; `held` says whether the highlight stayed on the item until then.
        case release(held: Bool)
    }

    let target: NSUserInterfaceItemIdentifier
    let origin: CGPoint
    let began: Date
    private var lastPointer: CGPoint
    /// Whether every check so far found the item highlighted, or put the highlight back.
    private(set) var held = true
    private(set) var isReleased = false

    init(target: NSUserInterfaceItemIdentifier, origin: CGPoint, began: Date) {
        self.target = target
        self.origin = origin
        self.began = began
        lastPointer = origin
    }

    /// Looks at the pointer and the menu's highlighted item now.
    mutating func check(pointer: CGPoint, highlighted: NSUserInterfaceItemIdentifier?, now: Date) -> Step {
        guard !isReleased else { return .keep }
        defer { lastPointer = pointer }
        if MenuPointerGuard.distance(pointer, origin) > Self.tolerance {
            isReleased = true
            return .release(held: held)
        }
        if highlighted == target { return .keep }
        // Nothing highlighted (the pointer rests on a header or a disabled item), AppKit settling, or a mouse event that
        // moved the pointer a little: the highlight goes back.
        if highlighted == nil || now.timeIntervalSince(began) < Self.settling || pointer != lastPointer { return .reapply }
        // Another item took the highlight with the pointer still: the arrow keys. The person has taken over.
        isReleased = true
        return .release(held: held)
    }

    /// What putting the highlight back did: false when it did not take.
    mutating func reapplied(took: Bool) {
        if !took { held = false }
    }

    /// The menu closed (an answer chosen, Escape, a click elsewhere): whether the highlight held until then; nil when the
    /// hold was already over.
    mutating func menuClosed() -> Bool? {
        guard !isReleased else { return nil }
        isReleased = true
        return held
    }
}

/// Runs a `MenuHighlightHold` against the open status menu (ofs-g0q): `StatusItemController` begins it once the
/// notification's highlight took, calls `tick()` on a timer in the common modes (which run while the menu tracks) and
/// when the menu is about to move its highlight, and `menuClosed()` when it closes. The outcome is reported once:
/// whether the highlight held until the pointer's first real move, the keys, or the menu's closing.
@MainActor
final class MenuHighlightHolder {
    private let highlight: (NSUserInterfaceItemIdentifier) -> Bool
    private let highlighted: () -> NSUserInterfaceItemIdentifier?
    private let pointer: () -> CGPoint
    private let now: () -> Date
    private let report: (NSUserInterfaceItemIdentifier, Bool) -> Void
    private(set) var hold: MenuHighlightHold?
    /// How many times the highlight was put back, for the tests and the log.
    private(set) var reapplications = 0

    init(highlight: @escaping (NSUserInterfaceItemIdentifier) -> Bool, highlighted: @escaping () -> NSUserInterfaceItemIdentifier?,
         pointer: @escaping () -> CGPoint, now: @escaping () -> Date = Date.init,
         report: @escaping (NSUserInterfaceItemIdentifier, Bool) -> Void) {
        self.highlight = highlight
        self.highlighted = highlighted
        self.pointer = pointer
        self.now = now
        self.report = report
    }

    var isHolding: Bool { hold != nil }

    /// The highlight on `target` took, with the pointer at `origin` when the menu opened. A hold still running for an
    /// earlier item ends unreported.
    func begin(_ target: NSUserInterfaceItemIdentifier, origin: CGPoint) {
        hold = MenuHighlightHold(target: target, origin: origin, began: now())
        reapplications = 0
    }

    /// Looks at the pointer and the highlight; puts the highlight back or ends the hold.
    func tick() {
        guard var current = hold else { return }
        switch current.check(pointer: pointer(), highlighted: highlighted(), now: now()) {
        case .keep:
            hold = current
        case .reapply:
            reapplications += 1
            current.reapplied(took: highlight(current.target) && highlighted() == current.target)
            hold = current
        case .release(let held):
            hold = nil
            report(current.target, held)
        }
    }

    /// The menu closed: the hold ends, and its outcome is reported when it had not been.
    func menuClosed() {
        guard var current = hold else { return }
        hold = nil
        if let held = current.menuClosed() { report(current.target, held) }
    }
}
