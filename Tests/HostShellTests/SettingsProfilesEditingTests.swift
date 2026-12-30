import AppKit
import Foundation
import Testing

@testable import HostShell

/// A private state folder for one test, under the temporary directory: never the person's own.
private func editingScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-profiles-editing-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

/// A key-down event as AppKit builds one for a key the person pressed, sent to a window never ordered in (number 0).
@MainActor
private func key(_ characters: String, _ flags: NSEvent.ModifierFlags = .command) throws -> NSEvent {
    try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
        characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: characters.lowercased() == "z" ? 6 : 0))
}

/// A Profiles source over a real profiles.json in a scratch state folder, read and written as the app's does: the
/// listing sorted by key, a value that is not a string listed with no profile, and a save that keeps the file's other
/// keys, a missing profile keeping the file's value. The folder chooser answers with `chosenFolder`; `sessions` are the
/// profiles sessions use now.
@MainActor
private final class FileProfiles {
    static let fileName = "profiles.json"
    let state: StateDirectory
    var sessions: [SettingsProfiles.Profile] = []
    var chosenFolder: String?
    var saveError: (any Error)?
    /// Each profile's saved logins' store, by store key, as the app's store map holds them (ofs-5mq.2).
    var savedStores: [String: UUID] = [:]
    var storeError: (any Error)?

    init(state: StateDirectory) {
        self.state = state
    }

    var url: URL { state.root.appending(path: Self.fileName) }

    func write(_ folders: [String: Any], extra: [String: Any] = [:]) throws {
        var top = extra
        top["version"] = 1
        top["folders"] = folders
        try state.write(try JSONSerialization.data(withJSONObject: top, options: [.sortedKeys]), named: Self.fileName)
    }

    /// The file's `folders`, as strings; nil when there is no file or it is not a JSON object.
    func folders() throws -> [String: String]? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let top = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else { return nil }
        return (top["folders"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
    }

    func bytes() throws -> Data? {
        FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
    }

    var source: SettingsProfilesSource {
        SettingsProfilesSource(
            map: {
                guard let data = try? Data(contentsOf: self.url) else { return SettingsProfiles.Map(rows: [], problems: []) }
                guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], top["version"] as? Int == 1 else {
                    return SettingsProfiles.Map(rows: [], problems: [], lockedReason: "profiles.json can't be used: not a map")
                }
                let folders = top["folders"] as? [String: Any] ?? [:]
                return SettingsProfiles.Map(rows: folders.keys.sorted().map { .init(folder: $0, profile: folders[$0] as? String) }, problems: [])
            },
            saveMap: { rows in
                if let error = self.saveError { throw error }
                var top = (try? Data(contentsOf: self.url)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } ?? [:]
                let previous = top["folders"] as? [String: Any] ?? [:]
                var folders: [String: Any] = [:]
                for row in rows { folders[row.folder] = row.profile ?? previous[row.folder] ?? "" }
                top["version"] = 1
                top["folders"] = folders
                try self.state.write(try JSONSerialization.data(withJSONObject: top, options: [.sortedKeys]), named: Self.fileName)
            },
            profiles: {
                let names = ((try? self.folders()) ?? nil)?.values.sorted() ?? []
                let named = names.map { SettingsProfiles.Profile(storeKey: "name:" + $0, name: $0, detail: "Named in the profile map") }
                return named + self.sessions
            },
            validateName: { text in
                let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
                guard (1...64).contains(text.count), text.allSatisfy(allowed.contains), text.first?.isLetter == true || text.first?.isNumber == true
                else { return nil }
                return text.lowercased()
            },
            nameRule: "the rule",
            storeKey: { "name:" + $0 },
            savedStore: { self.savedStores[$0] },
            setSavedStores: { changes in
                if let error = self.storeError { throw error }
                for (key, store) in changes { self.savedStores[key] = store }
            },
            chooseFolder: { _, chosen in chosen(self.chosenFolder) })
    }
}

private struct DiskFull: Error, CustomStringConvertible {
    var description: String { "disk full" }
}

/// A Settings window on the Profiles pane over a scratch state folder, built and never ordered in. AppKit closes an undo
/// group at the end of the event's pass of the run loop, which a test never reaches, so the window's undo manager takes
/// one group per step, as the pane opens them.
@MainActor
private struct EditingRig {
    let store: SettingsStore
    let files: FileProfiles
    let controller: SettingsWindowController
    var announced: [String] { announcements.lines }
    private let announcements = Announcements()

    final class Announcements {
        var lines: [String] = []
    }

    init(folders: [String: Any] = [:], switches: [String: ProfileToolSettings] = [:], sessions: [SettingsProfiles.Profile] = []) throws {
        _ = NSApplication.shared
        let state = try editingScratchState()
        store = SettingsStore(stateDirectory: state)
        files = FileProfiles(state: state)
        files.sessions = sessions
        if !folders.isEmpty { try files.write(folders) }
        if !switches.isEmpty { try store.update { $0.profiles = switches } }
        controller = SettingsWindowController(
            source: SettingsWindowSource(store: store, profiles: files.source, capabilityRows: { [] })) {}
        controller.show(.profiles, remember: false)
        controller.undoManager.groupsByEvent = false
        let announcements = self.announcements
        controller.profiles.announce = { text, _ in announcements.lines.append(text) }
    }

    var pane: ProfilesSettingsPane { controller.profiles }
    var window: PersonWindow { controller.window }
    var undo: UndoManager { controller.undoManager }

