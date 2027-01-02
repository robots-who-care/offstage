import AppKit

/// Whether a session's submenu offers Unload Now (ofs-3jg.10), which takes the session to idle tier 3 at once: its pages
/// close and its browser lets go of its store, and the agent's next call reopens its tabs.
public enum SessionUnloadNow: Sendable, Equatable {
    /// No item: the session has no browser loaded (nothing to unload), or it is detached (its row has no submenu).
    case hidden
    /// Dimmed: a call runs, something waits for the person, or the person views or holds the session's page.
    case busy
    /// Chosen, it unloads the session.
    case available

    /// The item's state for a session with these facts.
    static func state(for facts: SessionMenuFacts) -> SessionUnloadNow {
        guard facts.canUnload, !facts.isDetached else { return .hidden }
        let busy = facts.callsWorking > 0 || facts.callsWaitingForHuman > 0 || facts.isRevealed || facts.heldPage != nil
            || facts.handoff != nil || !facts.approvals.isEmpty
        return busy ? .busy : .available
    }
}

extension SessionMenuItems {
    /// The Unload Now item of a session's submenu, or nil when the row offers none (`SessionUnloadNow.hidden`). Choosing it
    /// runs `unload`; it never shows a window.
    static func unloadNowItem(for row: SessionMenuRow, strings: MenuStrings, unload: @escaping @MainActor () -> Void) -> NSMenuItem? {
        guard row.unloadNow != .hidden else { return nil }
        let item = NSMenuItem(title: strings.unloadNow, action: nil, keyEquivalent: "")
        item.image = symbol("moon.zzz")
        item.isEnabled = row.unloadNow == .available
        item.toolTip = row.unloadNow == .available ? strings.unloadNowToolTip : strings.unloadNowBusyToolTip
        setAction(item, unload)
        return item
    }
}
