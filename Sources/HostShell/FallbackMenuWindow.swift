import AppKit

/// The reopen fallback window (ofs-ml8.18): when a person opens Offstage again and its icon is not in the menu bar,
/// this small window shows the status menu's items, with a note on bringing the icon back.
///
/// It is built from the live status menu: one control per item that has a `StatusMenuEntry`, in order. Text items
/// (the section headers, the card's question and frame line, "No sessions") are labels, with their subtitle; an item with
/// an action (an answer on the card, Pause Agents, and Settings… and Quit Offstage, the items hidden behind the menu's icon
/// row) is a labeled button that sends the item's own action, with its key equivalent (⌘, and ⌘Q) and the item's
/// VoiceOver label; an item with a submenu (a session's row, More Sessions, an offer, Recent Sessions, ofs-l9d) is a
/// pull-down button holding copies of the submenu's items. The icon row itself, a view, gets no control of its own
/// (ofs-ml8.29); the card's views are not copied, only their items' words and actions. `update(menu:)` follows the menu while the window is open. `shownEntries()` reads back what the
/// controls show, so a test can compare the window with the menu without showing either. Building the window shows
/// nothing; `PersonWindowCoordinator` presents it.
@MainActor
final class FallbackMenuWindowController: NSObject, NSWindowDelegate {
    static let windowTitle = "Offstage"
    static let heading = "The Offstage icon isn't in the menu bar"
    static let note = "Here is its menu. " + MenuBarIconHelp.restoreSteps + " " + MenuBarIconHelp.crowdedBar

    let window: NSWindow
    private let itemStack = NSStackView()
    private var shown: [StatusMenuEntry]?
    /// The targets of the action buttons; buttons hold their targets weakly.
    private var actions: [MenuItemAction] = []
    private let onClose: @MainActor () -> Void
    private var isInstalled = false

    init(menu: NSMenu?, onClose: @escaping @MainActor () -> Void) {
        self.onClose = onClose
        window = PersonWindowLayout.makeWindow(title: Self.windowTitle)
        super.init()
        window.delegate = self
        itemStack.orientation = .vertical
        itemStack.alignment = .leading
        itemStack.spacing = 6
        itemStack.setAccessibilityLabel("Offstage menu")
        update(menu: menu)
        PersonWindowLayout.install(
            [PersonWindowLayout.heading(Self.heading), PersonWindowLayout.body(Self.note, secondary: true),
             PersonWindowLayout.separator(), itemStack],
            in: window)
        isInstalled = true
    }

    /// Rebuilds the items when the menu's changed; equal items leave the window alone.
    func update(menu: NSMenu?) {
        let entries = menu.map(StatusMenuEntry.entries(of:)) ?? []
        guard entries != shown else { return }
        shown = entries
        actions = []
        itemStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for item in menu.map(StatusMenuEntry.mirroredItems(of:)) ?? [] { itemStack.addArrangedSubview(view(for: item)) }
        if isInstalled, let content = window.contentView { window.setContentSize(content.fittingSize) }
    }

    /// What the controls show, as menu entries, in order.
    func shownEntries() -> [StatusMenuEntry] {
        itemStack.arrangedSubviews.compactMap { view in
            switch view {
            case let box as NSBox where box.boxType == .separator:
                return StatusMenuEntry(kind: .separator, title: "")
            case let row as MenuTextRow:
                return row.entry
            case let popUp as NSPopUpButton:
                let items = popUp.menu?.items ?? []
                return StatusMenuEntry(
                    kind: .submenu, title: items.first?.title ?? "", subtitle: items.first?.subtitle.flatMap { $0.isEmpty ? nil : $0 },
                    toolTip: popUp.toolTip, isEnabled: popUp.isEnabled,
                    children: items.dropFirst().map { child in
                        var entry = StatusMenuEntry.entry(for: child)
                        // The pop-up gives an item with no action of its own the cell's selection action.
                        if entry.kind == .action, child.target === popUp.cell { entry.kind = .text }
                        return entry
                    })
            case let button as NSButton:
                return StatusMenuEntry(kind: .action, title: button.title, toolTip: button.toolTip, isEnabled: button.isEnabled)
            default:
                return nil
            }
        }
    }

    /// The buttons for the menu's action items, for tests.
    var actionButtons: [NSButton] {
        itemStack.arrangedSubviews.compactMap { $0 is NSPopUpButton ? nil : $0 as? NSButton }
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }

