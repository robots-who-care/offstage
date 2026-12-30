import AppKit
import Foundation
import SPIGuard
import Testing

@testable import HostShell

/// A key-down event as AppKit builds one for a key the person pressed. `windowNumber` 0 is how the tests send a key to a
/// window that was never ordered in; any other number is the number of the window the key was sent to.
@MainActor
private func key(_ characters: String, _ flags: NSEvent.ModifierFlags = .command, windowNumber: Int = 0,
                 type: NSEvent.EventType = .keyDown) throws -> NSEvent {
    let codes: [String: UInt16] = ["a": 0, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, ",": 43]
    return try #require(NSEvent.keyEvent(
        with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: windowNumber, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: codes[characters.lowercased()] ?? 0))
}

/// The keys of the six commands, as the person presses them.
private let commandKeys: [(PersonEditingCommand, String, NSEvent.ModifierFlags)] = [
    (.undo, "z", .command), (.redo, "Z", [.command, .shift]), (.cut, "x", .command),
    (.copy, "c", .command), (.paste, "v", .command), (.selectAll, "a", .command),
]

private func scratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-person-editing-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

/// The clipboard side of a test: the product's clipboard gate installed in this process, and a pasteboard with a unique
/// name standing in for the system general pasteboard, so the person's copy and paste go there and never to the clipboard
/// of whoever runs the tests. `finish()` checks that the system general pasteboard and the gate's private one did not
/// change, that the gate dropped nothing and told the engine's observer nothing, that nothing beeped or showed, and that
/// no main menu appeared.
@MainActor
private final class ClipboardRig {
    /// The system general pasteboard, taken before this process's gate went in; only its change count is read.
    private static var systemGeneral: NSPasteboard?

    let standIn = NSPasteboard.withUniqueName()
    private let systemCount: Int?
    private let privateCount: Int?
    private let blocked = PasteboardGate.blockedWriteCount
    private let beeps: Int
    private let previousObserver = PasteboardGate.observer
    private(set) var observed: [PasteboardGate.Event] = []

    init() throws {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
        if PasteboardGate.status.state == .notInstalled { Self.systemGeneral = NSPasteboard.general }
        let status = PasteboardGate.install()
        try #require(status.isProtecting, "the clipboard gate is not in place: \(status.detail)")
        PasteboardGate.personEditingStandIn = standIn.name
        try #require(PasteboardGate.personEditingStandIn == standIn.name)
        systemCount = Self.systemGeneral?.changeCount
        privateCount = PasteboardGate.captureBoard(.general)?.changeCount
        beeps = AppKitPatches.suppressedBeepCount
        PasteboardGate.observer = { [weak self] event in self?.observed.append(event) }
    }

    /// Text another app copied: written to the stand-in as the person's edit, the one way the gate lets a write reach it
    /// in this process (another app's copy never passes through this process's gate).
    func copiedElsewhere(_ text: String) {
        PasteboardGate.forPersonEditing {
            standIn.clearContents()
            standIn.setString(text, forType: .string)
        }
    }

    var clipboardText: String? { standIn.string(forType: .string) }

    func finish(windows: [NSWindow], sourceLocation: SourceLocation = #_sourceLocation) {
        PasteboardGate.observer = previousObserver
        PasteboardGate.personEditingStandIn = nil
        standIn.releaseGlobally()
        #expect(Self.systemGeneral?.changeCount == systemCount, "the system general pasteboard changed", sourceLocation: sourceLocation)
        #expect(PasteboardGate.captureBoard(.general)?.changeCount == privateCount, "the gate's private pasteboard changed",
                sourceLocation: sourceLocation)
        #expect(observed.isEmpty, "the engine's observer heard \(observed)", sourceLocation: sourceLocation)
        #expect(PasteboardGate.blockedWriteCount == blocked, "the backstop dropped \(PasteboardGate.recentBlockedWrites)",
                sourceLocation: sourceLocation)
        #expect(AppKitPatches.suppressedBeepCount == beeps, "a key ended in the alert sound", sourceLocation: sourceLocation)
        #expect(NSApp.mainMenu == nil, "a main menu appeared", sourceLocation: sourceLocation)
        #expect(!NSApp.isActive, sourceLocation: sourceLocation)
        for window in windows {
            #expect(!window.isVisible && window.windowNumber <= 0, "a window reached the window server", sourceLocation: sourceLocation)
        }
    }
}

