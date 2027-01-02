import AppKit

/// The row of icon buttons at the bottom of the status menu (ofs-ml8.29, ofs-1q4): a circled pause for Pause Agents, a
/// gear for Settings… and a circled ✕ for Quit Offstage, at the trailing edge, as other menu bar utilities place them.
/// While every agent is paused the first button is Resume Agents (a circled play symbol in the accent color), and, when
/// the menu lists sessions, "Agents paused" shows in secondary text just before it, beside the button it explains.
///
/// It is the view of one menu item. Each button sends the action of a hidden item of the same menu, the item that also
/// carries the key equivalent, so a click, the shortcut and the fallback window's button all do the same thing. A click
/// first ends the menu's tracking, then sends the action once the tracking loop is over, as choosing an ordinary item
/// does: Settings opens with the menu already gone, and Quit does not begin inside the menu's loop. Outside a menu the
/// action is sent at once. Building the row shows nothing.
///
/// A click is ignored until the pointer has moved since the menu opened, or since the person's answer last changed the
/// open menu (the status menu's `MenuPointerGuard`, ofs-ly1): the last answer takes the Waiting for You section away,
/// and the row can come to lie under the pointer that clicked the answer. An accessibility press is not held back.
@MainActor
final class StatusMenuActionRow: NSView {
    /// What one button shows and says: its SF Symbol, the label VoiceOver reads, and the tooltip (which names the shortcut
    /// where there is one).
    struct Action: Equatable {
        let symbolName: String
        let label: String
        let toolTip: String
        /// Drawn in the accent color rather than the secondary label color: Resume Agents, while paused.
        var isTinted = false

        static func settings(_ strings: MenuStrings) -> Action {
            Action(symbolName: "gearshape", label: strings.settings, toolTip: strings.settingsToolTip)
        }
        static func quit(_ strings: MenuStrings) -> Action {
            Action(symbolName: "xmark.circle", label: strings.quit, toolTip: strings.quitToolTip)
        }
        static func pause(_ strings: MenuStrings) -> Action {
            Action(symbolName: "pause.circle", label: strings.pause, toolTip: strings.pauseToolTip)
        }
        static func resume(_ strings: MenuStrings) -> Action {
            Action(symbolName: "play.circle", label: strings.resume, toolTip: strings.resumeToolTip, isTinted: true)
        }

        static var settings: Action { settings(MenuStrings()) }
        static var quit: Action { quit(MenuStrings()) }
        static var pause: Action { pause(MenuStrings()) }
        static var resume: Action { resume(MenuStrings()) }
    }

    /// One button of the row and the hidden item whose action it sends.
    struct Control {
        /// What the button shows now (the pause button's changes while paused).
        fileprivate(set) var action: Action
        let button: NSButton
        let item: NSMenuItem
    }

    /// The menu item's title. The row draws no text of its own but the paused note; the title names the item to VoiceOver
    /// and in `StatusMenu.titles`.
    static var itemTitle: String { MenuStrings().iconRow }
    /// The row's height, about that of a standard menu item with some room for the hover border.
    static let height: CGFloat = 30
    static let symbolPointSize: CGFloat = 15
    /// The gap between the last button and the row's trailing edge, and the least before the first button.
    static let edgeInset: CGFloat = 12
    static let buttonSize = NSSize(width: 28, height: 24)
    private static let spacing: CGFloat = 2

    /// The buttons, leading to trailing.
    private(set) var controls: [Control]
    /// "Agents paused", just before the buttons: shown while paused and the menu lists sessions (`showPaused`).
    let pausedNote: NSTextField
    /// The buttons' stack, at the trailing edge.
    private let buttonStack: NSStackView
    /// Whether the pause button shows Resume Agents.
    private(set) var showsPaused = false
    /// Opens the person-initiated span for a press and returns what ends it (ofs-87b). Every way of pressing a button
    /// enters it first: a click, and the accessibility press VoiceOver sends, which has no mouse event.
    var beginPersonAction: PersonActionBegin?
    /// Told whether the pointer has moved since the menu opened or the last swap; nil allows every click.
    weak var pointerGuard: MenuPointerGuard?
    /// How many clicks the row took and ignored, for the tests.
    private(set) var ignoredClicks = 0

