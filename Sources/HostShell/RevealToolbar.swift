import AppKit

/// The session window's toolbar (ofs-0rs): Back, Forward and Reload (given up first when the window is narrow), the
/// origin field (kept longest, at least 220 points wide), then Tabs and Session while the sidebar is not shown, Hand Back
/// (plain, the same as closing the window) and the Sidebar button while the sidebar fits. The items are made once and
/// shown or hidden as the layout changes; nothing is customizable.
@MainActor
final class RevealToolbar: NSObject, NSToolbarDelegate {
    enum ID {
        static let back = NSToolbarItem.Identifier("offstage.reveal.back")
        static let forward = NSToolbarItem.Identifier("offstage.reveal.forward")
        static let reload = NSToolbarItem.Identifier("offstage.reveal.reload")
        static let origin = NSToolbarItem.Identifier("offstage.reveal.origin")
        static let tabs = NSToolbarItem.Identifier("offstage.reveal.tabs")
        static let session = NSToolbarItem.Identifier("offstage.reveal.session")
        static let handBack = NSToolbarItem.Identifier("offstage.reveal.handBack")
        static let sidebar = NSToolbarItem.Identifier("offstage.reveal.sidebar")
    }

    struct Actions {
        var back: @MainActor () -> Void = {}
        var forward: @MainActor () -> Void = {}
        var reload: @MainActor () -> Void = {}
        var handBack: @MainActor () -> Void = {}
        var toggleSidebar: @MainActor () -> Void = {}
        var showSession: @MainActor () -> Void = {}
        var chooseTab: @MainActor (RevealModel.TabRow) -> Void = { _ in }
    }

    private let text: RevealText
    var actions = Actions()
    let toolbar: NSToolbar
    let back: NSToolbarItem
    let forward: NSToolbarItem
    let reload: NSToolbarItem
    let origin: NSToolbarItem
    let originField: RevealOriginField
    let tabs: NSMenuToolbarItem
    let session: NSToolbarItem
    let sessionButton = NSButton(title: "", target: nil, action: nil)
    let handBack: NSToolbarItem
    let sidebar: NSToolbarItem
    private var targets: [RevealClosureTarget] = []
    /// The Tabs menu's targets, replaced with the menu.
    private var tabTargets: [RevealClosureTarget] = []
    private(set) var tabRows: [RevealModel.TabRow] = []
    /// The widest the Tabs item's title may be: a page's title never squeezes the origin field.
    static let tabsTitleWidth: CGFloat = 160

