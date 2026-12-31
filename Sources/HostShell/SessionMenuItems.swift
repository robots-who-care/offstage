import AppKit

/// Turns session rows into the status menu's items.
///
/// The row's text is the item title, its tab title (or keep-until) the item subtitle beneath it,
/// its state a badge on the right, and for a named session the folder, id and profile its tooltip.
///
/// Choosing a row shows that session's page to the person in a window (ofs-ml8.3), or brings the window forward when it is
/// already shown: the item sends `choose` with the row's Claude session id. A row whose session has no page yet is dimmed
/// (an unavailable item is dimmed, not hidden). Ending a session from its row comes
/// with ofs-ml8.9.
///
/// A read-only session's row (ofs-5uz.32) says so first in its subtitle, and has one more item under it, indented: the
/// person's only way to turn read-only off (`turnOffReadOnly`). No agent call reaches it.
/// A question one of the session's calls waits on (ofs-ml8.8) follows its row, indented: the question as a text item (its
/// second line as the subtitle), then one item per answer (Allow for This Session, Deny), each sending `answer` with the
/// question's id and the choice. The person sees the question the moment the menu opens, with no submenu to find.
@MainActor
enum SessionMenuItems {
    /// Shown instead of rows while no session exists.
    static let emptyTitle = "No sessions"
    /// How far a question and its answers are indented under their row.
    static let approvalIndentation = 1
    /// The tag of a question's items (its text and its answers), so the menu tells them from the rows.
    static let approvalItemTag = 0x5E56

    /// The item under a read-only session's row that turns read-only off.
    static let turnOffReadOnlyTitle = "Turn Off Read-Only"
    static let turnOffReadOnlyToolTip = "Let this session's pages write again (POST, PUT, PATCH, DELETE). Only you can turn read-only off."

    /// A disabled "No sessions" item for an empty list, else one item per row, each followed by its questions' items (tagged
    /// `approvalItemTag`) and, for a read-only row, its turn-off item when `turnOffReadOnly` is set. `choose` gets the chosen
    /// row's Claude session id, `answer` a question's id and the chosen answer; nil leaves the rows, or the answers, without
    /// an action.
    static func items(
        for rows: [SessionMenuRow], choose: (@MainActor (String) -> Void)? = nil,
        answer: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)? = nil,
        turnOffReadOnly: (@MainActor (String) -> Void)? = nil
    ) -> [NSMenuItem] {
        guard !rows.isEmpty else { return [placeholderItem()] }
        return rows.flatMap { row -> [NSMenuItem] in
            var items = [item(for: row, choose: choose)] + row.approvals.flatMap { approvalItems(for: $0, answer: answer) }
            if row.isReadOnly, let turnOffReadOnly, let claudeSessionID = row.claudeSessionID {
                items.append(turnOffItem(claudeSessionID: claudeSessionID, turnOff: turnOffReadOnly))
            }
            return items
        }
    }

    private static func turnOffItem(claudeSessionID: String, turnOff: @escaping @MainActor (String) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: turnOffReadOnlyTitle, action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: "")
        item.indentationLevel = 1
        item.toolTip = turnOffReadOnlyToolTip
        let action = MenuClosureAction()
        action.body = { turnOff(claudeSessionID) }
        item.target = action
        item.representedObject = action
        return item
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

    /// The question's text item, then one item per answer. Without `answer` the answers are dimmed.
    static func approvalItems(
        for approval: SessionApprovalRow, answer: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)?
    ) -> [NSMenuItem] {
        // Informational: no action, drawn as live text (the menu does not auto-enable its items).
        let prompt = NSMenuItem(title: approval.prompt, action: nil, keyEquivalent: "")
        prompt.subtitle = approval.detail
        prompt.indentationLevel = approvalIndentation
        prompt.tag = approvalItemTag
        let choices = approval.choices.map { choice -> NSMenuItem in
            let item = NSMenuItem(title: choice.title, action: nil, keyEquivalent: "")
            item.indentationLevel = approvalIndentation
            item.tag = approvalItemTag
            item.toolTip = choice.toolTip
            // VoiceOver reads the answer with its question, which is an item of its own.
            item.setAccessibilityLabel("\(choice.title): \(approval.prompt)")
            item.isEnabled = answer != nil
            if let answer {
                // The item keeps its target alive; a menu item holds its target weakly.
                let action = MenuClosureAction()
                let id = approval.id
                action.body = { answer(id, choice) }
                item.action = #selector(MenuClosureAction.runClosureAction(_:))
                item.target = action
                item.representedObject = action
            }
            return item
        }
        return [prompt] + choices
    }
}
