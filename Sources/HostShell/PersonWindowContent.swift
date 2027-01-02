import AppKit
import SPIGuard

/// The words the reopen fallback window and the first run share (verb-led title-case buttons,
/// sentence case elsewhere). Each names only what macOS 27 shows, in its own capitalization (ofs-wfs):
///
/// - Menu Bar is System Settings' pane, and Menu Bar Controls… the button at its foot that opens the sheet of apps with
///   switches (the pane's strings on macOS 27.3, and the sitting of 2026-12-29). The macOS 26 section "Allow in the Menu
///   Bar" is not in that pane on macOS 27.3. An app is listed in the sheet only once the menu bar host tracks it, and a
///   dev-signed build was not, so the step says "if it is listed".
/// - When the bar is full, macOS 27 hides icons behind an overflow arrow, which shows them when clicked (VoiceOver reads
///   it as "Show Hidden Menu Bar Items").
/// - A hidden menu bar (a full-screen app, or "Automatically hide and show the menu bar") comes back when the pointer
///   reaches the top of the screen.
enum MenuBarIconHelp {
    static let table = "FirstRun" // l10n-ok: the table name

    /// How to turn the icon back on in System Settings.
    static func restoreSteps(in localizer: Localizer) -> String {
        localizer.string("menuBarHelp.restoreSteps", table: table,
                         comment: "Help step: how to turn the menu bar icon back on, with macOS's own names for its settings.")
    }
    /// Why it can be missing even when it is on, and how to see it then.
    static func crowdedBar(in localizer: Localizer) -> String {
        localizer.string("menuBarHelp.crowdedBar", table: table,
                         comment: "Help: the menu bar is full and macOS hides some icons behind an arrow.")
    }
    /// When the whole menu bar is hidden.
    static func hiddenMenuBar(in localizer: Localizer) -> String {
        localizer.string("menuBarHelp.hiddenMenuBar", table: table,
                         comment: "Help: what to do when the whole menu bar is hidden, as in a full-screen app.")
    }
    /// The second way in.
    static func reopen(in localizer: Localizer) -> String {
        localizer.string("menuBarHelp.reopen", table: table,
                         comment: "Help: the second way in, opening the app again from Finder or Spotlight.")
    }

    static var restoreSteps: String { restoreSteps(in: .standard) }
    static var crowdedBar: String { crowdedBar(in: .standard) }
    static var hiddenMenuBar: String { hiddenMenuBar(in: .standard) }
    static var reopen: String { reopen(in: .standard) }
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
/// route"). So the shortcuts a person expects in these windows are answered by the window itself: ⌘, opens Settings
/// (`onSettingsShortcut`), ⌘Q is the person's Quit, which warns first while sessions are connected (`onQuitShortcut`,
/// ofs-aua; both set by `PersonWindowCoordinator`), ⌘W closes the window, and the Edit menu's keys edit the focused text
/// field (`PersonEditingCommand`, ofs-fs8): ⌘Z undo, ⇧⌘Z redo, ⌘X cut, ⌘C copy, ⌘V paste and ⌘A select all. A control
/// with the key equivalent answers it first: the fallback window's Quit button takes ⌘Q, and sends the same Quit.
///
/// **Only the person's keys.** The window answers a key only when it was sent to this window. AppKit delivers a person's
/// key to the key window with that window's number; a key WebKit hands back to AppKit for a page carries the number of
/// the session's parked window, which is never key, and the beep suppression drops it before any window sees it
/// (`AppKitPatches`). The check here keeps that true without the suppression.
///
/// **Text fields.** Plain text fields are edited with a `PersonFieldEditor`, whose copy, cut and paste reach the
/// person's clipboard past the clipboard gate (`PasteboardGate.forPersonEditing(_:)`), and whose undo and redo stay in
/// the field being edited; secure fields keep AppKit's. With no field being edited, ⌘Z and ⇧⌘Z reach the window's undo
/// manager (the Settings window's holds the Profiles pane's changes, ofs-ml8.26).
@MainActor
final class PersonWindow: NSWindow {
    /// What ⌘, does; nil leaves the key to the window's controls.
    var onSettingsShortcut: (@MainActor () -> Void)?
    /// What ⌘Q does; nil leaves the key to the window's controls.
    var onQuitShortcut: (@MainActor () -> Void)?
    /// The field editor for plain text fields, made on the first edit.
    private var personFieldEditor: PersonFieldEditor?

    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        guard PersonFieldEditor.edits(object) else { return super.fieldEditor(createFlag, for: object) }
        if personFieldEditor == nil, createFlag { personFieldEditor = PersonFieldEditor.make() }
        return personFieldEditor
    }

    /// True for a key sent to another window: one with a window number that is not this window's. A key built with no
    /// window (number 0), as the tests build them, is taken as this window's.
    func isForAnotherWindow(_ event: NSEvent) -> Bool {
        event.windowNumber > 0 && event.windowNumber != windowNumber
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isForAnotherWindow(event) else { return false }
        if super.performKeyEquivalent(with: event) { return true }
        guard event.type == .keyDown else { return false }
        if let command = PersonEditingCommand(event: event) {
            perform(command)
            return true
        }
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function]) == .command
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

    /// Sends `command` as the Edit menu's item would: to the first responder in this window's chain that implements its
    /// action (the field editor while a text field is being edited, for undo and redo too, else the window itself for
    /// undo and redo, with the window's undo manager), if that responder says it is possible now (a copy needs a
    /// selection, an undo something to undo). When it is not, nothing happens and the key is still
    /// answered, so it never ends in the alert sound. Cut, copy and paste run inside
    /// `PasteboardGate.forPersonEditing(_:)`, whichever responder takes them.
    func perform(_ command: PersonEditingCommand) {
        var responder = firstResponder
        while let current = responder, !current.responds(to: command.action) { responder = current.nextResponder }
        guard let target = responder else { return }
        let send = {
            guard Self.isEnabled(command, at: target) else { return }
            _ = target.tryToPerform(command.action, with: nil)
        }
        if command.usesClipboard { PasteboardGate.forPersonEditing(send) } else { send() }
    }

    /// Asks `target` whether `command` is possible now, with a menu item that is in no menu, as a menu asks before it
    /// sends an item's action; a target that validates nothing takes every command.
    private static func isEnabled(_ command: PersonEditingCommand, at target: NSResponder) -> Bool {
        let item = NSMenuItem(title: command.title, action: command.action, keyEquivalent: command.key)
        item.keyEquivalentModifierMask = command.modifiers
        if let validating = target as? NSMenuItemValidation { return validating.validateMenuItem(item) }
        if let validating = target as? NSUserInterfaceValidations { return validating.validateUserInterfaceItem(item) }
        return true
    }
}
