import AppKit

/// Turns session rows into the status menu's items.
///
/// The row's text is the item title, its tab title (or keep-until) the item subtitle beneath it,
/// its state a badge on the right, and for a named session the folder, id and profile its tooltip.
///
/// Choosing a row shows that session's page to the person in a window (ofs-ml8.3), or brings the window forward when it is
/// already shown: the item sends `choose` with the row's Claude session id. A row whose session has no page yet is dimmed
/// (docs/macos-design.md, "The menu": dim unavailable items rather than hiding them). Ending a session from its row comes
/// with ofs-ml8.9.
@MainActor
enum SessionMenuItems {
    /// Shown instead of rows while no session exists.
    static let emptyTitle = "No sessions"

    /// A disabled "No sessions" item for an empty list, else one item per row. `choose` gets the chosen row's Claude session
    /// id; nil leaves the rows without an action.
    static func items(for rows: [SessionMenuRow], choose: (@MainActor (String) -> Void)? = nil) -> [NSMenuItem] {
        guard !rows.isEmpty else { return [placeholderItem()] }
        return rows.map { item(for: $0, choose: choose) }
    }

    private static func placeholderItem() -> NSMenuItem {
        let item = NSMenuItem(title: emptyTitle, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private static func item(for row: SessionMenuRow, choose: (@MainActor (String) -> Void)?) -> NSMenuItem {
        let item = NSMenuItem(title: row.title, action: nil, keyEquivalent: "")
        item.subtitle = row.subtitle
        item.toolTip = row.toolTip
        item.badge = NSMenuItemBadge(string: row.badge.rawValue)
        if let choose, let claudeSessionID = row.claudeSessionID {
            // The item keeps its target alive, as the status menu's other actions do; a menu item holds its target weakly.
            let action = MenuClosureAction()
            action.body = { choose(claudeSessionID) }
            item.action = #selector(MenuClosureAction.runClosureAction(_:))
            item.target = action
            item.representedObject = action
            item.isEnabled = row.canReveal
        }
        return item
    }
}
