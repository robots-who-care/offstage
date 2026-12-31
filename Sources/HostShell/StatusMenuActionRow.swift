import AppKit

/// The row of icon buttons at the bottom of the status menu (ofs-ml8.29): a gear for Settings… and a circled ✕ for Quit
/// Offstage, at the trailing edge, as other menu bar utilities place them.
///
/// It is the view of one menu item. Each button sends the action of a hidden item of the same menu, the item that also
/// carries the key equivalent, so a click, the shortcut and the fallback window's button all do the same thing. A click
/// first ends the menu's tracking, then sends the action once the tracking loop is over, as choosing an ordinary item
/// does: Settings opens with the menu already gone, and Quit does not begin inside the menu's loop. Outside a menu the
/// action is sent at once. Building the row shows nothing.
@MainActor
final class StatusMenuActionRow: NSView {
    /// What one button shows and says: its SF Symbol, the label VoiceOver reads, and the tooltip that names the shortcut.
    struct Action: Equatable {
        let symbolName: String
        let label: String
        let toolTip: String

        @MainActor static let settings = Action(symbolName: "gearshape", label: StatusMenu.settingsTitle, toolTip: "Settings… (⌘,)")
        @MainActor static let quit = Action(symbolName: "xmark.circle", label: StatusMenu.quitTitle, toolTip: "Quit Offstage (⌘Q)")
    }

    /// One button of the row and the hidden item whose action it sends.
    struct Control {
        let action: Action
        let button: NSButton
        let item: NSMenuItem
    }

    /// The menu item's title. The row draws no text; the title names the item to VoiceOver and in `StatusMenu.titles`.
    static let itemTitle = "Settings and Quit"
    /// The row's height, about that of a standard menu item with some room for the hover border.
    static let height: CGFloat = 30
    static let symbolPointSize: CGFloat = 15
    /// The gap between the last button and the row's trailing edge, and the least before the first button.
    static let edgeInset: CGFloat = 12
    static let buttonSize = NSSize(width: 28, height: 24)
    private static let spacing: CGFloat = 2

    /// The buttons, leading to trailing.
    let controls: [Control]
    /// Opens the person-initiated span for a press and returns what ends it (ofs-87b). Every way of pressing a button
    /// enters it first: a click, and the accessibility press VoiceOver sends, which has no mouse event.
    var beginPersonAction: PersonActionBegin?

    /// One button per action, in order, each sending the action of the item beside it.
    init(_ actions: [(action: Action, item: NSMenuItem)]) {
        controls = actions.map { Control(action: $0.action, button: Self.makeButton(for: $0.action), item: $0.item) }
        let buttonsWidth = CGFloat(actions.count) * Self.buttonSize.width + CGFloat(max(actions.count - 1, 0)) * Self.spacing
        super.init(frame: NSRect(x: 0, y: 0, width: buttonsWidth + 2 * Self.edgeInset, height: Self.height))
        // The menu makes every item as wide as the widest; the buttons stay at the trailing edge.
        autoresizingMask = [.width]
        for (index, control) in controls.enumerated() {
            control.button.tag = index
            control.button.target = self
            control.button.action = #selector(chooseControl(_:))
            (control.button as? ActionRowButton)?.onAccessibilityPress = { [weak self] button in self?.chooseControl(button) }
        }
        let stack = NSStackView(views: controls.map(\.button))
        stack.orientation = .horizontal
        stack.spacing = Self.spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.edgeInset),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("not used")
    }

    /// A click on one of the buttons: ends the menu's tracking, then sends the button's item's action once the tracking
    /// loop has ended (the next turn of the run loop in its default or modal mode, which a menu's tracking mode is
    /// not). Outside a menu it sends the action at once. (Not `perform(_:)`; see `MenuItemAction`.)
    @objc(chooseControl:) func chooseControl(_ sender: NSButton) {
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
        let button: ActionRowButton
        let configuration = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular)
        if let image = NSImage(systemSymbolName: action.symbolName, accessibilityDescription: action.label)?
            .withSymbolConfiguration(configuration) {
            image.isTemplate = true
            button = ActionRowButton(image: image, target: nil, action: nil)
            button.title = ""
            button.imagePosition = .imageOnly
        } else {
            button = ActionRowButton(title: action.label, target: nil, action: nil)
        }
        button.bezelStyle = .accessoryBar
        button.isBordered = true
        button.showsBorderOnlyWhileMouseInside = true
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = action.toolTip
        button.setAccessibilityLabel(action.label)
        button.setAccessibilityRole(.button)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: buttonSize.width),
            button.heightAnchor.constraint(equalToConstant: buttonSize.height),
        ])
        return button
    }
}

/// Opens the person-initiated span for something the person did and returns what ends it (ofs-87b).
typealias PersonActionBegin = @MainActor () -> @MainActor () -> Void

/// A row button whose accessibility press goes through the row's `chooseControl(_:)`, the entry a click uses, so
/// VoiceOver's press opens the person span like a mouse click does.
@MainActor
final class ActionRowButton: NSButton {
    var onAccessibilityPress: (@MainActor (NSButton) -> Void)?

    override func accessibilityPerformPress() -> Bool {
        guard let onAccessibilityPress else { return super.accessibilityPerformPress() }
        onAccessibilityPress(self)
        return true
    }
}
