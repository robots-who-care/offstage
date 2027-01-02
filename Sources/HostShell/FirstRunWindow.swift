import AppKit

/// The first run (ofs-ml8.18): one short window that explains the menubar icon's
/// five states. How to bring the icon back sits behind the standard help button (the round "?"), which shows it in a
/// popover (the user's changes of 2026-12-28). It asks for nothing. Skip (Escape) and the close button dismiss it; Show
/// Menu (Return) dismisses it and opens the status menu, so the person sees where Offstage lives. Whatever the person
/// chooses, `onOutcome` hears it once, as the window closes. Building it shows nothing; `PersonWindowCoordinator`
/// presents it.
@MainActor
final class FirstRunWindowController: NSObject, NSWindowDelegate {
    static var windowTitle: String { FirstRunText(.standard).windowTitle }
    static var statesHeading: String { FirstRunText(.standard).statesHeading }
    static var restoreHeading: String { FirstRunText(.standard).restoreHeading }
    static var restore: String { FirstRunText(.standard).restore }
    static var skipTitle: String { FirstRunText(.standard).skipTitle }
    static var showMenuTitle: String { FirstRunText(.standard).showMenuTitle }

    /// What each state looks like and means, in words, so no state is told by color alone.
    static var stateLines: [(state: StatusIconState, text: String)] { FirstRunText(.standard).stateLines }

    /// Every person-facing string of the window, read through the localizer the window was built with.
    let text: FirstRunText

    let window: NSWindow
    let skipButton: NSButton
    let showMenuButton: NSButton
    /// The standard help button; it shows `restoreHeading` and `restore` in a popover.
    let helpButton: NSButton
    /// Shows the popover anchored to the help button. The real one shows it; tests replace it so nothing appears.
    var presentHelp: @MainActor (NSPopover, NSButton) -> Void = { popover, button in
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
    }
    /// The popover while it exists.
    private(set) var helpPopover: NSPopover?
    /// The state rows' icons, in `stateLines` order (empty without the bundled glyphs), for tests.
    private(set) var stateImageViews: [NSImageView] = []
    private var outcome: FirstRunRecord.Outcome?
    private var hasReported = false
    private let onOutcome: @MainActor (FirstRunRecord.Outcome) -> Void

    /// `renderer` draws the state icons; nil (no bundled glyphs) leaves the rows as words only.
    init(renderer: StatusIconRenderer?, localizer: Localizer = .standard,
         onOutcome: @escaping @MainActor (FirstRunRecord.Outcome) -> Void) {
        self.onOutcome = onOutcome
        let strings = FirstRunText(localizer)
        text = strings
        window = PersonWindowLayout.makeWindow(title: strings.windowTitle)
        skipButton = NSButton(title: strings.skipTitle, target: nil, action: nil)
        showMenuButton = NSButton(title: strings.showMenuTitle, target: nil, action: nil)
        helpButton = NSButton(title: "", target: nil, action: nil)
        super.init()
        helpButton.bezelStyle = .helpButton
        helpButton.target = self
        helpButton.action = #selector(showHelp(_:))
        helpButton.toolTip = text.restoreHeading
        helpButton.setAccessibilityLabel(text.restoreHeading)
        window.delegate = self
        skipButton.target = self
        skipButton.action = #selector(skip(_:))
        skipButton.keyEquivalent = "\u{1b}"
        showMenuButton.target = self
        showMenuButton.action = #selector(showMenu(_:))
        showMenuButton.keyEquivalent = "\r"
        var rows: [NSView] = [PersonWindowLayout.heading(text.statesHeading)]
        rows += text.stateLines.map { stateRow($0.state, text: $0.text, renderer: renderer) }
        let buttons = PersonWindowLayout.buttonRow([skipButton, showMenuButton])
        // The help button goes at the left edge, as macOS places it, before the row's spacer.
        buttons.insertArrangedSubview(helpButton, at: 0)
        rows.append(buttons)
        PersonWindowLayout.install(rows, in: window)
        window.initialFirstResponder = showMenuButton
    }

    /// Shows how to bring the icon back, in a popover anchored to the help button.
    @objc func showHelp(_ sender: Any?) {
        let popover = helpPopover ?? makeHelpPopover()
        helpPopover = popover
        presentHelp(popover, helpButton)
    }

    /// The help text the popover shows, as its labels hold it.
    var helpTexts: [String] {
        guard let stack = helpPopover?.contentViewController?.view as? NSStackView else { return [] }
        return stack.arrangedSubviews.compactMap { ($0 as? NSTextField)?.stringValue }
    }

