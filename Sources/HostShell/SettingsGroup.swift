import AppKit

// Grouped rows for the Settings panes, as System Settings shows them: each group is a rounded box with an optional
// header; inside it, rows are separated by thin lines, and each row has its title on the left and its control on the
// right. A setting keeps at most one short gray line under its title; anything longer goes behind a help button (the
// standard round "?") that opens a popover. Plain AppKit with Auto Layout, standard controls and semantic colors only, so
// light mode, dark mode and Increase Contrast need no special cases.

// MARK: Help

/// What a help button shows: an optional heading over wrapping paragraphs, as a popover's content.
///
/// Every label, the heading included, wraps at a fixed width that a required constraint holds, and the content's width
/// is required too, so its height follows from the text alone. A popover sizes itself from its content's constraints when
/// it shows; with only a preferred wrapping width and no width constraint, the real popover laid the content out narrower
/// than its text was measured at, which clipped a long heading at both sides and cut paragraphs off after a few lines.
@MainActor
final class SettingsHelpViewController: NSViewController {
    /// The width the heading and the paragraphs wrap at, in points.
    static let textWidth: CGFloat = 320
    /// The space around the text, in points.
    static let inset: CGFloat = 14

    let heading: String?
    let paragraphs: [String]
    /// The column of labels: the heading, then each paragraph.
    private(set) var stack = NSStackView()

    init(heading: String?, paragraphs: [String]) {
        self.heading = heading
        self.paragraphs = paragraphs
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func loadView() {
        var labels: [NSTextField] = []
        if let heading {
            let field = NSTextField(wrappingLabelWithString: heading)
            field.font = .preferredFont(forTextStyle: .headline)
            field.setAccessibilityRole(.staticText)
            labels.append(field)
        }
        for paragraph in paragraphs {
            let field = NSTextField(wrappingLabelWithString: paragraph)
            field.font = .preferredFont(forTextStyle: .body)
            labels.append(field)
        }
        for field in labels {
            field.textColor = .labelColor
            field.preferredMaxLayoutWidth = Self.textWidth
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: Self.textWidth).isActive = true
            field.setContentCompressionResistancePriority(.required, for: .vertical)
            field.setContentHuggingPriority(.required, for: .vertical)
        }
        stack = NSStackView(views: labels)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: Self.inset, left: Self.inset, bottom: Self.inset, right: Self.inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setHuggingPriority(.required, for: .vertical)

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            container.widthAnchor.constraint(equalToConstant: Self.textWidth + 2 * Self.inset),
        ])
        view = container
        let size = container.fittingSize
        container.frame = NSRect(origin: .zero, size: size)
        container.layoutSubtreeIfNeeded()
        preferredContentSize = size
    }

    /// The labels, top to bottom: the heading, then each paragraph.
    var labels: [NSTextField] {
        _ = view
        return stack.arrangedSubviews.compactMap { $0 as? NSTextField }
    }

    /// The texts the content shows, top to bottom: the heading, then each paragraph.
    var texts: [String] {
        labels.map(\.stringValue)
    }
}

/// The standard round help button. A click opens a transient popover with the longer guidance; the popover is built on
/// the first click, never before, and reused afterward. VoiceOver reads "Help for <topic>", set on the button and on its
/// cell (the cell is the element VoiceOver meets; a label set on the button alone does not reach it).
@MainActor
final class SettingsHelpButton: NSButton {
    /// What the help explains, for the accessibility label ("1Password accounts").
    let topic: String
    let heading: String?
    let paragraphs: [String]
    /// Shows the popover anchored to the button. The real one shows it; tests replace it so nothing appears.
    var presentHelp: @MainActor (NSPopover, NSButton) -> Void = { popover, button in
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
    }
    /// The popover, once a click has built it.
    private(set) var popover: NSPopover?