/// A Settings window with one folder in the Profiles map and one 1Password account in Passwords, built and never
/// ordered in. Nothing contacts 1Password: the Passwords source is a stand-in.
@MainActor
private struct SettingsFields {
    let controller: SettingsWindowController

    init() throws {
        let store = SettingsStore(stateDirectory: try scratchState())
        var mapRows = [SettingsProfiles.MapRow(folder: "~/Projects/site", profile: "site")]
        var accountRows = [SettingsPasswords.Account(account: "acct-one", fileIndex: 0)]
        let profiles = SettingsProfilesSource(
            map: { SettingsProfiles.Map(rows: mapRows, problems: []) }, saveMap: { mapRows = $0 }, profiles: { [] },
            validateName: { $0.isEmpty ? nil : $0 }, nameRule: "the rule", storeKey: { "name:" + $0 },
            chooseFolder: { _, chosen in chosen(nil) })
        let passwords = SettingsPasswordsSource(
            accounts: { SettingsPasswords.Accounts(rows: accountRows) }, saveAccounts: { accountRows = $0 },
            state: { _ in SettingsPasswords.State(kind: .notSetUp) }, check: { _ in .listed(items: 0) },
            accountProblem: { _ in nil }, labelProblem: { _ in nil })
        controller = SettingsWindowController(
            source: SettingsWindowSource(store: store, profiles: profiles, passwords: passwords, capabilityRows: { [] })) {}
    }

    var window: PersonWindow { controller.window }

    /// The 1Password group's account field, being edited.
    func accountField() throws -> NSTextField {
        controller.show(.general, remember: false)
        let table = controller.general.passwords.table
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier(PasswordsSettingsGroup.Column.account))
        _ = table.view(atColumn: column, row: 0, makeIfNecessary: true)
        let field = try #require(controller.general.passwords.rows.first?.accountField)
        try #require(window.makeFirstResponder(field))
        return field
    }

    /// The Profiles map's name field for the first folder, being edited.
    func profileField() throws -> NSTextField {
        controller.show(.profiles, remember: false)
        let table = controller.profiles.mapTable
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier(ProfilesSettingsPane.Column.profile))
        let field = try #require(table.view(atColumn: column, row: 0, makeIfNecessary: true) as? NSTextField)
        try #require(window.makeFirstResponder(field))
        return field
    }

    /// The field editor for the field being edited.
    func editor() throws -> NSTextView {
        try #require(window.firstResponder as? NSTextView)
    }
}

/// AppKit's undo manager makes one undo group of what one key event did, and closes it when the event's pass of the run
/// loop ends, which a test never reaches. So the tests make each event's group by hand (`edit`); undo and redo run
/// outside a group, as AppKit runs them.
@MainActor
private struct UndoEvents {
    let manager: UndoManager

    init(_ editor: NSTextView) throws {
        manager = try #require(editor.undoManager)
        manager.groupsByEvent = false
    }

    func edit<Result>(_ body: () throws -> Result) rethrows -> Result {
        manager.beginUndoGrouping()
        defer { manager.endUndoGrouping() }
        return try body()
    }

    /// An editing key, pressed as one event.
    func press(_ key: NSEvent, in window: NSWindow) -> Bool {
        edit { window.performKeyEquivalent(with: key) }
    }
}

@MainActor
@Suite("Editing keys and the clipboard in Offstage's own windows (ofs-fs8)", .serialized)
struct PersonEditingTests {
    @Test("the six keys an Edit menu gives, with exactly their modifiers; other chords and key-ups give none")
    func commandsFromKeys() throws {
        for (command, characters, flags) in commandKeys {
            #expect(PersonEditingCommand(event: try key(characters, flags)) == command, "\(characters) \(flags)")
            #expect(PersonEditingCommand(event: try key(characters, flags.union(.capsLock))) == command, "Caps Lock does not count")
        }
        #expect(PersonEditingCommand.allCases.map(\.title) == ["Undo", "Redo", "Cut", "Copy", "Paste", "Select All"])
        #expect(PersonEditingCommand.allCases.map { NSStringFromSelector($0.action) } == ["undo:", "redo:", "cut:", "copy:", "paste:", "selectAll:"])
        for (characters, flags) in [("c", [.command, .option]), ("a", [.command, .control]), ("A", [.command, .shift]), ("a", []),
                                    ("b", .command), ("z", [.command, .option]), ("v", [.command, .shift])] as [(String, NSEvent.ModifierFlags)] {
            #expect(PersonEditingCommand(event: try key(characters, flags)) == nil, "\(characters) \(flags)")
        }
        #expect(PersonEditingCommand(event: try key("c", .command, type: .keyUp)) == nil)
    }