    init(text: RevealText, origin initial: RevealOrigin) {
        self.text = text
        toolbar = NSToolbar(identifier: RevealPanel.toolbarIdentifier)
        back = NSToolbarItem(itemIdentifier: ID.back)
        forward = NSToolbarItem(itemIdentifier: ID.forward)
        reload = NSToolbarItem(itemIdentifier: ID.reload)
        origin = NSToolbarItem(itemIdentifier: ID.origin)
        originField = RevealOriginField(text: text, origin: initial)
        tabs = NSMenuToolbarItem(itemIdentifier: ID.tabs)
        session = NSToolbarItem(itemIdentifier: ID.session)
        handBack = NSToolbarItem(itemIdentifier: ID.handBack)
        sidebar = NSToolbarItem(itemIdentifier: ID.sidebar)
        super.init()
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconOnly
        toolbar.delegate = self

        configure(back, label: text.back, tip: text.backTip, symbol: "chevron.backward") { [weak self] in self?.actions.back() }
        configure(forward, label: text.forward, tip: text.forwardTip, symbol: "chevron.forward") { [weak self] in self?.actions.forward() }
        configure(reload, label: text.reload, tip: text.reloadTip, symbol: "arrow.clockwise") { [weak self] in self?.actions.reload() }
        for item in [back, forward, reload] { item.visibilityPriority = .low }

        origin.label = text.address
        origin.paletteLabel = text.address
        origin.view = originField
        origin.visibilityPriority = .user
        originField.translatesAutoresizingMaskIntoConstraints = false
        let preferred = originField.widthAnchor.constraint(equalToConstant: 620)
        preferred.priority = .defaultLow
        NSLayoutConstraint.activate([
            originField.widthAnchor.constraint(lessThanOrEqualToConstant: 760),
            originField.heightAnchor.constraint(equalToConstant: RevealOriginField.height),
            preferred,
        ])

        tabs.title = text.tabs
        tabs.label = text.tabs
        tabs.paletteLabel = text.tabs
        tabs.toolTip = text.tabsTip
        tabs.showsIndicator = true
        tabs.isBordered = true
        tabs.menu = NSMenu()
        tabs.visibilityPriority = .standard

        // A button as the item's view, so VoiceOver reads the session's name and state, not only "Session".
        let sessionTarget = RevealClosureTarget { [weak self] in self?.actions.showSession() }
        targets.append(sessionTarget)
        sessionButton.target = sessionTarget
        sessionButton.action = #selector(RevealClosureTarget.run(_:))
        sessionButton.bezelStyle = .toolbar
        sessionButton.image = NSImage(systemSymbolName: "eye", accessibilityDescription: nil)
        sessionButton.imagePosition = .imageOnly
        session.view = sessionButton
        session.label = text.session
        session.paletteLabel = text.session
        let sessionMenu = NSMenuItem(title: text.session, action: #selector(RevealClosureTarget.run(_:)), keyEquivalent: "")
        sessionMenu.target = sessionTarget
        session.menuFormRepresentation = sessionMenu
        session.visibilityPriority = .standard

        configure(handBack, label: text.handBack, tip: text.handBackTip, symbol: nil) { [weak self] in self?.actions.handBack() }
        handBack.title = text.handBack
        handBack.visibilityPriority = .high

        configure(sidebar, label: text.sidebar, tip: text.sidebarHideTip, symbol: "sidebar.right") { [weak self] in self?.actions.toggleSidebar() }
        sidebar.visibilityPriority = .high
    }

    private func configure(_ item: NSToolbarItem, label: String, tip: String, symbol: String?, action: @escaping @MainActor () -> Void) {
        let target = RevealClosureTarget(action)
        targets.append(target)
        item.label = label
        item.paletteLabel = label
        item.toolTip = tip
        if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) }
        item.isBordered = true
        item.autovalidates = false
        item.target = target
        item.action = #selector(RevealClosureTarget.run(_:))
    }

    /// The items in the toolbar's order; the layout hides those that do not apply.
    static let order: [NSToolbarItem.Identifier] = [ID.back, ID.forward, ID.reload, .flexibleSpace, ID.origin, .flexibleSpace,
                                                    ID.tabs, ID.session, ID.handBack, ID.sidebar]

    // MARK: Showing

    /// Shows the items for `mode`: Tabs and Session in the toolbar layout, the Sidebar button while the sidebar fits,
    /// Hand Back unless a card holds it.
    func show(mode: RevealLayoutMode, sidebarFits: Bool, sidebarShown: Bool, handBackInCard: Bool) {
        tabs.isHidden = mode == .sidebar
        session.isHidden = mode == .sidebar
        sidebar.isHidden = !sidebarFits
        sidebar.toolTip = sidebarShown ? text.sidebarHideTip : text.sidebarShowTip
        handBack.isHidden = handBackInCard
        originField.showsAddressInSidebar = mode == .sidebar
    }

    func show(canGoBack: Bool, canGoForward: Bool) {
        back.isEnabled = canGoBack
        forward.isEnabled = canGoForward
    }

    /// The Tabs pull-down: the shown tab's title, and a menu of every tab with its host beneath, the shown one checked.
    func show(tabs rows: [RevealModel.TabRow]) {
        guard rows != tabRows || tabs.menu.items.isEmpty != rows.isEmpty else { return }
        tabRows = rows
        let menu = NSMenu()
        menu.autoenablesItems = false
        var menuTargets: [RevealClosureTarget] = []
        for row in rows {
            let target = RevealClosureTarget { [weak self] in self?.actions.chooseTab(row) }
            menuTargets.append(target)
            let item = NSMenuItem(title: row.title, action: #selector(RevealClosureTarget.run(_:)), keyEquivalent: "")
            item.target = target
            item.subtitle = row.host
            item.state = row.isShown ? .on : .off
            item.isEnabled = row.isChoosable
            item.setAccessibilityLabel(text.tabRowAccessibility(title: row.title, host: row.host ?? text.noAddress, shown: row.isShown))
            menu.addItem(item)
        }
        if rows.contains(where: { !$0.isChoosable }) {
            menu.addItem(.separator())
            let note = NSMenuItem(title: text.tabsFootnote, action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
        }
        tabs.menu = menu
        tabTargets = menuTargets
        let shownIndex = rows.firstIndex(where: \.isShown)
        tabs.title = shownIndex.map { Self.truncated(rows[$0].title, toWidth: Self.tabsTitleWidth) } ?? text.tabs
        tabs.label = text.tabs
        tabs.toolTip = text.tabsTip
    }

    /// `title` cut at its end with an ellipsis to fit `width` in the toolbar's font; `title` itself when it fits.
    static func truncated(_ title: String, toWidth width: CGFloat, font: NSFont = .systemFont(ofSize: NSFont.systemFontSize)) -> String {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        func fits(_ text: String) -> Bool { (text as NSString).size(withAttributes: attributes).width <= width }
        if fits(title) { return title }
        let characters = Array(title)
        var low = 0, high = characters.count
        while low < high {
            let middle = (low + high + 1) / 2
            if fits(String(characters[..<middle]) + "\u{2026}") { low = middle } else { high = middle - 1 }
        }
        return String(characters[..<low]).trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }

    /// The Session item: the session's state glyph (orange while something waits on the person) and its name.
    func show(session name: String, needsYou: Bool, stateWord: String) {
        let image = NSImage(systemSymbolName: needsYou ? "exclamationmark.circle" : "eye", accessibilityDescription: nil)
        sessionButton.image = needsYou ? image?.withSymbolConfiguration(.init(paletteColors: [.systemOrange])) : image
        sessionButton.toolTip = text.sessionTip(name)
        sessionButton.setAccessibilityLabel(text.sessionAccessibility(name: name, state: stateWord))
    }

    // MARK: NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.order }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { Self.order }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        [back, forward, reload, origin, tabs, session, handBack, sidebar].first { $0.itemIdentifier == identifier }
    }
}