    /// The stored switches as settings.json says, by store key: evaluate's value for each profile entry.
    func fileSwitches() throws -> [String: Bool] {
        guard FileManager.default.fileExists(atPath: store.fileURL.path) else { return [:] }
        let top = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        let profiles = top["profiles"] as? [String: Any] ?? [:]
        return profiles.compactMapValues { (($0 as? [String: Any])?["tools"] as? [String: Any])?["evaluate"] as? Bool }
    }

    /// The map table has the keyboard focus, as after a click on it.
    func focusTable() throws {
        try #require(window.makeFirstResponder(pane.mapTable))
        try #require(window.firstResponder === pane.mapTable)
    }

    /// ⌘Z or ⇧⌘Z, pressed in the window.
    func press(_ characters: String, _ flags: NSEvent.ModifierFlags = .command) throws {
        try #require(window.performKeyEquivalent(with: try key(characters, flags)), "the window did not answer \(characters)")
    }

    func select(_ folder: String) throws {
        let index = try #require(pane.map.rows.firstIndex { $0.folder == folder })
        pane.mapTable.selectRowIndexes([index], byExtendingSelection: false)
    }

    func expectNothingShown(sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!window.isVisible && window.windowNumber <= 0, "the window reached the window server", sourceLocation: sourceLocation)
        #expect(!NSApp.isActive, sourceLocation: sourceLocation)
    }
}

/// A drag as AppKit hands it to the table: its pasteboard and the operations its source allows. Nothing is dragged on
/// screen; the pasteboard has a unique name and is released by `finish()`.
@MainActor
private final class StandInDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingSourceOperationMask: NSDragOperation

    init(urls: [URL] = [], strings: [String] = [], mask: NSDragOperation = [.copy, .link, .generic, .move, .delete]) {
        draggingSourceOperationMask = mask
        super.init()
        draggingPasteboard.clearContents()
        let objects: [any NSPasteboardWriting] = urls.map { $0 as NSURL } + strings.map { $0 as NSString }
        if !objects.isEmpty { draggingPasteboard.writeObjects(objects) }
    }

    func finish() {
        draggingPasteboard.releaseGlobally()
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

/// Folders, a file and a package in a scratch folder, for drops.
private struct DropFixtures {
    let root: URL
    let alpha: URL, beta: URL, gamma: URL, file: URL, package: URL, link: URL, missing: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "offstage-drop-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        alpha = root.appending(path: "Alpha Site", directoryHint: .isDirectory)
        beta = root.appending(path: "beta", directoryHint: .isDirectory)
        gamma = root.appending(path: "gamma", directoryHint: .isDirectory)
        package = root.appending(path: "Tool.app", directoryHint: .isDirectory)
        for folder in [alpha, beta, gamma, package] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        file = root.appending(path: "notes.txt")
        try Data("notes".utf8).write(to: file)
        link = root.appending(path: "link-to-beta")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: beta)
        missing = root.appending(path: "gone", directoryHint: .isDirectory)
    }

    /// The map key the pane writes for `url`.
    func key(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }
}

@MainActor
@Suite("Profiles pane: undo, folder drops, and switches kept across a rename (ofs-ml8.26, ofs-ml8.27, ofs-m15)", .serialized)
struct SettingsProfilesEditingTests {
    // MARK: Undo

    @Test("the window's undo manager is offered only while Profiles shows, keeps its steps across panes, and empties when the window closes")
    func undoManagerLifetime() throws {
        let rig = try EditingRig(folders: ["/work/acme": "acme"])
        #expect(rig.window.undoManager === rig.undo)
        try rig.select("/work/acme")
        rig.pane.removeSelectedFolder()
        #expect(rig.undo.canUndo && rig.undo.undoActionName == "Remove Folder")
        rig.controller.show(.general, remember: false)
        #expect(rig.window.undoManager === rig.controller.otherPanesUndoManager, "no undo while another pane shows")
        try rig.press("z")
        #expect(try rig.files.folders() == [:], "⌘Z in General undoes nothing")
        rig.controller.show(.profiles, remember: false)
        #expect(rig.window.undoManager === rig.undo && rig.undo.canUndo, "the step is there again with the pane")
        rig.window.close()
        #expect(!rig.undo.canUndo && !rig.undo.canRedo, "closing the window empties the stack")
        rig.expectNothingShown()
    }

    @Test("Remove Folder: ⌘Z with the table focused restores it in the table and profiles.json, ⇧⌘Z removes it again")
    func removeUndoRedo() throws {
        let rig = try EditingRig(folders: ["/work/acme": "acme", "~/Projects/site": "site"])
        try rig.select("/work/acme")
        rig.pane.removeSelectedFolder()
        #expect(try rig.files.folders() == ["~/Projects/site": "site"])
        #expect(rig.undo.undoActionName == "Remove Folder")
        try rig.focusTable()
        try rig.press("z")
        #expect(try rig.files.folders() == ["/work/acme": "acme", "~/Projects/site": "site"], "⌘Z writes the file at once")
        #expect(rig.pane.map.rows.map(\.folder) == ["/work/acme", "~/Projects/site"], "and the table shows it")
        #expect(rig.pane.mapTable.selectedRow == 0, "the restored folder is selected")
        #expect(rig.undo.redoActionName == "Remove Folder" && !rig.undo.canUndo)
        try rig.press("Z", [.command, .shift])
        #expect(try rig.files.folders() == ["~/Projects/site": "site"], "⇧⌘Z removes it again")
        #expect(rig.pane.map.rows.map(\.folder) == ["~/Projects/site"])
        #expect(rig.undo.canUndo && !rig.undo.canRedo)
        try rig.press("z")
        try rig.press("z")
        #expect(try rig.files.folders() == ["/work/acme": "acme", "~/Projects/site": "site"], "a second ⌘Z with nothing left does nothing")
        #expect(rig.pane.problem.isHidden && rig.pane.notice.isHidden)
        rig.expectNothingShown()
    }