    @Test("a plain text field is edited with the person's field editor, set up as AppKit sets up its own; a secure field keeps AppKit's")
    func fieldEditors() throws {
        _ = NSApplication.shared
        let window = PersonWindowLayout.makeWindow(title: "fields")
        let field = NSTextField(string: "plain")
        let secure = NSSecureTextField(string: "secret")
        PersonWindowLayout.install([field, secure], in: window)
        try #require(window.makeFirstResponder(field))
        let editor = try #require(window.firstResponder as? PersonFieldEditor)
        #expect(window.fieldEditor(false, for: field) === editor)

        // AppKit's own field editor for the same field in a window that is not a person window.
        let plainWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200), styleMask: [.titled, .closable],
                                   backing: .buffered, defer: true)
        plainWindow.isReleasedWhenClosed = false
        let plainField = NSTextField(string: "plain")
        plainWindow.contentView = NSStackView(views: [plainField])
        try #require(plainWindow.makeFirstResponder(plainField))
        let system = try #require(plainWindow.firstResponder as? NSTextView)
        #expect(!(system is PersonFieldEditor))
        let traits = { (view: NSTextView) -> [String] in
            [view.isFieldEditor, view.allowsUndo, view.isRichText, view.importsGraphics, view.isEditable, view.isSelectable,
             view.textLayoutManager != nil, view.usesFindBar, view.usesFontPanel, view.usesRuler, view.smartInsertDeleteEnabled,
             view.isAutomaticQuoteSubstitutionEnabled, view.isAutomaticDashSubstitutionEnabled, view.isAutomaticTextReplacementEnabled,
             view.isAutomaticSpellingCorrectionEnabled, view.isContinuousSpellCheckingEnabled, view.isGrammarCheckingEnabled,
             view.isAutomaticLinkDetectionEnabled, view.isAutomaticDataDetectionEnabled, view.isHorizontallyResizable,
             view.isVerticallyResizable, view.textContainer?.widthTracksTextView == true].map { "\($0)" }
                + ["\(view.writingToolsBehavior.rawValue)", "\(String(describing: view.textContainer?.lineFragmentPadding))",
                   "\(String(describing: view.textContainer?.size))", "\(view.maxSize)", "\(view.string)", "\(view.selectedRange())"]
        }
        #expect(traits(editor) == traits(system))

        try #require(window.makeFirstResponder(secure))
        let secureEditor = try #require(window.firstResponder as? NSTextView)
        #expect(!(secureEditor is PersonFieldEditor), "a secure field keeps AppKit's secure editor")
        #expect(!PersonFieldEditor.edits(secure) && PersonFieldEditor.edits(field) && !PersonFieldEditor.edits(nil))
        #expect(!window.isVisible && window.windowNumber <= 0 && !plainWindow.isVisible && plainWindow.windowNumber <= 0)
    }

    @Test("Passwords account field: ⌘A selects all, ⌘C and ⌘X reach the person's clipboard, ⌘V pastes, ⌘Z and ⇧⌘Z undo and redo")
    func passwordsAccountField() throws {
        let clipboard = try ClipboardRig()
        let settings = try SettingsFields()
        let window = settings.window
        let field = try settings.accountField()
        let editor = try settings.editor()
        #expect(editor is PersonFieldEditor)
        #expect(editor.string == "acct-one")

        let events = try UndoEvents(editor)
        // Typing, as the text input system delivers it.
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        events.edit { editor.insertText("-work", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        #expect(editor.string == "acct-one-work")

        #expect(window.performKeyEquivalent(with: try key("a")))
        #expect(editor.selectedRange() == NSRange(location: 0, length: 13), "⌘A selects the whole value")

        #expect(window.performKeyEquivalent(with: try key("c")))
        #expect(clipboard.clipboardText == "acct-one-work", "⌘C copies to the person's clipboard")
        #expect(editor.string == "acct-one-work")

        #expect(events.press(try key("x"), in: window))
        #expect(editor.string.isEmpty, "⌘X takes the text out")
        #expect(clipboard.clipboardText == "acct-one-work")

        #expect(events.press(try key("v"), in: window))
        #expect(editor.string == "acct-one-work", "⌘V puts it back")

        #expect(window.performKeyEquivalent(with: try key("z")))
        #expect(editor.string.isEmpty, "⌘Z undoes the paste")
        #expect(window.performKeyEquivalent(with: try key("Z", [.command, .shift])))
        #expect(editor.string == "acct-one-work", "⇧⌘Z redoes it")
        #expect(window.performKeyEquivalent(with: try key("z")))
        #expect(window.performKeyEquivalent(with: try key("z")))
        #expect(editor.string == "acct-one-work", "two more undos take back the paste and then the cut")
        #expect(window.performKeyEquivalent(with: try key("z")))
        #expect(editor.string == "acct-one", "and one more the typing")
        #expect(window.performKeyEquivalent(with: try key("Z", [.command, .shift])))
        #expect(editor.string == "acct-one-work")

        // An account name copied in another app, pasted over the selection.
        clipboard.copiedElsewhere("acct-from-elsewhere")
        #expect(window.performKeyEquivalent(with: try key("a")))
        #expect(events.press(try key("v"), in: window))
        #expect(editor.string == "acct-from-elsewhere")
        #expect(clipboard.clipboardText == "acct-from-elsewhere", "a paste leaves the clipboard as it was")
        try #require(window.makeFirstResponder(nil))
        #expect(field.stringValue == "acct-from-elsewhere", "the field keeps the pasted value when editing ends")
        clipboard.finish(windows: [window])
    }

    @Test("Profiles name field: ⌘A, ⌘X, ⌘V, ⌘Z and ⇧⌘Z, and a paste of a name copied in another app")
    func profilesNameField() throws {
        let clipboard = try ClipboardRig()
        let settings = try SettingsFields()
        let window = settings.window
        _ = try settings.profileField()
        let editor = try settings.editor()
        #expect(editor is PersonFieldEditor)
        #expect(editor.string == "site")

        let events = try UndoEvents(editor)
        #expect(window.performKeyEquivalent(with: try key("a")))
        #expect(editor.selectedRange() == NSRange(location: 0, length: 4))
        #expect(events.press(try key("x"), in: window))
        #expect(editor.string.isEmpty && clipboard.clipboardText == "site")
        #expect(window.performKeyEquivalent(with: try key("z")))
        #expect(editor.string == "site", "⌘Z undoes the cut")
        #expect(window.performKeyEquivalent(with: try key("Z", [.command, .shift])))
        #expect(editor.string.isEmpty, "⇧⌘Z redoes it")

        clipboard.copiedElsewhere("work-sites")
        #expect(events.press(try key("v"), in: window))
        #expect(editor.string == "work-sites")
        #expect(window.performKeyEquivalent(with: try key("a")))
        #expect(window.performKeyEquivalent(with: try key("c")))
        #expect(clipboard.clipboardText == "work-sites")
        clipboard.finish(windows: [window])
    }

    @Test("the field's context menu: Copy, Cut and Paste reach the person's clipboard as the keys do, and Paste is offered for its text")
    func contextMenu() throws {
        let clipboard = try ClipboardRig()
        let settings = try SettingsFields()
        let window = settings.window
        _ = try settings.accountField()
        let editor = try settings.editor()
        let events = try UndoEvents(editor)
        // The text view's own context menu items, validated and sent to the field editor as the menu does.
        let items = NSTextView.defaultMenu?.items ?? []
        let item = { (action: Selector) throws -> NSMenuItem in
            try #require(items.first { $0.action == action }, "no \(action) in \(items.map(\.title))")
        }
        let choose = { (menuItem: NSMenuItem) -> Bool in
            guard let action = menuItem.action, editor.validateMenuItem(menuItem) else { return false }
            return events.edit { editor.tryToPerform(action, with: menuItem) }
        }
        let copy = try item(#selector(NSText.copy(_:))), cut = try item(#selector(NSText.cut(_:))), paste = try item(#selector(NSText.paste(_:)))

        clipboard.copiedElsewhere("acct-from-the-menu")
        editor.selectAll(nil)
        #expect(choose(copy))
        #expect(clipboard.clipboardText == "acct-one")
        #expect(choose(cut))
        #expect(editor.string.isEmpty && clipboard.clipboardText == "acct-one")
        clipboard.copiedElsewhere("acct-from-the-menu")
        #expect(editor.validateMenuItem(paste), "Paste is offered for the person's clipboard, not the gate's empty private one")
        #expect(choose(paste))
        #expect(editor.string == "acct-from-the-menu")
        clipboard.finish(windows: [window])
    }

    @Test("a key sent to another window (a page's key WebKit hands back) is not answered: no edit, no Settings, no Quit, no close")
    func keysForAnotherWindow() throws {
        let clipboard = try ClipboardRig()
        clipboard.copiedElsewhere("on-the-clipboard")
        let settings = try SettingsFields()
        let window = settings.window
        var settingsShortcuts = 0, quitShortcuts = 0
        window.onSettingsShortcut = { settingsShortcuts += 1 }
        window.onQuitShortcut = { quitShortcuts += 1 }
        _ = try settings.accountField()
        let editor = try settings.editor()
        editor.setSelectedRange(NSRange(location: 2, length: 3))
        editor.insertText("XYZ", replacementRange: NSRange(location: NSNotFound, length: 0))
        let before = (editor.string, editor.selectedRange())
        // Any number that is not this window's: the number of the session's parked window, as WebKit re-sends a key.
        let elsewhere = 987_654
        #expect(window.windowNumber != elsewhere)
        for (_, characters, flags) in commandKeys {
            #expect(!window.performKeyEquivalent(with: try key(characters, flags, windowNumber: elsewhere)), "\(characters) \(flags)")
        }
        for characters in [",", "q", "w"] {
            #expect(!window.performKeyEquivalent(with: try key(characters, windowNumber: elsewhere)), "\(characters)")
        }
        #expect(editor.string == before.0 && editor.selectedRange() == before.1, "nothing was edited")
        #expect(editor.undoManager?.canRedo == false, "nothing was undone")
        #expect(clipboard.clipboardText == "on-the-clipboard", "nothing was copied or cut")
        #expect(settingsShortcuts == 0 && quitShortcuts == 0)
        let foreign = try key("a", windowNumber: elsewhere), own = try key("a")
        #expect(window.isForAnotherWindow(foreign) && !window.isForAnotherWindow(own))
        clipboard.finish(windows: [window])
    }

    @Test("with nothing to edit the keys are still answered, without the alert sound; a secure field refuses copy and cut")
    func nothingToEdit() throws {
        let clipboard = try ClipboardRig()
        clipboard.copiedElsewhere("on-the-clipboard")
        let window = PersonWindowLayout.makeWindow(title: "nothing")
        let secure = NSSecureTextField(string: "fixture-secret")
        let button = NSButton(title: "Button", target: nil, action: nil)
        PersonWindowLayout.install([button, secure], in: window)

        // The window itself has the focus: undo and redo find nothing to undo, the rest find no field.
        try #require(window.makeFirstResponder(nil))
        for (_, characters, flags) in commandKeys {
            #expect(window.performKeyEquivalent(with: try key(characters, flags)), "\(characters) \(flags)")
        }

        // A secure field: select all works, copy and cut are refused by AppKit's secure editor, paste works.
        try #require(window.makeFirstResponder(secure))
        let editor = try #require(window.firstResponder as? NSTextView)
        #expect(!(editor is PersonFieldEditor))
        #expect(window.performKeyEquivalent(with: try key("a")))
        #expect(editor.selectedRange() == NSRange(location: 0, length: 14))
        #expect(window.performKeyEquivalent(with: try key("c")))
        #expect(window.performKeyEquivalent(with: try key("x")))
        #expect(editor.string == "fixture-secret", "cut is refused")
        #expect(clipboard.clipboardText == "on-the-clipboard", "the secure text never reaches the clipboard")
        #expect(window.performKeyEquivalent(with: try key("v")))
        #expect(editor.string == "on-the-clipboard")
        clipboard.finish(windows: [window])
    }

    @Test("the gate's two sides here: outside a person's edit the general pasteboard is the gate's private one, inside it the person's")
    func gateSides() throws {
        let clipboard = try ClipboardRig()
        let privateBoard = try #require(PasteboardGate.captureBoard(.general))
        #expect(NSPasteboard.general === privateBoard && NSPasteboard(name: .general) === privateBoard)
        #expect(!PasteboardGate.isPersonEditing)
        PasteboardGate.forPersonEditing {
            #expect(PasteboardGate.isPersonEditing)
            #expect(NSPasteboard.general.name == clipboard.standIn.name)
            #expect(NSPasteboard(name: .general).name == clipboard.standIn.name)
            #expect(NSPasteboard(name: .find) === PasteboardGate.captureBoard(.find), "Find stays redirected")
            #expect(NSPasteboard(name: .font) === PasteboardGate.captureBoard(.font), "font stays redirected")
        }
        #expect(!PasteboardGate.isPersonEditing)
        #expect(NSPasteboard.general === privateBoard)
        clipboard.finish(windows: [])
    }
}
