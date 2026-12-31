import AppKit

/// Turns session rows into the status menu's items.
///
/// The row's text is the item title, its tab title (or keep-until) the item subtitle beneath it,
/// its state a badge on the right, and for a named session the folder, id and profile its tooltip.
///
/// Choosing a row shows that session's page to the person in a window (ofs-ml8.3), or brings the window forward when it is
/// already shown: the item sends `choose` with the row's Claude session id. A row whose session has no page yet is dimmed
/// (an unavailable item is dimmed, not hidden).
///
/// Every row has two more items under it, indented (ofs-ml8.9), after the read-only and approval items. The first is
/// the profile's saved-logins switch, a check-marked item that is on while the profile's future sessions keep no saved
/// logins; choosing it sends `setProfileKeepsSavedLogins` with the profile and the state its title does not show now. A
/// switch on the profile, not an item that opts this session out: a session's own browser never changes its store, so the
/// choice can only reach the sessions after it, and a profile setting is what that is. It is also undone from the same
/// item, and Settings stores it with the profile's other switches. The second is End Session, which sends `endSession`
/// with the row's Claude session id. Both are left out of a row made without a Claude session id, and each only when its
/// action is set.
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

    /// The profile switch's title and tooltips (ofs-ml8.9). The check mark says the setting is on: no saved logins for the
    /// profile's future sessions.
    static let noSavedLoginsTitle = "No Saved Logins in Future Sessions"
    static func noSavedLoginsToolTip(profile: String, isOn: Bool) -> String {
        isOn
            ? "Profile \"\(profile)\" is set to keep no saved logins: each new browser on it starts signed out and keeps nothing. Choose to keep them again. This session's browser is not changed."
            : "Make each new browser on profile \"\(profile)\" start signed out and keep nothing after it ends. This session's browser is not changed, and the profile's saved logins are not deleted."
    }

    /// The item under a row that ends the session, as `close` does.
    static let endSessionTitle = "End Session"
    static let endSessionToolTip = "Close this session's browser and forget its tabs. The agent's next call is told you ended it. A profile's saved logins stay."

    /// A disabled "No sessions" item for an empty list, else one item per row, each followed by its questions' items (tagged
    /// `approvalItemTag`) and, for a read-only row, its turn-off item when `turnOffReadOnly` is set. `choose` gets the chosen
    /// row's Claude session id, `answer` a question's id and the chosen answer; nil leaves the rows, or the answers, without
    /// an action.
    static func items(
        for rows: [SessionMenuRow], choose: (@MainActor (String) -> Void)? = nil,
        answer: (@MainActor (Int, SessionApprovalRow.Choice) -> Void)? = nil,
        turnOffReadOnly: (@MainActor (String) -> Void)? = nil,
        setProfileKeepsSavedLogins: (@MainActor (SessionProfileLogins, Bool) -> Void)? = nil,
        endSession: (@MainActor (String) -> Void)? = nil
    ) -> [NSMenuItem] {
        guard !rows.isEmpty else { return [placeholderItem()] }
        return rows.flatMap { row -> [NSMenuItem] in
            var items = [item(for: row, choose: choose)] + row.approvals.flatMap { approvalItems(for: $0, answer: answer) }
            if row.isReadOnly, let turnOffReadOnly, let claudeSessionID = row.claudeSessionID {
                items.append(turnOffItem(claudeSessionID: claudeSessionID, turnOff: turnOffReadOnly))
            }
            if row.claudeSessionID != nil {
                if let logins = row.profileLogins, let setProfileKeepsSavedLogins {
                    items.append(savedLoginsItem(for: logins, set: setProfileKeepsSavedLogins))
                }
                if let claudeSessionID = row.claudeSessionID, let endSession {
                    items.append(endItem(claudeSessionID: claudeSessionID, end: endSession))
                }
            }
            return items
        }
    }

    private static func savedLoginsItem(
        for logins: SessionProfileLogins, set: @escaping @MainActor (SessionProfileLogins, Bool) -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: noSavedLoginsTitle, action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: "")
        item.indentationLevel = 1
        item.state = logins.keepsSavedLogins ? .off : .on
        item.toolTip = noSavedLoginsToolTip(profile: logins.name, isOn: !logins.keepsSavedLogins)
        item.isEnabled = logins.isEditable
        let action = MenuClosureAction()
        action.body = { set(logins, !logins.keepsSavedLogins) }
        item.target = action
        item.representedObject = action
        return item
    }

    private static func endItem(claudeSessionID: String, end: @escaping @MainActor (String) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: endSessionTitle, action: #selector(MenuClosureAction.runClosureAction(_:)), keyEquivalent: "")
        item.indentationLevel = 1
        item.toolTip = endSessionToolTip
        let action = MenuClosureAction()
        action.body = { end(claudeSessionID) }
        item.target = action
        item.representedObject = action
        return item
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
        // A note's words are read with the row (ofs-2wl); an ordinary row keeps AppKit's own reading.
        if row.revealNote != nil { item.setAccessibilityLabel(row.accessibilityLabel) }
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