    init(topic: String, heading: String? = nil, paragraphs: [String]) {
        self.topic = topic
        self.heading = heading
        self.paragraphs = paragraphs
        super.init(frame: .zero)
        title = ""
        bezelStyle = .helpButton
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(showHelp(_:))
        let label = Self.accessibilityLabel(for: topic)
        toolTip = label
        SettingsAccessibility.set(label, for: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    static func accessibilityLabel(for topic: String) -> String {
        "Help for \(topic)"
    }

    @objc func showHelp(_ sender: Any?) {
        let shown = popover ?? makePopover()
        popover = shown
        presentHelp(shown, self)
    }

    /// Closes the popover when it is shown (the pane changes or the window closes).
    func closeHelp() {
        if let popover, popover.isShown { popover.close() }
    }

    /// The popover's content, once a click has built it.
    var helpController: SettingsHelpViewController? {
        popover?.contentViewController as? SettingsHelpViewController
    }

    private func makePopover() -> NSPopover {
        let controller = SettingsHelpViewController(heading: heading, paragraphs: paragraphs)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        _ = controller.view  // loading the view measures the text and sets preferredContentSize
        popover.contentSize = controller.preferredContentSize
        return popover
    }
}

// MARK: Rows

/// One row of a group: a setting (its title and note on the left, its control and an optional help button on the right)
/// or content that spans the row (a table with its buttons), with an optional note under it. The note is one short line
/// in the secondary label color and the small system font; it wraps, if ever, within the row. The group sizes the row.
@MainActor
final class SettingsRow {
    enum Kind: Equatable {
        case setting
        case content
    }

    let kind: Kind
    /// The setting's title; nil for a content row.
    let titleLabel: NSTextField?
    /// The control on the right, or the content that spans the row.
    let control: NSView
    let noteLabel: NSTextField?
    let help: SettingsHelpButton?
    /// The row as the group stacks it.
    let view: NSStackView

    /// A setting: `title` on the left with `note` under it, `control` (and `help`) on the right.
    init(title: String, control: NSView, note: String? = nil, help: SettingsHelpButton? = nil) {
        kind = .setting
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.textColor = .labelColor
        self.titleLabel = titleLabel
        self.control = control
        self.help = help
        noteLabel = note.map(Self.noteLabel)
        let words = NSStackView(views: [titleLabel] + (noteLabel.map { [$0] } ?? []))
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 2
        let controls = NSStackView(views: [control] + (help.map { [$0] } ?? []))
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = 8
        // The space between the words and the control takes whatever the row does not need, so the control sits at the
        // row's trailing edge however wide the group is.
        let space = NSView()
        space.translatesAutoresizingMaskIntoConstraints = false
        space.heightAnchor.constraint(equalToConstant: 0).isActive = true
        space.setContentHuggingPriority(.init(1), for: .horizontal)
        space.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        words.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        controls.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        view = NSStackView(views: [words, space, controls])
        view.orientation = .horizontal
        view.alignment = .centerY
        view.distribution = .fill
        view.spacing = SettingsGroup.columnSpacing / 2
        view.edgeInsets = SettingsGroup.rowInsets
        // The row is as tall as the taller of the words and the control, with the insets above and below both.
        for side in [words, controls] {
            side.topAnchor.constraint(greaterThanOrEqualTo: view.topAnchor, constant: SettingsGroup.rowInsets.top).isActive = true
            side.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -SettingsGroup.rowInsets.bottom).isActive = true
        }
    }

    /// Content that spans the row, with `note` under it, then `status`: lines that come and go with what the content
    /// shows (the outcome of the last change, problems found). The note stays directly under the content it explains,
    /// and the status lines follow it.
    init(content: NSView, note: String? = nil, status: [NSView] = []) {
        kind = .content
        titleLabel = nil
        control = content
        help = nil
        noteLabel = note.map(Self.noteLabel)
        view = NSStackView(views: [content] + (noteLabel.map { [$0] } ?? []) + status)
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 6
        view.edgeInsets = SettingsGroup.rowInsets
    }

    /// The setting's title; nil for a content row.
    var title: String? { titleLabel?.stringValue }

    /// Wraps the note within what the control leaves of a row `width` wide (the group makes the row that wide).
    func fit(width: CGFloat) {
        view.translatesAutoresizingMaskIntoConstraints = false
        let inner = width - SettingsGroup.rowInsets.left - SettingsGroup.rowInsets.right
        switch kind {
        case .setting:
            let controls = view.arrangedSubviews.last?.fittingSize.width ?? 0
            noteLabel?.preferredMaxLayoutWidth = max(0, inner - controls - SettingsGroup.columnSpacing)
        case .content:
            noteLabel?.preferredMaxLayoutWidth = inner
        }
    }

    /// A note: one short line in the secondary label color and the small system font.
    static func noteLabel(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        field.textColor = .secondaryLabelColor
        return field
    }
}

// MARK: Groups

/// A group of rows in a rounded box (a quaternary system fill with a separator-colored edge), with an optional header
/// (a bold title and an optional help button at its trailing end) above the box and a separator between rows.
@MainActor
final class SettingsGroup {
    static let cornerRadius: CGFloat = 8
    /// The box's edge, inside which its rows sit.
    static let borderWidth: CGFloat = 1
    /// The space around a row's contents inside the box; separators are inset by the same amount on both sides.
    static let rowInsets = NSEdgeInsets(top: 9, left: 12, bottom: 9, right: 12)
    /// The least space between a setting's words and its control.
    static let columnSpacing: CGFloat = 16