    @Test("Add Folder through + undoes and redoes, the file written each time; the action names show in the tables' context menu")
    func addUndoRedoAndMenu() throws {
        let rig = try EditingRig(folders: ["/work/acme": "acme"])
        rig.files.chosenFolder = "/srv/My Site"
        rig.pane.window = nil
        rig.pane.addFolder()
        #expect(try rig.files.folders() == ["/work/acme": "acme"], "no window, no chooser")
        rig.pane.window = rig.window
        rig.pane.addFolder()
        #expect(try rig.files.folders() == ["/work/acme": "acme", "/srv/My Site": "my-site"])
        #expect(rig.pane.map.rows[rig.pane.mapTable.selectedRow].folder == "/srv/My Site", "the added folder is selected")

        let menu = rig.pane.editMenu
        #expect(rig.pane.mapTable.menu === menu && rig.pane.toolsTable.menu === menu)
        rig.pane.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == ["Undo Add Folder", "Redo"])
        #expect(menu.items.map { rig.pane.validateMenuItem($0) } == [true, false])
        let undoItem = menu.items[0]
        #expect(undoItem.target === rig.pane)
        #expect(NSApp.sendAction(try #require(undoItem.action), to: undoItem.target, from: undoItem))
        #expect(try rig.files.folders() == ["/work/acme": "acme"], "Undo Add Folder in the menu removes it")
        rig.pane.menuNeedsUpdate(menu)
        #expect(menu.items.map(\.title) == ["Undo", "Redo Add Folder"])
        #expect(menu.items.map { rig.pane.validateMenuItem($0) } == [false, true])
        try rig.focusTable()
        try rig.press("Z", [.command, .shift])
        #expect(try rig.files.folders() == ["/work/acme": "acme", "/srv/My Site": "my-site"])
        rig.expectNothingShown()
    }

    @Test("a folder whose last name another folder's profile uses gets a unique suggestion (site-2, site-3), by + and by a drop; typing the shared name still shares")
    func uniqueSuggestedNames() throws {
        let rig = try EditingRig(folders: ["/work/site": "site"])
        rig.files.chosenFolder = "/srv/Site"
        rig.pane.addFolder()
        #expect(try rig.files.folders() == ["/work/site": "site", "/srv/Site": "site-2"])
        rig.files.chosenFolder = "/home/site"
        rig.pane.addFolder()
        #expect(try rig.files.folders()?["/home/site"] == "site-3")
        // Several in one drop take distinct names among themselves too.
        #expect(rig.pane.add(folders: ["/a/shop", "/b/shop", "/c/SHOP"]) == 3)
        #expect(try rig.files.folders()?.filter { $0.key.hasSuffix("shop") || $0.key.hasSuffix("SHOP") }.values.sorted()
                == ["shop", "shop-2", "shop-3"])
        // Typing the same name on purpose maps the folder to the shared profile.
        rig.pane.rename(folder: "/srv/Site", to: "site")
        #expect(try rig.files.folders()?["/srv/Site"] == "site")
        #expect(rig.undo.undoActionName == "Change Profile")
        rig.expectNothingShown()
    }

    @Test("the unique name keeps the name rule's length and falls back to profile")
    func uniqueNameRule() {
        let rule: (String) -> String? = { $0.count <= 64 ? $0 : nil }
        #expect(ProfilesSettingsPane.uniqueName("site", avoiding: [], validate: rule) == "site")
        #expect(ProfilesSettingsPane.uniqueName("site", avoiding: ["site", "site-2"], validate: rule) == "site-3")
        let long = String(repeating: "a", count: 64)
        let name = ProfilesSettingsPane.uniqueName(long, avoiding: [long], validate: rule)
        #expect(name.count == 64 && name.hasSuffix("-2"))
        #expect(ProfilesSettingsPane.uniqueName("x", avoiding: ["profile"], validate: { _ in nil }) == "profile-2")
    }

    @Test("Turn Off Evaluate undoes to no entry in settings.json; Turn On Evaluate undoes back to off; each redoes")
    func toolSwitchUndoRedo() throws {
        let rig = try EditingRig(sessions: [.init(storeKey: "name:work", name: "work", detail: "", isUsedBySession: true)])
        let pane = rig.pane
        let box = try #require(pane.tableView(pane.toolsTable, viewFor: pane.toolsTable.tableColumns[1], row: 0) as? NSButton)
        box.state = .off
        pane.evaluateToggled(box)
        #expect(try rig.fileSwitches() == ["name:work": false])
        #expect(rig.undo.undoActionName == "Turn Off Evaluate")
        try rig.focusTable()
        try rig.press("z")
        #expect(try rig.fileSwitches() == [:], "the entry leaves the file, as before the switch")
        #expect(rig.store.current.profiles["name:work"] == nil)
        #expect(SettingsStore(stateDirectory: rig.store.stateDirectory).current.allowsEvaluate(storeKey: "name:work"))
        let shown = try #require(pane.tableView(pane.toolsTable, viewFor: pane.toolsTable.tableColumns[1], row: 0) as? NSButton)
        #expect(shown.state == .on, "the table shows it on again")
        try rig.press("Z", [.command, .shift])
        #expect(try rig.fileSwitches() == ["name:work": false])

        pane.setEvaluate(true, row: 0)
        #expect(rig.undo.undoActionName == "Turn On Evaluate")
        #expect(try rig.fileSwitches() == ["name:work": true])
        try rig.press("z")
        #expect(try rig.fileSwitches() == ["name:work": false])
        pane.setEvaluate(false, row: 0)
        #expect(rig.undo.undoActionName == "Turn Off Evaluate" && rig.undo.redoActionName == "Turn On Evaluate",
                "a switch already in that state is no step, so the redo stays")
        rig.expectNothingShown()
    }

    @Test("while a profile name field is being edited ⌘Z and ⇧⌘Z undo and redo its typing only; the pane's step waits for the table")
    func fieldEditorKeepsItsUndo() throws {
        let rig = try EditingRig(folders: ["/a": "one", "/b": "two"])
        try rig.select("/b")
        rig.pane.removeSelectedFolder()
        #expect(try rig.files.folders() == ["/a": "one"])

        let table = rig.pane.mapTable
        let column = table.column(withIdentifier: NSUserInterfaceItemIdentifier(ProfilesSettingsPane.Column.profile))
        let field = try #require(table.view(atColumn: column, row: 0, makeIfNecessary: true) as? NSTextField)
        try #require(rig.window.makeFirstResponder(field))
        let editor = try #require(rig.window.firstResponder as? PersonFieldEditor)
        let typing = try #require(editor.undoManager)
        #expect(typing !== rig.undo, "the field's undo is its own")
        typing.groupsByEvent = false
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        typing.beginUndoGrouping()
        editor.insertText("-x", replacementRange: NSRange(location: NSNotFound, length: 0))
        typing.endUndoGrouping()
        #expect(editor.string == "one-x")

        try rig.press("z")
        #expect(editor.string == "one", "⌘Z undoes the typing")
        try rig.press("z")
        #expect(editor.string == "one" && rig.window.firstResponder === editor, "with the typing undone ⌘Z does nothing")
        #expect(try rig.files.folders() == ["/a": "one"] && rig.undo.canUndo && !rig.undo.canRedo, "the pane's step is untouched")
        try rig.press("Z", [.command, .shift])
        #expect(editor.string == "one-x", "⇧⌘Z redoes the typing")
        try rig.press("z")
        #expect(editor.string == "one")

        // Editing ends with the name as it was, so it changes nothing; then ⌘Z reaches the pane's step.
        try rig.focusTable()
        #expect(!typing.canUndo && !typing.canRedo, "the field's undo empties when its edit ends")
        try rig.press("z")
        #expect(try rig.files.folders() == ["/a": "one", "/b": "two"], "with the table focused ⌘Z undoes Remove Folder")
        rig.expectNothingShown()
    }

    @Test("a step whose undo no longer applies says so in the pane and leaves the files alone: a map changed by hand, a map that can't be used, switches changed since")
    func undoThatNoLongerApplies() throws {
        let rig = try EditingRig(folders: ["/a": "one", "/b": "two"],
                                 sessions: [.init(storeKey: "name:work", name: "work", detail: "", isUsedBySession: true)])
        try rig.select("/b")
        rig.pane.removeSelectedFolder()
        try rig.files.write(["/a": "one", "/b": "elsewhere"])
        let byHand = try rig.files.bytes()
        try rig.focusTable()
        try rig.press("z")
        #expect(try rig.files.bytes() == byHand, "the file is left as it was")
        #expect(!rig.pane.problem.isHidden)
        #expect(rig.pane.problem.stringValue
            == "Offstage couldn't undo Remove Folder: the profile map has changed (/b is in it now). Nothing was changed.")
        #expect(rig.pane.map.rows == [.init(folder: "/a", profile: "one"), .init(folder: "/b", profile: "elsewhere")],
                "the table shows the file as it is")
        #expect(!rig.undo.canUndo && !rig.undo.canRedo, "the step that could not apply is gone")

        rig.pane.rename(row: 1, to: "three")
        try rig.files.write(["/a": "one"])
        try rig.press("z")
        #expect(rig.pane.problem.stringValue
            == "Offstage couldn't undo Rename Profile: the profile map has changed (/b is no longer in it). Nothing was changed.")
        #expect(try rig.files.folders() == ["/a": "one"])

        rig.pane.rename(row: 0, to: "uno")
        try rig.state(write: Data("not json".utf8))
        let broken = try rig.files.bytes()
        try rig.press("z")
        #expect(rig.pane.problem.stringValue == "Offstage couldn't undo Rename Profile: the profile map can't be used now. Nothing was changed.")
        #expect(try rig.files.bytes() == broken)

        let row = try #require(rig.pane.profiles.firstIndex { $0.storeKey == "name:work" })
        rig.pane.setEvaluate(false, row: row)
        try rig.store.update { $0.profiles["name:work"] = ProfileToolSettings(name: "work", allowsEvaluate: true) }
        try rig.press("z")
        #expect(rig.pane.problem.stringValue
            == "Offstage couldn't undo Turn Off Evaluate: the tool switches of work have changed. Nothing was changed.")
        #expect(try rig.fileSwitches() == ["name:work": true])
        rig.expectNothingShown()
    }

    @Test("a change made from a stale table is refused when the file changed under it; a map that can't be written says so and leaves no step")
    func staleAndFailingChanges() throws {
        let rig = try EditingRig(folders: ["/a": "one", "/b": "two"])
        try rig.select("/b")
        try rig.files.write(["/a": "one"])
        rig.pane.removeSelectedFolder()
        #expect(rig.pane.problem.stringValue == "Offstage couldn't make this change: the profile map has changed (/b is no longer in it). "
            + "Nothing was changed; the lists now show the files as they are.")
        #expect(rig.pane.map.rows == [.init(folder: "/a", profile: "one")])
        #expect(!rig.undo.canUndo)

        rig.files.saveError = DiskFull()
        rig.pane.add(folder: "/c")
        #expect(rig.pane.problem.stringValue == "Offstage couldn't change the profile map (disk full).")
        #expect(try rig.files.folders() == ["/a": "one"] && !rig.undo.canUndo)
        rig.files.saveError = nil
        rig.pane.add(folder: "/c")
        rig.files.saveError = DiskFull()
        try rig.focusTable()
        try rig.press("z")
        #expect(rig.pane.problem.stringValue
            == "Offstage couldn't undo Add Folder: the profile map couldn't be written (disk full). Nothing was changed.")
        #expect(try rig.files.folders() == ["/a": "one", "/c": "c"])
        rig.expectNothingShown()
    }

    // MARK: Rename keeps the switches (ofs-m15)

    @Test("renaming a folder's profile carries its Evaluate switch to the new name; undo restores the old name and switch, redo the new")
    func renameKeepsSwitches() throws {
        let rig = try EditingRig(folders: ["~/Projects/site": "site"],
                                 switches: ["name:site": ProfileToolSettings(name: "site", allowsEvaluate: false)])
        rig.pane.rename(row: 0, to: "Work")
        #expect(try rig.files.folders() == ["~/Projects/site": "work"])
        #expect(try rig.fileSwitches() == ["name:work": false], "the switch went with the name, and the old name's entry left")
        #expect(rig.store.current.profiles["name:work"] == ProfileToolSettings(name: "work", allowsEvaluate: false))
        #expect(rig.pane.profiles.map(\.name) == ["work"])
        #expect(rig.undo.undoActionName == "Rename Profile")
        #expect(rig.pane.notice.isHidden, "nothing to say: the switches carried over")

        try rig.focusTable()
        try rig.press("z")
        #expect(try rig.files.folders() == ["~/Projects/site": "site"])
        #expect(try rig.fileSwitches() == ["name:site": false])
        #expect(rig.store.current.profiles == ["name:site": ProfileToolSettings(name: "site", allowsEvaluate: false)])
        try rig.press("Z", [.command, .shift])
        #expect(try rig.files.folders() == ["~/Projects/site": "work"])
        #expect(try rig.fileSwitches() == ["name:work": false])
        rig.expectNothingShown()
    }

    @Test("a rename onto a name another folder uses keeps that profile's switches, drops the renamed folder's, and says so; undo restores both")
    func renameOntoUsedName() throws {
        let rig = try EditingRig(folders: ["/clients/acme": "acme", "/clients/site": "site"],
                                 switches: ["name:site": ProfileToolSettings(name: "site", allowsEvaluate: false)])
        let row = try #require(rig.pane.map.rows.firstIndex { $0.folder == "/clients/site" })
        rig.pane.rename(row: row, to: "acme")
        #expect(try rig.files.folders() == ["/clients/acme": "acme", "/clients/site": "acme"])
        #expect(try rig.fileSwitches() == [:], "acme keeps its switches (none set), and site's left with the rename")
        #expect(rig.store.current.allowsEvaluate(storeKey: "name:acme"))
        #expect(rig.undo.undoActionName == "Change Profile")
        #expect(!rig.pane.notice.isHidden)
        #expect(rig.pane.notice.stringValue == "/clients/site now uses the profile acme, which keeps its own tool switches "
            + "(Evaluate on). The switches it had as site (Evaluate off) were not carried over.")
        #expect(rig.pane.profiles.map(\.name) == ["acme"])

        try rig.focusTable()
        try rig.press("z")
        #expect(try rig.files.folders() == ["/clients/acme": "acme", "/clients/site": "site"])
        #expect(try rig.fileSwitches() == ["name:site": false], "undo restores the renamed folder's switch")
        #expect(rig.store.current.allowsEvaluate(storeKey: "name:acme"), "and leaves acme's as they were")
        #expect(rig.pane.notice.isHidden)
        try rig.press("Z", [.command, .shift])
        #expect(try rig.fileSwitches() == [:])
        #expect(!rig.pane.notice.isHidden, "redo says it again")
        rig.expectNothingShown()
    }

    @Test("the name's own switches win over the renamed folder's: acme off stays off, and site's on is not carried")
    func renameOntoSwitchedName() throws {
        let rig = try EditingRig(folders: ["/clients/acme": "acme", "/clients/site": "site"],
                                 switches: ["name:acme": ProfileToolSettings(name: "acme", allowsEvaluate: false)])
        let row = try #require(rig.pane.map.rows.firstIndex { $0.folder == "/clients/site" })
        rig.pane.rename(row: row, to: "acme")
        #expect(try rig.fileSwitches() == ["name:acme": false])
        #expect(rig.pane.notice.stringValue.contains("(Evaluate off). The switches it had as site (Evaluate on) were not carried over."))
        try rig.focusTable()
        try rig.press("z")
        #expect(try rig.fileSwitches() == ["name:acme": false])
        #expect(try rig.files.folders() == ["/clients/acme": "acme", "/clients/site": "site"])
        rig.expectNothingShown()
    }

    @Test("the old name keeps its switches while another folder or a session still uses it; the new name gets a copy")
    func renameWhileOldNameInUse() throws {
        let off = ProfileToolSettings(name: "site", allowsEvaluate: false)
        let shared = try EditingRig(folders: ["/one": "site", "/two": "site"], switches: ["name:site": off])
        shared.pane.rename(row: 0, to: "solo")
        #expect(try shared.files.folders() == ["/one": "solo", "/two": "site"])
        #expect(try shared.fileSwitches() == ["name:site": false, "name:solo": false])

        let attached = try EditingRig(folders: ["/one": "site"], switches: ["name:site": off],
                                      sessions: [.init(storeKey: "name:site", name: "site", detail: "", isUsedBySession: true)])
        attached.pane.rename(row: 0, to: "solo")
        #expect(try attached.fileSwitches() == ["name:site": false, "name:solo": false], "the attached session keeps its switch")
        try attached.focusTable()
        try attached.press("z")
        #expect(try attached.fileSwitches() == ["name:site": false])

        let usedNew = try EditingRig(folders: ["/one": "site"], switches: ["name:site": off],
                                     sessions: [.init(storeKey: "name:work", name: "work", detail: "", isUsedBySession: true)])
        usedNew.pane.rename(row: 0, to: "work")
        #expect(usedNew.undo.undoActionName == "Change Profile", "a session's --profile work is a profile already")
        #expect(try usedNew.fileSwitches() == [:])
        #expect(usedNew.pane.notice.stringValue.contains("were not carried over"))
    }

    // MARK: Rename keeps the saved logins (ofs-5mq.2)

    @Test("renaming a folder's profile carries its saved logins' store to the new name; undo brings it back, redo moves it again")
    func renameCarriesSavedLogins() throws {
        let logins = UUID()
        let rig = try EditingRig(folders: ["~/Projects/site": "site"])
        rig.files.savedStores = ["name:site": logins]
        rig.pane.rename(row: 0, to: "work")
        #expect(try rig.files.folders() == ["~/Projects/site": "work"])
        #expect(rig.files.savedStores == ["name:work": logins], "the logins went with the name, and the old name has none")
        #expect(rig.undo.undoActionName == "Rename Profile")
        #expect(rig.pane.notice.isHidden, "nothing to say: the logins carried over")

        try rig.focusTable()
        try rig.press("z")
        #expect(try rig.files.folders() == ["~/Projects/site": "site"])
        #expect(rig.files.savedStores == ["name:site": logins])
        try rig.press("Z", [.command, .shift])
        #expect(rig.files.savedStores == ["name:work": logins])
        rig.expectNothingShown()
    }

    @Test("a running session of the folder itself does not hold the logins back: the renamed profile keeps them")
    func renameWithFolderSessionOnOldName() throws {
        let logins = UUID()
        let rig = try EditingRig(folders: ["/one": "site"],
                                 sessions: [.init(storeKey: "name:site", name: "site", detail: "", isUsedBySession: true)])
        rig.files.savedStores = ["name:site": logins]
        rig.pane.rename(row: 0, to: "solo")
        #expect(rig.undo.undoActionName == "Rename Profile")
        #expect(rig.files.savedStores == ["name:solo": logins], "a renamed profile keeps its logins")
        try rig.focusTable()
        try rig.press("z")
        #expect(rig.files.savedStores == ["name:site": logins])
    }

    @Test("a session that asked for the old name by name keeps the logins with it, the new name starts with none, and the pane says so")
    func renameWithNamedSessionOnOldName() throws {
        let logins = UUID()
        let rig = try EditingRig(folders: ["/one": "site"],
                                 sessions: [.init(storeKey: "name:site", name: "site", detail: "", isUsedBySession: true, isNamedBySession: true)])
        rig.files.savedStores = ["name:site": logins]
        rig.pane.rename(row: 0, to: "solo")
        #expect(rig.undo.undoActionName == "Rename Profile")
        #expect(rig.files.savedStores == ["name:site": logins], "two profiles never share one store")
        #expect(rig.pane.notice.stringValue == "/one now uses the new profile solo, which starts with no saved logins: "
            + "the logins saved as site stay with it, since a running session asked for site.")
    }

    @Test("while another folder still uses the old name, its logins stay with it, the new name starts with none, and the pane says so")
    func renameLeavesSharedLogins() throws {
        let logins = UUID()
        let rig = try EditingRig(folders: ["/one": "site", "/two": "site"])
        rig.files.savedStores = ["name:site": logins]
        rig.pane.rename(row: 0, to: "solo")
        #expect(try rig.files.folders() == ["/one": "solo", "/two": "site"])
        #expect(rig.undo.undoActionName == "Rename Profile")
        #expect(rig.files.savedStores == ["name:site": logins], "two profiles never share one store")
        #expect(rig.pane.notice.stringValue == "/one now uses the new profile solo, which starts with no saved logins: "
            + "the logins saved as site stay with it, since another folder still uses site.")
    }

    @Test("a name with saved logins of its own is a profile already: Change Profile uses its logins, and the old name keeps its own")
    func renameOntoNameWithLogins() throws {
        let site = UUID(), work = UUID()
        let rig = try EditingRig(folders: ["/a": "site"])
        rig.files.savedStores = ["name:site": site, "name:work": work]
        rig.pane.rename(row: 0, to: "work")
        #expect(rig.undo.undoActionName == "Change Profile")
        #expect(try rig.files.folders() == ["/a": "work"])
        #expect(rig.files.savedStores == ["name:site": site, "name:work": work], "no store moved")
        #expect(rig.pane.notice.stringValue == "/a now uses the profile work and its saved logins; the logins saved as site stay with site.")
        try rig.focusTable()
        try rig.press("z")
        #expect(try rig.files.folders() == ["/a": "site"])
        #expect(rig.files.savedStores == ["name:site": site, "name:work": work])
    }

    @Test("undo is refused, changing nothing, when the new name's logins changed since the rename")
    func undoRefusedWhenLoginsChanged() throws {
        let logins = UUID()
        let rig = try EditingRig(folders: ["/a": "site"])
        rig.files.savedStores = ["name:site": logins]
        rig.pane.rename(row: 0, to: "work")
        rig.files.savedStores["name:work"] = UUID()
        let changed = rig.files.savedStores
        try rig.focusTable()
        try rig.press("z")
        #expect(rig.pane.problem.stringValue == "Offstage couldn't undo Rename Profile: the saved logins of work have changed. Nothing was changed.")
        #expect(try rig.files.folders() == ["/a": "work"])
        #expect(rig.files.savedStores == changed)
    }

    @Test("when the logins cannot be moved, the map is put back and nothing changes, and no undo step is left")
    func storeWriteFailure() throws {
        let logins = UUID()
        let rig = try EditingRig(folders: ["/a": "site"],
                                 switches: ["name:site": ProfileToolSettings(name: "site", allowsEvaluate: false)])
        rig.files.savedStores = ["name:site": logins]
        rig.files.storeError = DiskFull()
        rig.pane.rename(row: 0, to: "work")
        #expect(try rig.files.folders() == ["/a": "site"], "the map was written back")
        #expect(rig.files.savedStores == ["name:site": logins])
        #expect(try rig.fileSwitches() == ["name:site": false], "the switches were not touched")
        #expect(rig.pane.problem.stringValue == "Offstage couldn't move the saved logins (disk full). Nothing was changed.")
        #expect(!rig.undo.canUndo)
        rig.expectNothingShown()
    }

    // MARK: Drops (ofs-ml8.27)

    @Test("dropping a folder from the Finder adds it with a profile named after it, in the table and the file, as one step ⌘Z undoes")
    func dropOneFolder() throws {
        let fixtures = try DropFixtures()
        let rig = try EditingRig(folders: ["/work/acme": "acme"])
        let drag = StandInDrag(urls: [fixtures.alpha])
        defer { drag.finish() }
        let table = rig.pane.mapTable
        #expect(table.registeredDraggedTypes.contains(.fileURL))
        #expect(rig.pane.tableView(table, validateDrop: drag, proposedRow: 0, proposedDropOperation: .above) == .copy)
        #expect(rig.pane.tableView(rig.pane.toolsTable, validateDrop: drag, proposedRow: 0, proposedDropOperation: .on) == [],
                "the Tools table takes no folders")
        #expect(rig.pane.tableView(table, acceptDrop: drag, row: -1, dropOperation: .on))
        let key = fixtures.key(fixtures.alpha)
        #expect(try rig.files.folders() == ["/work/acme": "acme", key: "alpha-site"])
        #expect(rig.pane.map.rows.map(\.folder).contains(key))
        #expect(table.selectedRow == rig.pane.map.rows.firstIndex { $0.folder == key })
        #expect(rig.undo.undoActionName == "Add Folder")
        #expect(rig.announced == ["Added 1 folder."])
        try rig.focusTable()
        try rig.press("z")
        #expect(try rig.files.folders() == ["/work/acme": "acme"], "⌘Z takes the drop back")
        rig.expectNothingShown()
    }

    @Test("dropping several folders adds each, in one step: one ⌘Z removes them all, ⇧⌘Z adds them all again; a link to a folder counts")
    func dropSeveralFolders() throws {
        let fixtures = try DropFixtures()
        let rig = try EditingRig()
        let drag = StandInDrag(urls: [fixtures.beta, fixtures.gamma, fixtures.link])
        defer { drag.finish() }
        #expect(rig.pane.tableView(rig.pane.mapTable, validateDrop: drag, proposedRow: 0, proposedDropOperation: .on) == .copy)
        #expect(rig.pane.tableView(rig.pane.mapTable, acceptDrop: drag, row: -1, dropOperation: .on))
        let expected = [fixtures.key(fixtures.beta): "beta", fixtures.key(fixtures.gamma): "gamma"]
        #expect(try rig.files.folders() == expected, "the link names beta, which the same drop adds")
        #expect(rig.undo.undoActionName == "Add Folders")
        #expect(rig.announced == ["Added 2 folders."])
        try rig.focusTable()
        try rig.press("z")
        #expect(try rig.files.folders() == [:])
        #expect(!rig.undo.canUndo, "one step")
        try rig.press("Z", [.command, .shift])
        #expect(try rig.files.folders() == expected)

        let linked = try EditingRig()
        let link = StandInDrag(urls: [fixtures.link])
        defer { link.finish() }
        #expect(linked.pane.tableView(linked.pane.mapTable, acceptDrop: link, row: -1, dropOperation: .on))
        #expect(try linked.files.folders() == [fixtures.key(fixtures.link): "link-to-beta"])
        rig.expectNothingShown()
    }

    @Test("files, packages, missing paths, text, web addresses and a drag that mixes a file with a folder are refused: no highlight, no change")
    func dropRefusals() throws {
        let fixtures = try DropFixtures()
        let rig = try EditingRig(folders: ["/work/acme": "acme"])
        let before = try rig.files.bytes()
        let drags = [
            StandInDrag(urls: [fixtures.file]), StandInDrag(urls: [fixtures.package]), StandInDrag(urls: [fixtures.missing]),
            StandInDrag(strings: ["/tmp/some-folder"]), StandInDrag(urls: [try #require(URL(string: "https://example.com/folder/"))]),
            StandInDrag(urls: [fixtures.alpha, fixtures.file]), StandInDrag(),
        ]
        defer { drags.forEach { $0.finish() } }
        for (index, drag) in drags.enumerated() {
            #expect(rig.pane.tableView(rig.pane.mapTable, validateDrop: drag, proposedRow: 0, proposedDropOperation: .on) == [], "drag \(index)")
            #expect(!rig.pane.tableView(rig.pane.mapTable, acceptDrop: drag, row: -1, dropOperation: .on), "drag \(index)")
        }
        #expect(try rig.files.bytes() == before)
        #expect(!rig.undo.canUndo && rig.announced.isEmpty && rig.pane.problem.isHidden && rig.pane.notice.isHidden)

        let linkOnly = StandInDrag(urls: [fixtures.alpha], mask: .link)
        let moveOnly = StandInDrag(urls: [fixtures.alpha], mask: .move)
        defer { linkOnly.finish(); moveOnly.finish() }
        #expect(rig.pane.tableView(rig.pane.mapTable, validateDrop: linkOnly, proposedRow: 0, proposedDropOperation: .on) == .link)
        #expect(rig.pane.tableView(rig.pane.mapTable, validateDrop: moveOnly, proposedRow: 0, proposedDropOperation: .on) == [])
        rig.expectNothingShown()
    }

    @Test("a dropped folder the map lists already is named and selected as + does; with new ones beside it only those are added")
    func dropAlreadyMapped() throws {
        let fixtures = try DropFixtures()
        let listed = fixtures.key(fixtures.beta)
        let rig = try EditingRig(folders: ["/work/acme": "acme", listed: "beta"])
        let again = StandInDrag(urls: [fixtures.beta])
        defer { again.finish() }
        #expect(rig.pane.tableView(rig.pane.mapTable, validateDrop: again, proposedRow: 0, proposedDropOperation: .on) == .copy)
        #expect(!rig.pane.tableView(rig.pane.mapTable, acceptDrop: again, row: -1, dropOperation: .on))
        #expect(rig.pane.notice.stringValue == "\(listed) is already in the list.")
        #expect(rig.pane.mapTable.selectedRow == rig.pane.map.rows.firstIndex { $0.folder == listed })
        #expect(rig.announced == ["\(listed) is already in the list."])
        #expect(!rig.undo.canUndo)

        rig.pane.notice.stringValue = ""
        rig.files.chosenFolder = fixtures.beta.path + "/"
        rig.pane.addFolder()
        #expect(rig.pane.notice.stringValue == "\(listed) is already in the list.", "+ says the same, for another spelling of the path")
        let viaLink = StandInDrag(urls: [fixtures.link])
        defer { viaLink.finish() }
        #expect(!rig.pane.tableView(rig.pane.mapTable, acceptDrop: viaLink, row: -1, dropOperation: .on))
        #expect(rig.announced.last == "\(listed) is already in the list.", "a link to a listed folder is that folder")
        #expect(!rig.undo.canUndo)

        let mixed = StandInDrag(urls: [fixtures.beta, fixtures.gamma])
        defer { mixed.finish() }
        #expect(rig.pane.tableView(rig.pane.mapTable, acceptDrop: mixed, row: -1, dropOperation: .on))
        #expect(try rig.files.folders() == ["/work/acme": "acme", listed: "beta", fixtures.key(fixtures.gamma): "gamma"])
        #expect(rig.pane.notice.stringValue == "\(listed) is already in the list.")
        #expect(rig.undo.undoActionName == "Add Folder")
        #expect(rig.announced.last == "Added 1 folder. \(listed) is already in the list.")
        rig.expectNothingShown()
    }

    @Test("a map that can't be used, or no profile map at all, takes no drop")
    func dropOnLockedMap() throws {
        let fixtures = try DropFixtures()
        let rig = try EditingRig()
        try rig.state(write: Data("not json".utf8))
        rig.pane.refresh()
        let drag = StandInDrag(urls: [fixtures.alpha])
        defer { drag.finish() }
        #expect(rig.pane.tableView(rig.pane.mapTable, validateDrop: drag, proposedRow: 0, proposedDropOperation: .on) == [])
        #expect(!rig.pane.tableView(rig.pane.mapTable, acceptDrop: drag, row: -1, dropOperation: .on))
        #expect(try rig.files.bytes() == Data("not json".utf8))

        let none = ProfilesSettingsPane(store: rig.store, source: nil) { _ in }
        #expect(none.tableView(none.mapTable, validateDrop: drag, proposedRow: 0, proposedDropOperation: .on) == [])
    }

    // MARK: The store

    @Test("a profile entry removed in memory leaves settings.json, with its unknown keys; a value that is not an object stays")
    func storeRemovesEntries() throws {
        let state = try editingScratchState()
        let file = """
            {"version": 1, "profiles": {"name:gone": {"name": "gone", "color": "red", "tools": {"evaluate": false}},
                                        "name:kept": {"name": "kept", "tools": {"evaluate": false}}, "odd": 7}}
            """
        try state.write(Data(file.utf8), named: SettingsStore.fileName)
        let store = SettingsStore(stateDirectory: state)
        try store.update { $0.profiles["name:gone"] = nil }
        let top = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.fileURL)) as? [String: Any])
        let profiles = try #require(top["profiles"] as? [String: Any])
        #expect(Set(profiles.keys) == ["name:kept", "odd"])
        #expect(SettingsStore(stateDirectory: state).current.allowsEvaluate(storeKey: "name:gone"))
        #expect(!SettingsStore(stateDirectory: state).current.allowsEvaluate(storeKey: "name:kept"))
    }
}

extension EditingRig {
    /// Replaces profiles.json with `data`, as a person editing it by hand would.
    fileprivate func state(write data: Data) throws {
        try files.state.write(data, named: FileProfiles.fileName)
    }
}
