import AppKit

/// Follows the status menu's highlight for one notification click (ofs-4hx), so the click's record says whether the
/// highlight took, not only which route was meant. The status item reports once per highlight it was asked for
/// (`StatusItemController.onHighlightResult`): while the shell is still inside its call that opens the menu (AppKit can
/// track a status item's menu inside that call), or later. A report for another item, or one after the click was
/// settled, is dropped.
struct MenuHighlightWatch {
    private var target: NSUserInterfaceItemIdentifier?
    private var isOpening = false
    private var early: Bool?

    /// A click begins opening the menu with `target` to highlight; nil for nothing to highlight, and for a rehearsal.
    mutating func begin(_ target: NSUserInterfaceItemIdentifier?) {
        self.target = target
        isOpening = true
        early = nil
    }

    /// The call that opens the menu returned. `attempted`: the menu was asked to highlight (the status menu route, with
    /// the private highlighting). Nil when nothing was tried; the result when the menu reported during the call;
    /// otherwise pending, which a later `report` settles.
    mutating func finish(attempted: Bool) -> MenuAtSession.HighlightResult? {
        isOpening = false
        let reported = early
        early = nil
        guard attempted, target != nil else {
            target = nil
            return nil
        }
        guard let reported else { return .pending }
        target = nil
        return reported ? .applied : .notApplied
    }

    /// The status item reported for `identifier`. Returns the outcome to hand the notifier when it settles a click whose
    /// opening call already returned; nil when it came during that call (`finish` reads it) or no click waits for it.
    mutating func report(_ identifier: NSUserInterfaceItemIdentifier, applied: Bool) -> Bool? {
        guard let target, target == identifier else { return nil }
        if isOpening {
            early = early ?? applied
            return nil
        }
        self.target = nil
        return applied
    }
}