    let title: String?
    let help: SettingsHelpButton?
    let rows: [SettingsRow]
    /// The header (when there is a title or help) and the box, stacked.
    let view: NSStackView
    let headerLabel: NSTextField?
    let box: NSBox
    /// The rows and the separators between them, top to bottom.
    let rowsStack: NSStackView
    private(set) var separators: [NSBox] = []

    /// The width of a row in a group of `width`: the box less its edge.
    static func rowWidth(groupWidth width: CGFloat = SettingsLayout.contentWidth) -> CGFloat {
        width - 2 * borderWidth
    }

    /// The width a content row's content has in a group of `width`.
    static func contentWidth(groupWidth width: CGFloat = SettingsLayout.contentWidth) -> CGFloat {
        rowWidth(groupWidth: width) - rowInsets.left - rowInsets.right
    }

    init(title: String?, help: SettingsHelpButton? = nil, rows: [SettingsRow], width: CGFloat = SettingsLayout.contentWidth) {
        self.title = title
        self.help = help
        self.rows = rows
        headerLabel = title.map(PersonWindowLayout.heading)

        rowsStack = NSStackView()
        rowsStack.orientation = .vertical
        rowsStack.alignment = .centerX
        rowsStack.spacing = 0
        rowsStack.translatesAutoresizingMaskIntoConstraints = false
        for (index, row) in rows.enumerated() {
            if index > 0 {
                let line = NSBox()
                line.boxType = .separator
                line.translatesAutoresizingMaskIntoConstraints = false
                rowsStack.addArrangedSubview(line)
                line.widthAnchor.constraint(equalTo: rowsStack.widthAnchor, constant: -Self.rowInsets.left - Self.rowInsets.right)
                    .isActive = true
                separators.append(line)
            }
            row.fit(width: Self.rowWidth(groupWidth: width))
            rowsStack.addArrangedSubview(row.view)
            row.view.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
        }

        box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.cornerRadius = Self.cornerRadius
        box.borderWidth = Self.borderWidth
        box.borderColor = .separatorColor
        box.fillColor = .quaternarySystemFill
        box.contentViewMargins = .zero
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: width).isActive = true
        let content = box.contentView ?? box
        content.addSubview(rowsStack)
        NSLayoutConstraint.activate([
            rowsStack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            rowsStack.topAnchor.constraint(equalTo: content.topAnchor),
            rowsStack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        var views: [NSView] = []
        if headerLabel != nil || help != nil {
            let header = NSStackView()
            header.orientation = .horizontal
            header.alignment = .centerY
            header.distribution = .gravityAreas
            header.edgeInsets = NSEdgeInsets(top: 0, left: Self.rowInsets.left, bottom: 0, right: Self.rowInsets.right / 2)
            if let headerLabel { header.addView(headerLabel, in: .leading) }
            if let help { header.addView(help, in: .trailing) }
            header.translatesAutoresizingMaskIntoConstraints = false
            header.widthAnchor.constraint(equalToConstant: width).isActive = true
            views.append(header)
        }
        views.append(box)
        view = NSStackView(views: views)
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 6
    }

    /// The help buttons of the header and the rows.
    var helpButtons: [SettingsHelpButton] {
        (help.map { [$0] } ?? []) + rows.compactMap(\.help)
    }
}

// MARK: Accessibility

/// Where Settings controls get their VoiceOver label. AppKit's VoiceOver reads a button's, pop-up's or segmented
/// control's cell, so a label set only on the view does not reach it: the label (and help) goes on the view, which
/// scripting and tests ask, and on the cell, which VoiceOver reads.
@MainActor
enum SettingsAccessibility {
    /// Sets `label` (and `help`, when given) on `control` and on its cell.
    static func set(_ label: String, help: String? = nil, for control: NSControl) {
        control.setAccessibilityLabel(label)
        control.cell?.setAccessibilityLabel(label)
        guard let help else { return }
        control.setAccessibilityHelp(help)
        control.cell?.setAccessibilityHelp(help)
    }

    /// The label VoiceOver reads for `control`: the cell's, which is the element it meets; the view's when it has no cell
    /// (a switch).
    static func read(_ control: NSControl) -> String? {
        control.cell?.accessibilityLabel() ?? control.accessibilityLabel()
    }

    /// Every button, pop-up and segmented control in `view`'s tree, depth first (a table's rows are not in the tree until
    /// they are made, so tests build them with the data source).
    static func controls(in view: NSView) -> [NSControl] {
        let own: [NSControl] = (view is NSButton || view is NSPopUpButton || view is NSSegmentedControl) ? [view as! NSControl] : []
        return own + view.subviews.flatMap(controls(in:))
    }
}
