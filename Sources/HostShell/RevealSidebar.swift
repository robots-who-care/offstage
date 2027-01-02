import AppKit

/// A view whose origin is at the top, for a scroll view's document that grows downward.
final class RevealFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// The session window's trailing sidebar (ofs-0rs), an inspector beside the page: Waiting for You (the cards), Tabs (the
/// session's tabs, the shown one marked Shown), This Page (the full address, selectable, with Copy; a popup's opener with
/// Show Opener) and Session (its name, and where its saved logins come from). It scrolls when its content is taller than
/// the window. Nothing in it takes focus by itself: the page keeps the first responder, and Escape in it returns focus to
/// the page.
final class RevealSidebarController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let text: RevealText

    /// Choosing a row of the Tabs list.
    var onChooseTab: @MainActor (RevealModel.TabRow) -> Void = { _ in }
    var onCopy: @MainActor () -> Void = {}
    var onShowOpener: @MainActor () -> Void = {}

    let scrollView = NSScrollView()
    private let stack = NSStackView()
    let waitingSection = NSStackView()
    let cardsStack = NSStackView()
    let tabsSection = NSStackView()
    let tabCount = NSTextField(labelWithString: "")
    let tableView = NSTableView()
    private var tableHeight: NSLayoutConstraint?
    let tabsFootnote: RevealWrappingLabel
    let pageSection = NSStackView()
    let addressField: RevealSelectableLabel
    let notSecureLine: RevealWrappingLabel
    let openerLine: RevealWrappingLabel
    let showOpenerButton: NSButton
    let copyButton: NSButton
    let sessionSection = NSStackView()
    let sessionName: RevealWrappingLabel
    let loginsValue: RevealWrappingLabel
    let loginsLine: RevealWrappingLabel
    private var targets: [RevealClosureTarget] = []

    private(set) var tabRows: [RevealModel.TabRow] = []
    private var isSelectingShownRow = false

    init(text: RevealText) {
        self.text = text
        tabsFootnote = RevealWrappingLabel(text.tabsFootnote, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
        addressField = RevealSelectableLabel("", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
        notSecureLine = RevealWrappingLabel(text.pageNotSecure, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
        openerLine = RevealWrappingLabel("", font: .systemFont(ofSize: 12))
        showOpenerButton = NSButton(title: text.showOpener, target: nil, action: nil)
        copyButton = NSButton(title: text.copy, target: nil, action: nil)
        sessionName = RevealWrappingLabel("", font: .systemFont(ofSize: 11))
        loginsValue = RevealWrappingLabel("", font: .systemFont(ofSize: 11))
        loginsLine = RevealWrappingLabel("", font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") } // l10n-ok: never shown

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: RevealLayoutPolicy.sidebarMinimum, height: 400))
        root.setAccessibilityRole(.group)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        let document = RevealFlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document
        root.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            document.widthAnchor.constraint(equalTo: scrollView.contentView.widthAnchor),
            document.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
        buildWaiting()
        buildTabs()
        buildPage()
        buildSession()
        for section in [waitingSection, tabsSection, pageSection, sessionSection] {
            stack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        view = root
    }

    // MARK: Sections

    private func section(_ section: NSStackView, title: String, accessory: NSView? = nil) -> NSStackView {
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 4
        section.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 8, right: 10)
        section.setAccessibilityElement(true)
        section.setAccessibilityRole(.group)
        section.setAccessibilityLabel(title)
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 11, weight: .semibold)
        heading.textColor = .secondaryLabelColor
        heading.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading")) // l10n-ok: an accessibility role
        heading.lineBreakMode = .byTruncatingTail
        heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [heading]
        if let accessory {
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            views += [spacer, accessory]
        }
        let header = NSStackView(views: views)
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6
        let separator = NSBox()
        separator.boxType = .separator
        section.addArrangedSubview(separator)
        section.addArrangedSubview(header)
        separator.widthAnchor.constraint(equalTo: section.widthAnchor, constant: -20).isActive = true
        header.widthAnchor.constraint(equalTo: section.widthAnchor, constant: -20).isActive = true
        return header
    }

    private func fill(_ view: NSView, in section: NSStackView) {
        section.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: section.widthAnchor, constant: -20).isActive = true
    }

    private func buildWaiting() {
        _ = section(waitingSection, title: text.waitingSection)
        cardsStack.orientation = .vertical
        cardsStack.alignment = .leading
        cardsStack.spacing = 6
        fill(cardsStack, in: waitingSection)
        waitingSection.isHidden = true
    }

    private func buildTabs() {
        tabCount.font = .systemFont(ofSize: 11, weight: .semibold)
        tabCount.alignment = .center
        tabCount.wantsLayer = true
        tabCount.drawsBackground = true
        tabCount.backgroundColor = .quaternaryLabelColor
        tabCount.layer?.cornerRadius = 8
        _ = section(tabsSection, title: text.tabsSection, accessory: tabCount)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("tab")) // l10n-ok: an identifier
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .sourceList
        tableView.rowHeight = 30
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.refusesFirstResponder = true
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.identifier = NSUserInterfaceItemIdentifier("offstage.reveal.tabs") // l10n-ok: an identifier
        fill(tableView, in: tabsSection)
        let height = tableView.heightAnchor.constraint(equalToConstant: 0)
        height.isActive = true
        tableHeight = height
        fill(tabsFootnote, in: tabsSection)
        tabsFootnote.isHidden = true
    }

    private func buildPage() {
        let copyTarget = RevealClosureTarget { [weak self] in self?.onCopy() }
        targets.append(copyTarget)
        copyButton.target = copyTarget
        copyButton.action = #selector(RevealClosureTarget.run(_:))
        copyButton.bezelStyle = .push
        copyButton.controlSize = .small
        copyButton.toolTip = text.copyTip
        copyButton.setAccessibilityLabel(text.copyAccessibility)
        copyButton.setAccessibilityUserInputLabels([text.copy])
        copyButton.keyEquivalent = ""
        _ = section(pageSection, title: text.thisPageSection, accessory: copyButton)
        addressField.isSelectable = true
        addressField.allowsEditingTextAttributes = true
        addressField.identifier = NSUserInterfaceItemIdentifier("offstage.reveal.address") // l10n-ok: an identifier
        fill(addressField, in: pageSection)
        fill(notSecureLine, in: pageSection)
        let openerTarget = RevealClosureTarget { [weak self] in self?.onShowOpener() }
        targets.append(openerTarget)
        showOpenerButton.target = openerTarget
        showOpenerButton.action = #selector(RevealClosureTarget.run(_:))
        showOpenerButton.bezelStyle = .push
        showOpenerButton.controlSize = .small
        showOpenerButton.toolTip = text.showOpenerTip
        showOpenerButton.keyEquivalent = ""
        fill(openerLine, in: pageSection)
        pageSection.addArrangedSubview(showOpenerButton)
    }

    private func buildSession() {
        _ = section(sessionSection, title: text.sessionSection)
        let nameKey = NSTextField(labelWithString: text.name)
        let loginsKey = NSTextField(labelWithString: text.logins)
        for key in [nameKey, loginsKey] {
            key.font = .systemFont(ofSize: 11)
            key.textColor = .secondaryLabelColor
        }
        let logins = NSStackView(views: [loginsValue, loginsLine])
        logins.orientation = .vertical
        logins.alignment = .leading
        logins.spacing = 0
        loginsValue.widthAnchor.constraint(equalTo: logins.widthAnchor).isActive = true
        loginsLine.widthAnchor.constraint(equalTo: logins.widthAnchor).isActive = true
        let grid = NSGridView(views: [[nameKey, sessionName], [loginsKey, logins]])
        grid.rowSpacing = 4
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .leading
        grid.row(at: 1).yPlacement = .top
        grid.row(at: 0).yPlacement = .top
        fill(grid, in: sessionSection)
    }

    // MARK: Showing

    /// Shows `cards` under Waiting for You; the section goes when there are none.
    func show(cards: [RevealCardView]) {
        let current = cardsStack.arrangedSubviews
        if current.count == cards.count, zip(current, cards).allSatisfy({ $0 === $1 }) { return }
        for view in current where !cards.contains(where: { $0 === view }) {
            cardsStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (index, card) in cards.enumerated() {
            if card.superview !== cardsStack {
                cardsStack.insertArrangedSubview(card, at: index)
                card.widthAnchor.constraint(equalTo: cardsStack.widthAnchor).isActive = true
            } else if cardsStack.arrangedSubviews.firstIndex(of: card) != index {
                cardsStack.removeArrangedSubview(card)
                cardsStack.insertArrangedSubview(card, at: index)
            }
        }
        waitingSection.isHidden = cards.isEmpty
    }

    /// Shows the Tabs list. `canShowOthers` false dims the tabs outside the window and says why.
    func show(tabs: [RevealModel.TabRow], canShowOthers: Bool, session: String) {
        tabCount.stringValue = tabs.count.formatted(.number.locale(text.localizer.locale))
        tabCount.setAccessibilityLabel(text.tabCount(tabs.count))
        tableView.setAccessibilityLabel(text.tabListAccessibility(session))
        if tabs != tabRows {
            tabRows = tabs
            tableView.reloadData()
            tableHeight?.constant = CGFloat(tabs.count) * (tableView.rowHeight + tableView.intercellSpacing.height)
        }
        selectShownRow()
        tabsFootnote.isHidden = canShowOthers || !tabs.contains { !$0.isInWindow }
        tabsSection.isHidden = tabs.isEmpty
    }

    private func selectShownRow() {
        isSelectingShownRow = true
        defer { isSelectingShownRow = false }
        if let shown = tabRows.firstIndex(where: \.isShown) {
            tableView.selectRowIndexes(IndexSet(integer: shown), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
        }
    }

    /// Shows the full address of the page in front.
    func show(origin: RevealOrigin) {
        addressField.attributedStringValue = Self.address(origin)
        addressField.setAccessibilityLabel(text.addressAccessibility(origin.fullAddress))
        notSecureLine.isHidden = origin.security != .notSecure
        let opener = origin.isPopup ? origin.openerHost : nil
        openerLine.isHidden = opener == nil
        showOpenerButton.isHidden = opener == nil
        if let opener {
            openerLine.stringValue = text.openedBy(opener)
            showOpenerButton.setAccessibilityLabel(text.showOpenerAccessibility(opener))
        }
    }

    /// The full address in gray with its site in semibold, so the site stands out in a long address.
    static func address(_ origin: RevealOrigin, size: CGFloat = 11) -> NSAttributedString {
        let text = NSMutableAttributedString(string: origin.fullAddress, attributes: [
            .font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor,
        ])
        if let site = origin.site, let scheme = origin.fullAddress.range(of: "://"),
           let range = origin.fullAddress.range(of: site, range: scheme.upperBound..<origin.fullAddress.endIndex) {
            text.addAttributes([.font: NSFont.systemFont(ofSize: size, weight: .semibold), .foregroundColor: NSColor.labelColor],
                               range: NSRange(range, in: origin.fullAddress))
        }
        return text
    }

    /// Shows the session's name and where its logins come from.
    func show(session: String, logins: (value: String, line: String?)) {
        sessionName.stringValue = session
        loginsValue.stringValue = logins.value
        loginsLine.stringValue = logins.line ?? ""
        loginsLine.isHidden = logins.line == nil
        view.setAccessibilityLabel(text.sidebarAccessibility(session))
    }

    /// ⌘L: scrolls This Page into view and selects the full address. Returns whether the address took the focus.
    @discardableResult
    func focusAddress(in window: NSWindow) -> Bool {
        addressField.scrollToVisible(addressField.bounds)
        guard window.makeFirstResponder(addressField) else { return false }
        addressField.currentEditor()?.selectAll(nil)
        return true
    }

    // MARK: NSTableViewDataSource, NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int { tabRows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = RevealTabCell(text: text)
        cell.show(tabRows[row])
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        isSelectingShownRow || tabRows[row].isChoosable
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isSelectingShownRow else { return }
        let row = tableView.selectedRow
        guard tabRows.indices.contains(row), !tabRows[row].isShown, tabRows[row].isChoosable else {
            selectShownRow()
            return
        }
        onChooseTab(tabRows[row])
    }
}

