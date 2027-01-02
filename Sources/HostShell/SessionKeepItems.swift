import AppKit

/// How long the person keeps a detached session (a session whose Claude session ended), from now. Each is within the
/// 30-day cap the agent's request has.
public enum SessionKeepChoice: CaseIterable, Sendable {
    case day
    case week
    case month

    public var days: Int {
        switch self {
        case .day: 1
        case .week: 7
        case .month: 30
        }
    }

    /// The date the keep runs to, counted from `now`.
    public func until(from now: Date) -> Date {
        now.addingTimeInterval(TimeInterval(days) * 86_400)
    }
}

/// The Keep submenu of a detached session's submenu: For a Day, For a Week, For a Month. Choosing one moves the
/// session's end later (never earlier), and the row then shows the new time.
@MainActor
enum SessionKeepItems {
    static func item(session: String, keep: @escaping @MainActor (String, SessionKeepChoice) -> Void, strings: MenuStrings) -> NSMenuItem {
        let item = NSMenuItem(title: strings.keepSession, action: nil, keyEquivalent: "")
        item.image = SessionMenuItems.symbol("clock.badge.checkmark")
        // No tooltip: it would cover the submenu it opens (ofs-d7w). VoiceOver reads the text as help.
        item.setAccessibilityHelp(strings.keepSessionHelp)
        let submenu = NSMenu(title: strings.keepSession)
        submenu.autoenablesItems = false
        for choice in SessionKeepChoice.allCases {
            let choiceItem = NSMenuItem(title: title(of: choice, strings: strings), action: nil, keyEquivalent: "")
            let action = MenuClosureAction()
            action.body = { keep(session, choice) }
            choiceItem.action = #selector(MenuClosureAction.runClosureAction(_:))
            choiceItem.target = action
            choiceItem.representedObject = action
            submenu.addItem(choiceItem)
        }
        item.submenu = submenu
        return item
    }

    /// A Recent Sessions row's submenu: Show Session (dimmed when the session cannot be shown), then Keep, then after a
    /// separator the session's identity as a disabled line (folder · id · profile, as in a session's submenu; ofs-d7w).
    static func recentSubmenu(
        for row: SessionMenuRow, id: String, choose: @escaping @MainActor (String) -> Void,
        keep: @escaping @MainActor (String, SessionKeepChoice) -> Void, strings: MenuStrings
    ) -> NSMenu {
        let menu = NSMenu(title: row.title)
        menu.minimumWidth = StatusMenuCard.menuWidth
        menu.autoenablesItems = false
        let show = NSMenuItem(title: strings.showSession, action: nil, keyEquivalent: "")
        show.image = SessionMenuItems.symbol("eye")
        show.toolTip = strings.showSessionToolTip
        let action = MenuClosureAction()
        action.body = { choose(id) }
        show.action = #selector(MenuClosureAction.runClosureAction(_:))
        show.target = action
        show.representedObject = action
        show.isEnabled = row.canReveal
        menu.addItem(show)
        menu.addItem(item(session: id, keep: keep, strings: strings))
        if let identity = SessionMenuItems.identityItem(for: row, strings: strings) {
            menu.addItem(.separator())
            menu.addItem(identity)
        }
        return menu
    }

    static func title(of choice: SessionKeepChoice, strings: MenuStrings) -> String {
        switch choice {
        case .day: strings.keepForDay
        case .week: strings.keepForWeek
        case .month: strings.keepForMonth
        }
    }
}
