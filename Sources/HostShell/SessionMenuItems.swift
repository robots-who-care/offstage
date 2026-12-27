import AppKit

/// Turns session rows into the status menu's items.
///
/// The row's text is the item title, its tab title (or keep-until) the item subtitle beneath it,
/// its state a badge on the right, and for a named session the folder, id and profile its tooltip. The items have no action, so choosing one does nothing yet
/// (reveal and end-session actions come with ofs-ml8.3 and ofs-ml8.9).
@MainActor
enum SessionMenuItems {
    /// Shown instead of rows while no session exists.
    static let emptyTitle = "No sessions"

    /// A disabled "No sessions" item for an empty list, else one item per row.
    static func items(for rows: [SessionMenuRow]) -> [NSMenuItem] {
        guard !rows.isEmpty else { return [placeholderItem()] }
        return rows.map(item(for:))
    }

    private static func placeholderItem() -> NSMenuItem {
        let item = NSMenuItem(title: emptyTitle, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private static func item(for row: SessionMenuRow) -> NSMenuItem {
        let item = NSMenuItem(title: row.title, action: nil, keyEquivalent: "")
        item.subtitle = row.subtitle
        item.toolTip = row.toolTip
        item.badge = NSMenuItemBadge(string: row.badge.rawValue)
        return item
    }
}
