import AppKit
import SPIGuard

/// The standard editing commands a person's keys give in Offstage's own windows (ofs-fs8) and in a page they see in a
/// reveal window (ofs-ml8.14): the key equivalents and actions of a Mac app's Edit menu. Offstage has no main menu, so
/// `PersonWindow` and `RevealPanel` answer these keys themselves.
public enum PersonEditingCommand: String, CaseIterable, Sendable {
    case undo, redo, cut, copy, paste, selectAll

    /// The responder action the Edit menu's item sends. While a plain text field is being edited its field editor
    /// (`PersonFieldEditor`) answers all six, undo and redo with its own undo manager; otherwise the window answers undo
    /// and redo, with the window's.
    var action: Selector {
        switch self {
        // Standard actions that no AppKit header declares; NSWindow implements both.
        case .undo: Selector(("undo:"))
        case .redo: Selector(("redo:"))
        case .cut: #selector(NSText.cut(_:))
        case .copy: #selector(NSText.copy(_:))
        case .paste: #selector(NSText.paste(_:))
        case .selectAll: #selector(NSText.selectAll(_:))
        }
    }

    /// The Edit menu item's title.
    var title: String {
        switch self {
        case .undo: "Undo"
        case .redo: "Redo"
        case .cut: "Cut"
        case .copy: "Copy"
        case .paste: "Paste"
        case .selectAll: "Select All"
        }
    }

    /// The key, as the event's characters ignoring modifiers, lowercased.
    var key: String {
        switch self {
        case .undo, .redo: "z"
        case .cut: "x"
        case .copy: "c"
        case .paste: "v"
        case .selectAll: "a"
        }
    }

    /// ⌘ alone, or ⇧⌘ for redo.
    var modifiers: NSEvent.ModifierFlags {
        self == .redo ? [.command, .shift] : .command
    }

    /// Whether the command reads or writes the general pasteboard, and so runs inside
    /// `PasteboardGate.forPersonEditing(_:)`.
    var usesClipboard: Bool {
        switch self {
        case .cut, .copy, .paste: true
        case .undo, .redo, .selectAll: false
        }
    }

    /// The command a key-down event gives: its key with exactly its modifiers (Caps Lock, the numeric pad and Fn
    /// aside), else nil.
    public init?(event: NSEvent) {
        guard event.type == .keyDown, let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        guard let command = Self.allCases.first(where: { $0.key == key && $0.modifiers == modifiers }) else { return nil }
        self = command
    }
}

/// The field editor of Offstage's own windows (ofs-fs8): the system's text view for the text field being edited, with
/// one difference. The clipboard gate (`PasteboardGate`) keeps the general pasteboard of this process on a private
/// pasteboard, where the engine reads the writes pages make; a person's copy there would never reach their clipboard and
/// could be handed to an agent as a page's write. So copy, cut and paste here, from the keys or the field's context menu,
/// and the check of whether each is possible, run inside `PasteboardGate.forPersonEditing(_:)`: they reach the system
/// clipboard, as in any Mac app.
///
/// `PersonWindow` gives it to plain text fields (`edits(_:)`); the window makes one and keeps it, as AppKit keeps its
/// own. The text field configures it for each edit, as it does the system's field editor.
///
/// **Undo stays in the field (ofs-ml8.26).** The editor keeps its own undo manager and answers `undo:` and `redo:`
/// itself, so ⌘Z and ⇧⌘Z while a field is being edited undo and redo that field's typing and nothing else. AppKit's field
/// editor uses an undo manager of the text field's that falls through to the window's once the typing is undone, which
/// would undo a step of the window's (a Profiles pane change) under the field being edited. The manager is emptied when
/// an edit begins and when it ends, since one editor serves every field of the window.
final class PersonFieldEditor: NSTextView {
    /// The responder actions that read or write the general pasteboard.
    static let clipboardActions: Set<Selector> = [
        #selector(NSText.copy(_:)), #selector(NSText.cut(_:)), #selector(NSText.paste(_:)),
        #selector(NSTextView.pasteAsPlainText(_:)), #selector(NSTextView.pasteAsRichText(_:)),
    ]

    /// The undo of the edit in progress: the typing, cuts and pastes in the field being edited.
    private let fieldUndoManager = UndoManager()

    override var undoManager: UndoManager? { fieldUndoManager }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        fieldUndoManager.removeAllActions()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        fieldUndoManager.removeAllActions()
        return true
    }

    /// Undoes the field's last edit, if it has one; never a step of the window's.
    @objc func undo(_ sender: Any?) {
        if fieldUndoManager.canUndo { fieldUndoManager.undo() }
    }

    /// Redoes the field's last undone edit, if it has one.
    @objc func redo(_ sender: Any?) {
        if fieldUndoManager.canRedo { fieldUndoManager.redo() }
    }

    /// Whether `action` is the field's undo or redo, and if so whether it can run now; nil for any other action.
    private func validateFieldUndo(_ action: Selector?) -> Bool? {
        switch action {
        case PersonEditingCommand.undo.action?: fieldUndoManager.canUndo
        case PersonEditingCommand.redo.action?: fieldUndoManager.canRedo
        default: nil
        }
    }

    /// A field editor set up as AppKit sets up a window's own: TextKit 2, marked as a field editor.
    static func make() -> PersonFieldEditor {
        let editor = PersonFieldEditor(usingTextLayoutManager: true)
        editor.isFieldEditor = true
        return editor
    }

    /// Whether `object` is edited with a `PersonFieldEditor`: a text field whose cell brings no field editor of its
    /// own. A secure text field keeps AppKit's secure editor, which refuses copy and cut.
    static func edits(_ object: Any?) -> Bool {
        guard let field = object as? NSTextField, !(field is NSSecureTextField) else { return false }
        return field.cell?.fieldEditor(for: field) == nil
    }

    override func copy(_ sender: Any?) {
        PasteboardGate.forPersonEditing { super.copy(sender) }
    }

    override func cut(_ sender: Any?) {
        PasteboardGate.forPersonEditing { super.cut(sender) }
    }

    override func paste(_ sender: Any?) {
        PasteboardGate.forPersonEditing { super.paste(sender) }
    }

    override func pasteAsPlainText(_ sender: Any?) {
        PasteboardGate.forPersonEditing { super.pasteAsPlainText(sender) }
    }

    override func pasteAsRichText(_ sender: Any?) {
        PasteboardGate.forPersonEditing { super.pasteAsRichText(sender) }
    }

    /// Paste is possible when the person's clipboard holds text, not the gate's private pasteboard.
    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if let undoable = validateFieldUndo(menuItem.action) { return undoable }
        guard let action = menuItem.action, Self.clipboardActions.contains(action) else { return super.validateMenuItem(menuItem) }
        return PasteboardGate.forPersonEditing { super.validateMenuItem(menuItem) }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let undoable = validateFieldUndo(item.action) { return undoable }
        guard let action = item.action, Self.clipboardActions.contains(action) else { return super.validateUserInterfaceItem(item) }
        return PasteboardGate.forPersonEditing { super.validateUserInterfaceItem(item) }
    }
}