/// One row of the Tabs list: a letter tile for the site, the title, the host in gray, and "Shown" on the tab in front.
final class RevealTabCell: NSTableCellView {
    private let text: RevealText
    let tile = NSTextField(labelWithString: "")
    let titleLabel = NSTextField(labelWithString: "")
    let hostLabel = NSTextField(labelWithString: "")
    let shownLabel: NSTextField

    init(text: RevealText) {
        self.text = text
        shownLabel = NSTextField(labelWithString: text.shown)
        super.init(frame: .zero)
        tile.font = .systemFont(ofSize: 10, weight: .bold)
        tile.alignment = .center
        tile.textColor = .white
        tile.drawsBackground = true
        tile.wantsLayer = true
        tile.layer?.cornerRadius = 4
        tile.setAccessibilityElement(false)
        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.lineBreakMode = .byTruncatingTail
        hostLabel.font = .systemFont(ofSize: 11)
        hostLabel.textColor = .secondaryLabelColor
        hostLabel.lineBreakMode = .byTruncatingMiddle
        shownLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        shownLabel.textColor = .secondaryLabelColor
        shownLabel.setAccessibilityElement(false)
        for label in [titleLabel, hostLabel] { label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        shownLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        shownLabel.setContentHuggingPriority(.required, for: .horizontal)
        let lines = NSStackView(views: [titleLabel, hostLabel])
        lines.orientation = .vertical
        lines.alignment = .leading
        lines.spacing = 0
        let row = NSStackView(views: [tile, lines, shownLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            tile.widthAnchor.constraint(equalToConstant: 16), tile.heightAnchor.constraint(equalToConstant: 16),
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        textField = titleLabel
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") } // l10n-ok: never shown

    func show(_ row: RevealModel.TabRow) {
        titleLabel.stringValue = row.title
        hostLabel.stringValue = row.host ?? text.noAddress
        shownLabel.isHidden = !row.isShown
        let site = row.site ?? row.host ?? row.title
        tile.stringValue = site.first.map { String($0).uppercased() } ?? "?"
        tile.backgroundColor = Self.tileColor(for: site)
        let dimmed = !row.isChoosable
        titleLabel.textColor = dimmed ? .disabledControlTextColor : .labelColor
        hostLabel.textColor = dimmed ? .disabledControlTextColor : .secondaryLabelColor
        toolTip = row.isShown || !row.isChoosable ? nil : text.tabRowTip
        setAccessibilityLabel(text.tabRowAccessibility(title: row.title, host: row.host ?? text.noAddress, shown: row.isShown))
    }

    /// A color for a site's tile, the same for every page of the site.
    static func tileColor(for site: String) -> NSColor {
        let palette: [NSColor] = [.systemGreen, .systemTeal, .systemIndigo, .systemPurple, .systemBrown, .systemBlue, .systemOrange, .systemPink]
        let sum = site.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[sum % palette.count]
    }
}
