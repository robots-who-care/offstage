import AppKit

/// The words the reopen fallback window and the first run share (docs/macos-design.md: verb-led title-case buttons,
/// sentence case elsewhere). "Allow in the Menu Bar" is System Settings' wording on macOS 26 (a secondary source,
/// docs/macos-design.md); the sitting checks it on macOS 27 (ofs-ml8.18).
enum MenuBarIconHelp {
    /// How to bring the icon back.
    static let restoreSteps = "Open System Settings, choose Menu Bar, and turn on Offstage under Allow in the Menu Bar."
    /// Why it can be missing even when it is allowed.
    static let crowdedBar = "When the menu bar is full, macOS hides some icons until there is room."
    /// The second way in.
    static let reopen = "You can always open Offstage again from Finder or Spotlight to reach its menu."
}

/// Layout shared by the two windows: standard controls in a vertical stack, nothing custom.
@MainActor
enum PersonWindowLayout {
    static let contentWidth: CGFloat = 400
    static let margin: CGFloat = 20

    /// A titled, closable window that is neither resizable nor minimizable (so its minimize and zoom buttons are
    /// dimmed), kept when closed (its controller lets it go), on the Space the person is on, over a full-screen app too.
    /// Deferred: it reaches the window server only when first ordered in, so building it shows nothing.
    static func makeWindow(title: String, width: CGFloat = contentWidth + 2 * margin) -> PersonWindow {
        let window = PersonWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
            styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = title
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        return window
    }

    /// A vertical stack with the standard margins, as the window's content view, sized to fit.
    static func install(_ rows: [NSView], in window: NSWindow) {
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: margin, left: margin, bottom: margin, right: margin)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: contentWidth + 2 * margin).isActive = true
        window.contentView = stack
        window.setContentSize(stack.fittingSize)
    }

    static func heading(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .preferredFont(forTextStyle: .headline)
        field.setAccessibilityRole(.staticText)
        return field
    }

    static func body(_ text: String, secondary: Bool = false) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.preferredMaxLayoutWidth = contentWidth
        field.font = .preferredFont(forTextStyle: .body)
        if secondary { field.textColor = .secondaryLabelColor }
        return field
    }

    static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        return box
    }

    /// Buttons right-aligned in a row, in the order given (the default button last, as macOS places it).
    static func buttonRow(_ buttons: [NSButton]) -> NSStackView {
        let row = NSStackView(views: buttons)
        row.orientation = .horizontal
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        row.widthAnchor.constraint(equalToConstant: contentWidth).isActive = true
        row.setHuggingPriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        row.insertArrangedSubview(spacer, at: 0)
        return row
    }
}

/// A window a person asked for. Offstage has no main menu, on purpose: an agent's Meta chord that a page leaves unhandled
/// goes back to AppKit, where a main menu's key equivalents would act on it (docs/architecture.md, "NSEvent input
/// route"). So the shortcuts a person expects in these windows are answered by the window itself, and only while it is
/// the key window, which an agent's input never reaches: ⌘, opens Settings (`onSettingsShortcut`), ⌘Q is the person's
/// Quit, which warns first while sessions are connected (`onQuitShortcut`, ofs-aua; both set by
/// `PersonWindowCoordinator`), and ⌘W closes the window. A control with the key equivalent answers it first: the
/// fallback window's Quit button takes ⌘Q, and sends the same Quit.
@MainActor
final class PersonWindow: NSWindow {
    /// What ⌘, does; nil leaves the key to the window's controls.
    var onSettingsShortcut: (@MainActor () -> Void)?
    /// What ⌘Q does; nil leaves the key to the window's controls.
    var onQuitShortcut: (@MainActor () -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.type == .keyDown,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]) == .command
        else { return false }
        switch event.charactersIgnoringModifiers {
        case ",":
            guard let onSettingsShortcut else { return false }
            onSettingsShortcut()
            return true
        case "q":
            guard let onQuitShortcut else { return false }
            onQuitShortcut()
            return true
        case "w":
            guard styleMask.contains(.closable) else { return false }
            performClose(nil)
            return true
        default:
            return false
        }
    }
}
