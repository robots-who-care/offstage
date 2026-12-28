import AppKit

/// The first run (ofs-ml8.18; docs/macos-design.md, "First run"): one short window that explains the menubar icon, its
/// five states and how to bring it back. It asks for nothing. Skip (Escape) and the close button dismiss it; Show Menu
/// (Return) dismisses it and opens the status menu, so the person sees where Offstage lives. Whatever the person
/// chooses, `onOutcome` hears it once, as the window closes. Building it shows nothing; `PersonWindowCoordinator`
/// presents it.
@MainActor
final class FirstRunWindowController: NSObject, NSWindowDelegate {
    static let windowTitle = "Welcome to Offstage"
    static let heading = "Offstage works from the menu bar"
    static let intro = "It has no Dock icon. The spotlight icon in the menu bar shows what your Claude Code sessions "
        + "are doing, and clicking it opens a menu that lists them."
    static let statesHeading = "What the icon shows"
    static let restoreHeading = "If you can't find the icon"
    static let restore = MenuBarIconHelp.restoreSteps + " " + MenuBarIconHelp.crowdedBar + " " + MenuBarIconHelp.reopen
    static let skipTitle = "Skip"
    static let showMenuTitle = "Show Menu"

    /// What each state looks like and means, in words, so no state is told by colour alone.
    static let stateLines: [(state: StatusIconState, text: String)] = [
        (.noSessions, "Dimmed outline: no sessions"),
        (.waiting, "Outline: sessions are waiting offstage"),
        (.acting, "Filled: an agent is acting"),
        (.needsYou, "Filled with an orange dot: a session needs you"),
        (.pausedOrError, "Slashed: paused, or something needs attention"),
    ]

    let window: NSWindow
    let skipButton: NSButton
    let showMenuButton: NSButton
    /// The state rows' icons, in `stateLines` order (empty without the bundled glyphs), for tests.
    private(set) var stateImageViews: [NSImageView] = []
    private var outcome: FirstRunRecord.Outcome?
    private var hasReported = false
    private let onOutcome: @MainActor (FirstRunRecord.Outcome) -> Void

    /// `renderer` draws the state icons; nil (no bundled glyphs) leaves the rows as words only.
    init(renderer: StatusIconRenderer?, onOutcome: @escaping @MainActor (FirstRunRecord.Outcome) -> Void) {
        self.onOutcome = onOutcome
        window = PersonWindowLayout.makeWindow(title: Self.windowTitle)
        skipButton = NSButton(title: Self.skipTitle, target: nil, action: nil)
        showMenuButton = NSButton(title: Self.showMenuTitle, target: nil, action: nil)
        super.init()
        window.delegate = self
        skipButton.target = self
        skipButton.action = #selector(skip(_:))
        skipButton.keyEquivalent = "\u{1b}"
        showMenuButton.target = self
        showMenuButton.action = #selector(showMenu(_:))
        showMenuButton.keyEquivalent = "\r"
        var rows: [NSView] = [
            PersonWindowLayout.heading(Self.heading), PersonWindowLayout.body(Self.intro),
            PersonWindowLayout.heading(Self.statesHeading),
        ]
        rows += Self.stateLines.map { stateRow($0.state, text: $0.text, renderer: renderer) }
        rows += [
            PersonWindowLayout.heading(Self.restoreHeading), PersonWindowLayout.body(Self.restore),
            PersonWindowLayout.buttonRow([skipButton, showMenuButton]),
        ]
        PersonWindowLayout.install(rows, in: window)
        window.initialFirstResponder = showMenuButton
    }

    @objc func skip(_ sender: Any?) {
        finish(.skipped)
    }

    @objc func showMenu(_ sender: Any?) {
        finish(.finished)
    }

    func windowWillClose(_ notification: Notification) {
        report(outcome ?? .closed)
    }

    private func finish(_ chosen: FirstRunRecord.Outcome) {
        outcome = chosen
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
        let label = NSTextField(labelWithString: text)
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
        return row
    }
}