    private func view(for item: NSMenuItem) -> NSView {
        let entry = StatusMenuEntry.entry(for: item)
        switch entry.kind {
        case .separator:
            let box = NSBox()
            box.boxType = .separator
            box.translatesAutoresizingMaskIntoConstraints = false
            box.widthAnchor.constraint(equalToConstant: PersonWindowLayout.contentWidth).isActive = true
            return box
        case .text:
            return MenuTextRow(entry: entry)
        case .action:
            let action = MenuItemAction(item: item)
            actions.append(action)
            let button = NSButton(title: item.title, target: action, action: #selector(MenuItemAction.sendItemAction(_:)))
            button.keyEquivalent = item.keyEquivalent
            button.keyEquivalentModifierMask = item.keyEquivalentModifierMask
            button.isEnabled = item.isEnabled
            button.toolTip = item.toolTip
            // An answer's label names its question ("Allow for This Session: Use the login …?").
            if let label = item.accessibilityLabel(), !label.isEmpty { button.setAccessibilityLabel(label) }
            return button
        case .submenu:
            let popUp = NSPopUpButton(frame: .zero, pullsDown: true)
            let pullDown = NSMenu(title: item.title)
            pullDown.autoenablesItems = false
            // A pull-down shows its first item as the button's title and never lists it. The item keeps the row's line
            // (a session's state), which VoiceOver reads with the title.
            let titleItem = pullDown.addItem(withTitle: item.title, action: nil, keyEquivalent: "")
            titleItem.subtitle = item.subtitle
            for child in item.submenu.map(StatusMenuEntry.mirroredItems(of:)) ?? [] {
                pullDown.addItem(StatusMenuEntry.viewlessCopy(of: child))
            }
            popUp.menu = pullDown
            popUp.toolTip = item.toolTip
            popUp.isEnabled = item.isEnabled
            popUp.setAccessibilityLabel(item.accessibilityLabel() ?? item.title)
            return popUp
        }
    }
}

/// A text item of the menu: the title, the subtitle beneath it in the secondary color, and the badge on the right.
/// VoiceOver reads it as one element: title, subtitle, badge.
@MainActor
final class MenuTextRow: NSStackView {
    let entry: StatusMenuEntry

    init(entry: StatusMenuEntry) {
        self.entry = entry
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .firstBaseline
        spacing = 8
        let title = NSTextField(labelWithString: entry.title)
        title.textColor = entry.isEnabled ? .labelColor : .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        let texts = NSStackView(views: [title])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2
        if let subtitle = entry.subtitle {
            let field = NSTextField(labelWithString: subtitle)
            field.font = .preferredFont(forTextStyle: .subheadline)
            field.textColor = .secondaryLabelColor
            field.lineBreakMode = .byTruncatingTail
            texts.addArrangedSubview(field)
        }
        addArrangedSubview(texts)
        if let badge = entry.badge {
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            addArrangedSubview(spacer)
            let field = NSTextField(labelWithString: badge)
            field.textColor = .secondaryLabelColor
            addArrangedSubview(field)
            translatesAutoresizingMaskIntoConstraints = false
            widthAnchor.constraint(equalToConstant: PersonWindowLayout.contentWidth).isActive = true
        }
        toolTip = entry.toolTip
        for case let field as NSTextField in allTextFields { field.setAccessibilityElement(false) }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel([entry.title, entry.subtitle, entry.badge].compactMap { $0 }.joined(separator: ", "))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    private var allTextFields: [NSView] {
        var found: [NSView] = []
        var pending: [NSView] = [self]
        while let view = pending.popLast() {
            if view is NSTextField { found.append(view) }
            pending.append(contentsOf: view.subviews)
        }
        return found
    }
}

/// Sends a menu item's own action to its own target, as choosing the item in the menu would.
///
/// The method is not called `perform(_:)`: NSObject's `perform(_:)` is `performSelector:`, and `#selector` picks that one,
/// so the button would send `performSelector:` with itself as the selector and crash (found in ofs-ml8.19's tests).
@MainActor
final class MenuItemAction: NSObject {
    let item: NSMenuItem

    init(item: NSMenuItem) {
        self.item = item
    }

    @objc(sendItemAction:) func sendItemAction(_ sender: Any?) {
        guard let action = item.action else { return }
        NSApp.sendAction(action, to: item.target, from: item)
    }
}