    /// One button per action, in order, each sending the action of the item beside it. `pausedNote` is the words shown
    /// before the buttons while paused.
    init(_ actions: [(action: Action, item: NSMenuItem)], pausedNote note: String = MenuStrings().agentsPaused) {
        let controls = actions.map { Control(action: $0.action, button: Self.makeButton(for: $0.action), item: $0.item) }
        self.controls = controls
        buttonStack = NSStackView(views: controls.map(\.button))
        pausedNote = NSTextField(labelWithString: note)
        let buttonsWidth = CGFloat(actions.count) * Self.buttonSize.width + CGFloat(max(actions.count - 1, 0)) * Self.spacing
        // The least width: the buttons with their trailing inset, and room before them for the note's inset and gap.
        let width = buttonsWidth + Self.edgeInset + max(Self.edgeInset, Self.noteInset + Self.noteGap)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        // The menu makes every item as wide as the widest; the buttons stay at the trailing edge.
        autoresizingMask = [.width]
        for (index, control) in controls.enumerated() {
            control.button.tag = index
            control.button.target = self
            control.button.action = #selector(chooseControl(_:))
            (control.button as? ActionRowButton)?.onAccessibilityPress = { [weak self] button in self?.press(button) }
        }
        let stack = buttonStack
        stack.orientation = .horizontal
        stack.spacing = Self.spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // The note sits just before the first button, the Resume button it explains, and never pushes the buttons: a long
        // translation is cut at its start, so its end stays beside the button, and the whole of it is in the tooltip.
        pausedNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        pausedNote.textColor = .secondaryLabelColor
        pausedNote.lineBreakMode = .byTruncatingHead
        pausedNote.toolTip = note
        pausedNote.isHidden = true
        pausedNote.translatesAutoresizingMaskIntoConstraints = false
        pausedNote.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pausedNote.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        // VoiceOver reads the Resume button's label, which says the same; the note is for the eye.
        pausedNote.setAccessibilityElement(false)
        addSubview(pausedNote)
        // Leading and trailing follow the layout direction, so right to left the note sits on the buttons' right. Should the
        // row ever be narrower than its least width, the buttons keep their place and the note shrinks to nothing.
        let noteInset = pausedNote.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: Self.noteInset)
        noteInset.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.edgeInset),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            pausedNote.trailingAnchor.constraint(equalTo: stack.leadingAnchor, constant: -Self.noteGap),
            noteInset,
            pausedNote.widthAnchor.constraint(greaterThanOrEqualToConstant: 0),
            pausedNote.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        followLayoutDirection()
    }

    /// The least gap between the row's leading edge and the paused note (a standard row's text inset), and the gap
    /// between the note and the first button.
    static let noteInset: CGFloat = 14
    static let noteGap: CGFloat = 8

    override var userInterfaceLayoutDirection: NSUserInterfaceLayoutDirection {
        didSet { followLayoutDirection() }
    }

    /// Gives the note and the buttons' stack the row's layout direction (the app's, unless set), and sets the note's text
    /// against its trailing edge, toward the buttons.
    private func followLayoutDirection() {
        let direction = userInterfaceLayoutDirection
        buttonStack.userInterfaceLayoutDirection = direction
        pausedNote.userInterfaceLayoutDirection = direction
        pausedNote.alignment = direction == .rightToLeft ? .left : .right
        needsLayout = true
    }

    /// Shows the pause button as Resume Agents while `paused` (or Pause Agents), with the `resume` or `pause` action's
    /// symbol, label, tooltip and tint, and the paused note while `paused` and `showsNote`. The same state changes nothing.
    func showPaused(_ paused: Bool, pause: Action, resume: Action, showsNote: Bool) {
        showsPaused = paused
        pausedNote.isHidden = !(paused && showsNote)
        guard let index = controls.firstIndex(where: { $0.action == pause || $0.action == resume }) else { return }
        let action = paused ? resume : pause
        guard controls[index].action != action else { return }
        controls[index].action = action
        Self.configure(controls[index].button, for: action)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used") // l10n-ok: never shown
    }

    /// A click on one of the buttons (the button's action): ignored while the pointer guard holds clicks back, else as
    /// `press(_:)`. (Not `perform(_:)`; see `MenuItemAction`.)
    @objc(chooseControl:) func chooseControl(_ sender: NSButton) {
        guard pointerGuard?.allowsClick() ?? true else {
            ignoredClicks += 1
            return
        }
        press(sender)
    }

    /// A press of one of the buttons, by a click or through its accessibility element: ends the menu's tracking, then
    /// sends the button's item's action once the tracking loop has ended (the next turn of the run loop in its default or
    /// modal mode, which a menu's tracking mode is not). Outside a menu it sends the action at once.
    func press(_ sender: NSButton) {
        guard controls.indices.contains(sender.tag) else { return }
        let index = sender.tag
        // The span opens before the menu ends and stays open until the action has run, so what the action and the
        // menu's closing cause (activation, a window) is filed as the person's.
        let end = beginPersonAction?()
        guard let menu = enclosingMenuItem?.menu else {
            sendAction(of: index)
            end?()
            return
        }
        menu.cancelTracking()
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated {
                self.sendAction(of: index)
                end?()
            }
        }
    }

    /// Sends the action of control `index`'s item to its target, as choosing the item in the menu would.
    private func sendAction(of index: Int) {
        MenuItemAction(item: controls[index].item).sendItemAction(controls[index].button)
    }

    /// An image-only button that draws no border until the pointer is over it, in the secondary label color. Without
    /// the symbol it shows the label as text, so it is never blank.
    private static func makeButton(for action: Action) -> NSButton {
        let button = ActionRowButton(title: "", target: nil, action: nil)
        button.bezelStyle = .accessoryBar
        button.isBordered = true
        button.setAccessibilityRole(.button)
        configure(button, for: action)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: buttonSize.width),
            button.heightAnchor.constraint(equalToConstant: buttonSize.height),
        ])
        return button
    }

    /// Gives `button` the action's symbol (or its label as text when the system has no such symbol), tooltip, VoiceOver
    /// label and color. A tinted action (Resume Agents) is drawn in the accent color with its border always shown, so the
    /// paused state reads at a glance; the others show their border only under the pointer.
    private static func configure(_ button: NSButton, for action: Action) {
        let configuration = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular)
        if let image = NSImage(systemSymbolName: action.symbolName, accessibilityDescription: action.label)?
            .withSymbolConfiguration(configuration) {
            image.isTemplate = true
            button.image = image
            button.title = ""
            button.imagePosition = .imageOnly
        } else {
            button.image = nil
            button.title = action.label
            button.imagePosition = .noImage
        }
        button.showsBorderOnlyWhileMouseInside = !action.isTinted
        button.contentTintColor = action.isTinted ? .controlAccentColor : .secondaryLabelColor
        button.toolTip = action.toolTip
        button.setAccessibilityLabel(action.label)
    }
}

/// Opens the person-initiated span for something the person did and returns what ends it (ofs-87b).
typealias PersonActionBegin = @MainActor () -> @MainActor () -> Void

/// A row button whose accessibility press goes through the row's `press(_:)`, the entry a click uses once the pointer
/// guard let it through, so VoiceOver's press opens the person span like a mouse click does.
@MainActor
final class ActionRowButton: NSButton {
    var onAccessibilityPress: (@MainActor (NSButton) -> Void)?

    override func accessibilityPerformPress() -> Bool {
        guard let onAccessibilityPress else { return super.accessibilityPerformPress() }
        onAccessibilityPress(self)
        return true
    }
}
