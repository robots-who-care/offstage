import AppKit

/// The row of icon buttons at the bottom of the status menu (ofs-ml8.29): a gear for Settings… and a circled ✕ for Quit
/// Offstage, at the trailing edge, as other menu bar utilities place them (docs/decisions.md, "Icon row").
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
        guard let menu = enclosingMenuItem?.menu else {
            sendAction(of: index)
            return
        }
        menu.cancelTracking()
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated { self.sendAction(of: index) }
        }
    }

    /// Sends the action of control `index`'s item to its target, as choosing the item in the menu would.
    private func sendAction(of index: Int) {
        MenuItemAction(item: controls[index].item).sendItemAction(controls[index].button)
    }

    /// An image-only button that draws no border until the pointer is over it, in the secondary label colour. Without
    /// the symbol it shows the label as text, so it is never blank.
    private static func makeButton(for action: Action) -> NSButton {
        let button: NSButton
        let configuration = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular)
        if let image = NSImage(systemSymbolName: action.symbolName, accessibilityDescription: action.label)?
            .withSymbolConfiguration(configuration) {
            image.isTemplate = true
            button = NSButton(image: image, target: nil, action: nil)
            button.title = ""
            button.imagePosition = .imageOnly
        } else {
            button = NSButton(title: action.label, target: nil, action: nil)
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