    private func makeHelpPopover() -> NSPopover {
        let stack = NSStackView(views: [PersonWindowLayout.heading(text.restoreHeading), Self.helpBody(text.restore)])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        let controller = NSViewController()
        controller.view = stack
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.contentSize = stack.fittingSize
        return popover
    }

    private static func helpBody(_ text: String) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.preferredMaxLayoutWidth = 300
        field.font = .preferredFont(forTextStyle: .body)
        return field
    }

    @objc func skip(_ sender: Any?) {
        finish(.skipped)
    }

    @objc func showMenu(_ sender: Any?) {
        finish(.finished)
    }

    func windowWillClose(_ notification: Notification) {
        closeHelp()
        report(outcome ?? .closed)
    }

    private func closeHelp() {
        if let helpPopover, helpPopover.isShown { helpPopover.close() }
    }

    private func finish(_ chosen: FirstRunRecord.Outcome) {
        outcome = chosen
        closeHelp()
        window.close()
        // A window that was never ordered in may not announce its closing.
        report(chosen)
    }

    private func report(_ chosen: FirstRunRecord.Outcome) {
        guard !hasReported else { return }
        hasReported = true
        onOutcome(chosen)
    }

    private func stateRow(_ state: StatusIconState, text: String, renderer: StatusIconRenderer?) -> NSView {
        // Wrapping, so a longer translation runs onto a second line instead of being clipped.
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.preferredMaxLayoutWidth = PersonWindowLayout.contentWidth
        guard let renderer else { return label }
        let icon = renderer.icon(for: state)
        icon.image.accessibilityDescription = state.accessibilityDescription
        let imageView = NSImageView(image: icon.image)
        imageView.imageScaling = .scaleProportionallyDown
        if icon.image.isTemplate { imageView.contentTintColor = icon.appearsDisabled ? .tertiaryLabelColor : .labelColor }
        imageView.setAccessibilityLabel(state.accessibilityDescription)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.widthAnchor.constraint(equalToConstant: StatusIconRenderer.pointSize.width).isActive = true
        imageView.heightAnchor.constraint(equalToConstant: StatusIconRenderer.pointSize.height).isActive = true
        stateImageViews.append(imageView)
        let row = NSStackView(views: [imageView, label])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        label.preferredMaxLayoutWidth = PersonWindowLayout.contentWidth - StatusIconRenderer.pointSize.width - row.spacing
        return row
    }
}

/// The window's strings, one place for the keys and the translator comments (table FirstRun).
struct FirstRunText {
    static let table = "FirstRun" // l10n-ok: the table name
    let localizer: Localizer

    init(_ localizer: Localizer) {
        self.localizer = localizer
    }

    private func string(_ key: String, _ comment: StaticString) -> String {
        localizer.string(key, table: Self.table, comment: comment)
    }

    var windowTitle: String { string("firstRun.windowTitle", "Title of the welcome window shown on first launch.") }
    var statesHeading: String {
        string("firstRun.statesHeading", "Heading above the list that explains the five looks of the menu bar icon.")
    }
    var restoreHeading: String {
        string("firstRun.restoreHeading", "Heading of the help popover, and the help button's tooltip and VoiceOver label.")
    }
    var skipTitle: String { string("firstRun.skip", "Button that closes the welcome window without opening the menu.") }
    var showMenuTitle: String {
        string("firstRun.showMenu", "Button that closes the welcome window and opens the status menu.")
    }

    /// The four help steps, as one paragraph in the popover.
    var restore: String {
        [MenuBarIconHelp.restoreSteps(in: localizer), MenuBarIconHelp.crowdedBar(in: localizer),
         MenuBarIconHelp.hiddenMenuBar(in: localizer), MenuBarIconHelp.reopen(in: localizer)].joined(separator: " ") // l10n-ok: a space between sentences
    }

    var stateLines: [(state: StatusIconState, text: String)] {
        [
            (.noSessions, string("firstRun.state.noSessions", "Icon state: no sessions exist; the icon is a dimmed outline.")),
            (.waiting, string("firstRun.state.waiting", "Icon state: sessions wait in the background; the icon is an outline.")),
            (.acting, string("firstRun.state.acting", "Icon state: an AI agent is working in a session; the icon is filled.")),
            (.needsYou, string("firstRun.state.needsYou", "Icon state: a session needs the person; the icon is filled with an orange dot.")),
            (.pausedOrError, string("firstRun.state.pausedOrError", "Icon state: paused, or something is wrong; the icon has a slash through it.")),
        ]
    }
}