/// The popovers of the toolbar layout (ofs-0rs): the origin field's (the full address, a popup's opener, Copy) and the
/// Session item's (its name and logins). Transient: a click elsewhere closes them.
@MainActor
enum RevealPopovers {
    /// The origin field's popover content.
    static func address(_ origin: RevealOrigin, text: RevealText, copy: @escaping @MainActor () -> Void,
                        copyText: @escaping @MainActor (String) -> Void = { _ in },
                        showOpener: @escaping @MainActor () -> Void) -> NSViewController {
        let address = RevealSelectableLabel("", font: .systemFont(ofSize: 12), color: .secondaryLabelColor)
        address.attributedStringValue = RevealSidebarController.address(origin, size: 12)
        address.isSelectable = true
        address.setAccessibilityLabel(text.addressAccessibility(origin.fullAddress))
        var views: [NSView] = [address]
        if origin.security == .notSecure {
            views.append(RevealWrappingLabel(text.pageNotSecure, font: .systemFont(ofSize: 11), color: .secondaryLabelColor))
        }
        let holder = RevealPopoverContent()
        if let opener = origin.isPopup ? origin.openerHost : nil {
            views.append(RevealWrappingLabel(text.openedBy(opener), font: .systemFont(ofSize: 12)))
            let button = holder.button(text.showOpener, tip: text.showOpenerTip, action: showOpener)
            button.setAccessibilityLabel(text.showOpenerAccessibility(opener))
            views.append(button)
        }
        let copyButton = holder.button(text.copy, tip: text.copyTip, action: copy)
        copyButton.setAccessibilityLabel(text.copyAccessibility)
        views.append(copyButton)
        return holder.controller(views, label: text.pagePopover, copyText: copyText)
    }

    /// The Session item's popover content.
    static func session(name: String, logins: (value: String, line: String?), text: RevealText) -> NSViewController {
        let holder = RevealPopoverContent()
        let heading = NSTextField(labelWithString: name)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.lineBreakMode = .byTruncatingMiddle
        var views: [NSView] = [heading]
        let key = NSTextField(labelWithString: text.logins)
        key.font = .systemFont(ofSize: 11)
        key.textColor = .secondaryLabelColor
        views.append(key)
        views.append(RevealWrappingLabel(logins.value, font: .systemFont(ofSize: 12)))
        if let line = logins.line {
            views.append(RevealWrappingLabel(line, font: .systemFont(ofSize: 11), color: .secondaryLabelColor))
        }
        return holder.controller(views, label: text.sessionSection)
    }
}

/// A popover's content. The popover is a window of its own, where nothing would take the Edit menu's keys and one left
/// unanswered ends in the alert sound: it answers them for its selectable text (`RevealTextEditing`), ⌘C copying the
/// selection through `copyText`.
final class RevealPopoverStack: NSStackView {
    var copyText: @MainActor (String) -> Void = { _ in }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard let command = PersonEditingCommand(event: event), event.window == nil || event.window === window else { return false }
        RevealTextEditing.perform(command, in: window?.firstResponder, copy: copyText)
        return true
    }
}

/// A popover's view controller, which keeps its buttons' closures.
@MainActor
final class RevealPopoverContent: NSViewController {
    private var targets: [RevealClosureTarget] = []
    private var stack: NSStackView?

    func button(_ title: String, tip: String, action: @escaping @MainActor () -> Void) -> NSButton {
        let target = RevealClosureTarget(action)
        targets.append(target)
        let button = NSButton(title: title, target: target, action: #selector(RevealClosureTarget.run(_:)))
        button.bezelStyle = .push
        button.controlSize = .small
        button.toolTip = tip
        button.keyEquivalent = ""
        return button
    }

    func controller(_ views: [NSView], label: String, copyText: @escaping @MainActor (String) -> Void = { _ in }) -> NSViewController {
        let stack = RevealPopoverStack(views: views)
        stack.copyText = copyText
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        for view in views where view is RevealWrappingLabel {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -28).isActive = true
        }
        stack.widthAnchor.constraint(equalToConstant: 320).isActive = true
        stack.setAccessibilityElement(true)
        stack.setAccessibilityRole(.group)
        stack.setAccessibilityLabel(label)
        self.stack = stack
        view = stack
        return self
    }

    override func loadView() {
        view = stack ?? NSView()
    }
}
