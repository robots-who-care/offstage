import AppKit
import Foundation
import Synchronization
import Testing

@testable import HostShell

/// A private state folder for one test, under the temporary directory: never the person's own.
private func settingsScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-settings-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

private func json(_ url: URL) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
}

/// Every label's and field's text in `view`, depth first.
@MainActor
private func texts(in view: NSView) -> [String] {
    var found: [String] = []
    var pending: [NSView] = [view]
    while let next = pending.popLast() {
        if let field = next as? NSTextField { found.append(field.stringValue) }
        pending.append(contentsOf: next.subviews)
    }
    return found
}

@Suite("Settings store (ofs-ml8.19)")
struct SettingsStoreTests {
    @Test("with no file every setting has its default: 24 hours, every tool allowed, no pane remembered")
    func defaults() throws {
        let store = SettingsStore(stateDirectory: try settingsScratchState())
        #expect(store.current == OffstageSettings())
        #expect(store.current.detachedKeep == .oneDay && store.detachedKeepSeconds == 86_400)
        #expect(store.current.allowsEvaluate(storeKey: "name:work"))
        #expect(store.current.lastPane == nil)
        #expect(store.problem == nil)
        #expect(!FileManager.default.fileExists(atPath: store.fileURL.path), "reading writes nothing")
    }

    @Test("the keep time offers 1 hour, 8 hours, 24 hours, 3 days and 1 week")
    func keepChoices() {
        #expect(DetachedKeep.allCases.map(\.title) == ["1 hour", "8 hours", "24 hours", "3 days", "1 week"])
        #expect(DetachedKeep.allCases.map(\.seconds) == [3_600, 28_800, 86_400, 259_200, 604_800])
        #expect(DetachedKeep.standard == .oneDay)
    }

    @Test("the keep time's observers run when an update changes the keep time, not for other changes or the same value")
    func keepObservers() throws {
        let store = SettingsStore(stateDirectory: try settingsScratchState())
        let calls = Mutex(0)
        store.onDetachedKeepChange { calls.withLock { $0 += 1 } }
        try store.update { $0.detachedKeep = .oneHour }
        #expect(calls.withLock { $0 } == 1)
        try store.update { $0.detachedKeep = .oneHour }
        try store.update { $0.warnsBeforeQuitting = false }
        #expect(calls.withLock { $0 } == 1)
        try store.update { $0.detachedKeep = .oneWeek }
        #expect(calls.withLock { $0 } == 2)
    }

    @Test("a change applies at once and is written to settings.json (0600, versioned); a new store reads it back")
    func roundTrip() throws {
        let state = try settingsScratchState()
        let store = SettingsStore(stateDirectory: state)
        try store.update {
            $0.detachedKeep = .threeDays
            $0.profiles["name:work"] = ProfileToolSettings(name: "work", allowsEvaluate: false)
            $0.lastPane = .profiles
        }
        #expect(store.detachedKeepSeconds == 259_200, "the same store answers with the change at its next read")
        #expect(!store.current.allowsEvaluate(storeKey: "name:work"))
        #expect(store.current.allowsEvaluate(storeKey: "name:other"))
        var status = stat()
        #expect(stat(store.fileURL.path, &status) == 0 && status.st_mode & 0o777 == 0o600)
        let written = try json(store.fileURL)
        #expect(written["version"] as? Int == 1)
        #expect(written["detachedKeepSeconds"] as? Int == 259_200)
        #expect(written["settingsPane"] as? String == "profiles")
        let profile = try #require((written["profiles"] as? [String: Any])?["name:work"] as? [String: Any])
        #expect(profile["name"] as? String == "work")
        #expect((profile["tools"] as? [String: Any])?["evaluate"] as? Bool == false)
        #expect(SettingsStore(stateDirectory: state).current == store.current)
    }

    @Test("a profile's read-only default is off unless set, written as readOnly only while on, and read back (ofs-5uz.32)")
    func readOnlyDefault() throws {
        let state = try settingsScratchState()
        let file = """
            {"version": 1, "profiles": {"name:work": {"name": "work", "readOnly": true, "tools": {"evaluate": true}},
                                        "name:odd": {"name": "odd", "readOnly": "yes"}}}
            """
        try state.write(Data(file.utf8), named: SettingsStore.fileName)
        let store = SettingsStore(stateDirectory: state)
        #expect(store.current.startsReadOnly(storeKey: "name:work"))
        #expect(!store.current.startsReadOnly(storeKey: "name:odd"), "a value that is not a Boolean reads as off")
        #expect(!store.current.startsReadOnly(storeKey: "name:unknown"))

        try store.update { $0.profiles["name:work"]?.allowsEvaluate = false }
        let kept = try #require((try json(store.fileURL)["profiles"] as? [String: Any])?["name:work"] as? [String: Any])
        #expect(kept["readOnly"] as? Bool == true, "a change to another switch keeps it")
        try store.update {
            $0.profiles["name:work"]?.startsReadOnly = false
            $0.profiles["name:new"] = ProfileToolSettings(name: "new")
        }
        let profiles = try #require(try json(store.fileURL)["profiles"] as? [String: Any])
        #expect((profiles["name:work"] as? [String: Any])?["readOnly"] == nil, "off is written by leaving it out")
        #expect((profiles["name:new"] as? [String: Any])?["readOnly"] == nil)
        #expect(SettingsStore(stateDirectory: state).current == store.current)
    }

    @Test("a profile keeps saved logins unless set, written as savedLogins false only while off, and read back (ofs-5mq.3)")
    func savedLoginsSetting() throws {
        let state = try settingsScratchState()
        let file = """
            {"version": 1, "profiles": {"name:private": {"name": "private", "savedLogins": false},
                                        "name:odd": {"name": "odd", "savedLogins": "no"}}}
            """
        try state.write(Data(file.utf8), named: SettingsStore.fileName)
        let store = SettingsStore(stateDirectory: state)
        #expect(!store.current.keepsSavedLogins(storeKey: "name:private"))
        #expect(store.current.keepsSavedLogins(storeKey: "name:odd"), "a value that is not a Boolean reads as on")
        #expect(store.current.keepsSavedLogins(storeKey: "name:unknown"))

        try store.update { $0.profiles["name:private"]?.allowsEvaluate = false }
        let kept = try #require((try json(store.fileURL)["profiles"] as? [String: Any])?["name:private"] as? [String: Any])
        #expect(kept["savedLogins"] as? Bool == false, "a change to another switch keeps it")
        try store.update {
            $0.profiles["name:private"]?.keepsSavedLogins = true
            $0.profiles["name:new"] = ProfileToolSettings(name: "new")
        }
        let profiles = try #require(try json(store.fileURL)["profiles"] as? [String: Any])
        #expect((profiles["name:private"] as? [String: Any])?["savedLogins"] == nil, "on is written by leaving it out")
        #expect((profiles["name:new"] as? [String: Any])?["savedLogins"] == nil)
        #expect(SettingsStore(stateDirectory: state).current == store.current)
    }

    @Test("keys this version does not know survive a write: at the top, in a profile and in its tools")
    func keepsUnknownKeys() throws {
        let state = try settingsScratchState()
        let file = """
            {"version": 1, "detachedKeepSeconds": 3600, "notifications": {"sound": false},
             "profiles": {"name:work": {"name": "work", "color": "blue", "tools": {"evaluate": true, "screenshot": false}},
                          "name:later": {"name": "later", "tools": {"evaluate": false}}}}
            """
        try state.write(Data(file.utf8), named: SettingsStore.fileName)
        let store = SettingsStore(stateDirectory: state)
        #expect(store.current.detachedKeep == .oneHour)
        #expect(!store.current.allowsEvaluate(storeKey: "name:later"))
        try store.update { $0.profiles["name:work"]?.allowsEvaluate = false }
        let written = try json(store.fileURL)
        #expect((written["notifications"] as? [String: Any])?["sound"] as? Bool == false)
        let work = try #require((written["profiles"] as? [String: Any])?["name:work"] as? [String: Any])
        #expect(work["color"] as? String == "blue")
        #expect((work["tools"] as? [String: Any])?["screenshot"] as? Bool == false)
        #expect((work["tools"] as? [String: Any])?["evaluate"] as? Bool == false)
        #expect(written["detachedKeepSeconds"] as? Int == 3_600)
    }

    @Test("an unusable file gives the defaults and a problem, and is replaced only when a setting changes")
    func unusableFile() throws {
        let state = try settingsScratchState()
        for (contents, words) in [("not json", "not a JSON object"), ("{\"version\": 2}", "\"version\" is not 1"),
                                  ("{\"version\": true}", "\"version\" is not 1")] {
            try state.write(Data(contents.utf8), named: SettingsStore.fileName)
            let store = SettingsStore(stateDirectory: state)
            #expect(store.current == OffstageSettings(), "\(contents)")
            #expect(store.problem?.contains(words) == true, "\(contents): \(store.problem ?? "no problem")")
            #expect(try String(contentsOf: store.fileURL, encoding: .utf8) == contents, "reading leaves it alone")
            try store.update { $0.detachedKeep = .eightHours }
            #expect(store.problem == nil)
            #expect(try json(store.fileURL)["detachedKeepSeconds"] as? Int == 28_800)
        }
    }

    @Test("a file that can't be used is read again at each use until it can (ofs-dc5); then it is kept in memory as before")
    func unusableFileReadAgain() throws {
        let state = try settingsScratchState()
        try state.write(Data("not json".utf8), named: SettingsStore.fileName)
        let store = SettingsStore(stateDirectory: state)
        #expect(store.snapshot.problem?.contains("not a JSON object") == true)
        try state.write(Data(#"{"version": 2}"#.utf8), named: SettingsStore.fileName)
        #expect(store.problem?.contains(#""version" is not 1"#) == true, "the newest reason")

        try state.write(Data(#"{"version": 1, "detachedKeepSeconds": 3600, "profiles": {"name:a": {"name": "a", "tools": {"evaluate": false}}}}"#.utf8),
                        named: SettingsStore.fileName)
        let fixed = store.snapshot
        #expect(fixed.problem == nil && fixed.settings.detachedKeep == .oneHour && !fixed.settings.allowsEvaluate(storeKey: "name:a"))
        try state.write(Data("broken again".utf8), named: SettingsStore.fileName)
        #expect(store.problem == nil && store.current.detachedKeep == .oneHour, "a file read once is kept: the app is its only writer")

        // Removed while it could not be used: the defaults, with no problem.
        let other = SettingsStore(stateDirectory: state)
        #expect(other.problem != nil)
        try FileManager.default.removeItem(at: other.fileURL)
        #expect(other.snapshot.problem == nil && other.current == OffstageSettings())
        #expect(!FileManager.default.fileExists(atPath: other.fileURL.path), "reading writes nothing")
    }

    @Test("while the file can't be used and can't be written, a change stays in memory with the problem")
    func unusableAndUnwritable() throws {
        let state = try settingsScratchState()
        try state.write(Data("not json".utf8), named: SettingsStore.fileName)
        let store = SettingsStore(stateDirectory: state)
        #expect(store.problem != nil)
        #expect(chmod(state.root.path, 0o500) == 0)
        defer { chmod(state.root.path, 0o700) }
        #expect(throws: StateDirectory.Failure.self) { try store.update { $0.detachedKeep = .oneWeek } }
        #expect(store.current.detachedKeep == .oneWeek, "the change applies until Offstage quits")
        #expect(store.problem?.contains("not a JSON object") == true, "the file still can't be used")
    }

    @Test("a keep time that is not offered, or a switch that is not a Boolean, reads as its default")
    func oddValues() throws {
        let state = try settingsScratchState()
        let file = """
            {"version": 1, "detachedKeepSeconds": 7200, "settingsPane": "later",
             "profiles": {"name:a": {"name": "a", "tools": {"evaluate": 0}}, "name:b": "not an object"}}
            """
        try state.write(Data(file.utf8), named: SettingsStore.fileName)
        let settings = SettingsStore(stateDirectory: state).current
        #expect(settings.detachedKeep == .oneDay)
        #expect(settings.allowsEvaluate(storeKey: "name:a"))
        #expect(settings.profiles["name:b"] == nil)
        #expect(settings.lastPane == nil)
    }

    @Test("the pause of every session is off by default, written as allSessionsPaused (0600, versioned), read back by a new store, and kept with unknown keys (ofs-ml8.13)")
    func pauseKey() throws {
        let state = try settingsScratchState()
        try state.write(Data(#"{"version": 1, "detachedKeepSeconds": 3600, "notifications": {"sound": false}}"#.utf8),
                        named: SettingsStore.fileName)
        let store = SettingsStore(stateDirectory: state)
        #expect(!store.current.allSessionsPaused && !OffstageSettings().allSessionsPaused)
        try store.update { $0.allSessionsPaused = true }
        #expect(store.current.allSessionsPaused)
        var status = stat()
        #expect(stat(store.fileURL.path, &status) == 0 && status.st_mode & 0o777 == 0o600)
        let written = try json(store.fileURL)
        #expect(written["allSessionsPaused"] as? Bool == true)
        #expect(written["version"] as? Int == 1)
        #expect((written["notifications"] as? [String: Any])?["sound"] as? Bool == false, "a later version's key survives")
        #expect(written["detachedKeepSeconds"] as? Int == 3_600)
        #expect(SettingsStore(stateDirectory: state).current.allSessionsPaused, "a relaunch reads the pause back")
        try store.update { $0.allSessionsPaused = false }
        #expect(try json(store.fileURL)["allSessionsPaused"] as? Bool == false)
        #expect(!SettingsStore(stateDirectory: state).current.allSessionsPaused)
    }

    @Test("a pause that is not a Boolean reads as off")
    func pauseOddValue() throws {
        let state = try settingsScratchState()
        try state.write(Data(#"{"version": 1, "allSessionsPaused": 1}"#.utf8), named: SettingsStore.fileName)
        #expect(!SettingsStore(stateDirectory: state).current.allSessionsPaused)
        try state.write(Data(#"{"version": 1, "allSessionsPaused": "yes"}"#.utf8), named: SettingsStore.fileName)
        #expect(!SettingsStore(stateDirectory: state).current.allSessionsPaused)
    }

    @Test("a write that fails keeps the change in memory and throws")
    func failedWrite() throws {
        let store = SettingsStore(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-settings-test")))
        #expect(throws: StateDirectory.Failure.self) { try store.update { $0.detachedKeep = .oneWeek } }
        #expect(store.current.detachedKeep == .oneWeek)
    }
}

// MARK: - The menu

@MainActor
@Suite("Status menu: Settings… replaces the Capabilities submenu (ofs-ml8.19)")
struct SettingsMenuTests {
    @Test("the menu has no submenu, and Settings… with ⌘, sits before Quit, after a separator and the icon row")
    func menuItems() throws {
        let menu = StatusMenu()
        #expect(menu.titles == ["No sessions", "-", "Pause All Sessions", "-", StatusMenuActionRow.itemTitle, "Settings…", "Quit Offstage"])
        #expect(!menu.menu.items.contains { $0.hasSubmenu })
        let settings = try #require(menu.menu.items.first { $0.title == "Settings…" })
        #expect(settings.keyEquivalent == "," && settings.keyEquivalentModifierMask == .command)
        #expect(settings.isEnabled)
        let quit = try #require(menu.menu.items.last)
        #expect(quit.keyEquivalent == "q" && quit.keyEquivalentModifierMask == .command)
    }

    @Test("choosing Settings… runs the shell's handler; session rows still go above it")
    func choosingSettings() throws {
        // The menu sends its action through the application object; creating it shows nothing (as ProcessFootprintTests).
        _ = NSApplication.shared
        let menu = StatusMenu()
        var chosen = 0
        menu.onSettings = { chosen += 1 }
        menu.showSessions([SessionMenuRow(title: "Checkout", subtitle: nil, badge: .idle)])
        let index = try #require(menu.menu.items.firstIndex { $0.title == "Settings…" })
        menu.menu.performActionForItem(at: index)
        #expect(chosen == 1)
        #expect(menu.titles == ["Checkout", "-", "Pause All Sessions", "-", StatusMenuActionRow.itemTitle, "Settings…", "Quit Offstage"])
    }

    @Test("the fallback window's entries are the new menu's: Settings… and Quit as buttons, no pull-down")
    func fallbackMatches() {
        let menu = StatusMenu()
        let controller = FallbackMenuWindowController(menu: menu.menu) {}
        #expect(controller.shownEntries() == StatusMenuEntry.entries(of: menu.menu))
        #expect(controller.actionButtons.map(\.title) == ["Pause All Sessions", "Settings…", "Quit Offstage"])
        #expect(!controller.shownEntries().contains { $0.kind == .submenu })
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }
}

// MARK: - The window and the coordinator

/// A Profiles source that records what the pane asks for; the folder chooser answers with `chosenFolder`.
@MainActor
private final class StandInProfiles {
    var map = SettingsProfiles.Map(rows: [], problems: [])
    var profiles: [SettingsProfiles.Profile] = []
    var saved: [[SettingsProfiles.MapRow]] = []
    var chosenFolder: String?
    var chooserCalls = 0
    var saveError: (any Error)?

    var source: SettingsProfilesSource {
        SettingsProfilesSource(
            map: { self.map },
            saveMap: { rows in
                if let error = self.saveError { throw error }
                self.saved.append(rows)
                self.map.rows = rows
            },
            profiles: { self.profiles },
            validateName: { text in
                let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
                guard (1...64).contains(text.count), text.allSatisfy(allowed.contains), text.first?.isLetter == true || text.first?.isNumber == true
                else { return nil }
                return text.lowercased()
            },
            nameRule: "the rule",
            storeKey: { "name:" + $0 },
            chooseFolder: { _, chosen in
                self.chooserCalls += 1
                chosen(self.chosenFolder)
            })
    }
}

private struct SaveFailed: Error, CustomStringConvertible {
    var description: String { "disk full" }
}

private let sampleCapabilities = [
    CapabilityMenuRow(title: "2 of 3 features usable", mark: .unavailable, detail: "Features built on private WebKit interfaces"),
    CapabilityMenuRow(title: "input.click", mark: .available, detail: "clicks"),
    CapabilityMenuRow(title: "input.hover", mark: .unprobed, detail: "hovers"),
    CapabilityMenuRow(title: "reader.extract (unavailable)", mark: .unavailable, detail: "missing\nreason"),
]

@MainActor
private struct SettingsRig {
    let counters = HostCounters()
    let presenter = StandInPresenter()
    let store: SettingsStore
    let profiles = StandInProfiles()
    let coordinator: PersonWindowCoordinator

    init(capabilities: [CapabilityMenuRow] = sampleCapabilities) throws {
        let state = try settingsScratchState()
        store = SettingsStore(stateDirectory: state)
        let firstRun = FirstRunStore(stateDirectory: state)
        try firstRun.record(.skipped)
        let menu = StatusMenu()
        coordinator = PersonWindowCoordinator(
            counters: counters, presenter: presenter,
            statusMenu: .init(presence: { StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: nil) }, menu: { menu.menu }),
            firstRunStore: firstRun, iconRenderer: nil,
            settings: SettingsWindowSource(store: store, profiles: profiles.source, capabilityRows: { capabilities }))
    }

    func window() -> SettingsWindowController {
        SettingsWindowController(source: SettingsWindowSource(store: store, profiles: profiles.source, capabilityRows: { sampleCapabilities })) {}
    }

    func expectNothingShown() {
        for window in presenter.presented + presenter.broughtForward {
            #expect(!window.isVisible)
            #expect(window.windowNumber <= 0, "the window reached the window server")
        }
    }
}

@MainActor
@Suite("Settings window, with a stand-in presenter (ofs-ml8.19)")
struct SettingsWindowTests {
    @Test("Settings… presents the window once, attributed, in a person span; a second Settings… brings it forward")
    func opensAttributed() throws {
        let rig = try SettingsRig()
        rig.coordinator.showSettings()
        let window = try #require(rig.presenter.presented.first)
        #expect(window === rig.coordinator.settingsWindow)
        #expect(rig.counters.isPersonWindow(window))
        #expect(rig.counters.scopes.isOpen(.humanReveal))
        rig.coordinator.showSettings()
        #expect(rig.presenter.presented.count == 1, "never a second window")
        #expect(rig.presenter.broughtForward.count == 1 && rig.presenter.broughtForward.first === window)
        rig.expectNothingShown()
    }

    @Test("closing it gives activation back and closes the span after the grace")
    func closeYields() throws {
        let rig = try SettingsRig()
        rig.coordinator.showSettings()
        let window = try #require(rig.coordinator.settingsWindow)
        rig.presenter.runScheduled()
        #expect(rig.counters.scopes.isOpen(.humanReveal), "the open window keeps the span")
        window.close()
        #expect(rig.coordinator.settingsWindow == nil)
        #expect(rig.presenter.yields == 1)
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isOpen(.humanReveal))
        rig.coordinator.showSettings()
        #expect(rig.presenter.presented.count == 2, "after closing, Settings… opens a new window")
        rig.expectNothingShown()
    }

    @Test("without a source (no shell wiring) Settings… shows nothing and opens no span")
    func noSource() throws {
        let state = try settingsScratchState()
        let counters = HostCounters()
        let presenter = StandInPresenter()
        let coordinator = PersonWindowCoordinator(
            counters: counters, presenter: presenter, statusMenu: .init(presence: { nil }, menu: { nil }),
            firstRunStore: FirstRunStore(stateDirectory: state), iconRenderer: nil)
        coordinator.showSettings()
        #expect(presenter.presented.isEmpty && !counters.scopes.isAnyOpen)
    }

    @Test("⌘, in a window the coordinator presented opens Settings; other chords and plain keys do nothing")
    func commandComma() throws {
        let rig = try SettingsRig()
        rig.coordinator.showSettings()
        let settings = try #require(rig.coordinator.settingsWindow as? PersonWindow)
        let event = { (characters: String, flags: NSEvent.ModifierFlags) in
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 43))
        }
        #expect(settings.performKeyEquivalent(with: try event(",", .command)))
        #expect(rig.presenter.broughtForward.last === settings, "⌘, in Settings brings it forward")
        #expect(!settings.performKeyEquivalent(with: try event(",", [.command, .shift])))
        #expect(!settings.performKeyEquivalent(with: try event(",", [])))
        #expect(!settings.performKeyEquivalent(with: try event("k", .command)))

        let bare = PersonWindowLayout.makeWindow(title: "bare")
        #expect(!bare.performKeyEquivalent(with: try event(",", .command)), "a window nobody wired leaves ⌘, alone")
        rig.expectNothingShown()
    }

    @Test("a standard Settings window: toolbar of four panes (About last, ofs-ml8.22), title following the pane, minimize and zoom dimmed")
    func standardWindow() throws {
        let rig = try SettingsRig()
        let controller = rig.window()
        let window = controller.window
        #expect(window.styleMask.contains(.titled) && window.styleMask.contains(.closable))
        #expect(!window.styleMask.contains(.miniaturizable) && !window.styleMask.contains(.resizable), "minimize and zoom are dimmed")
        #expect(window.toolbarStyle == .preference)
        #expect(window.toolbar === controller.toolbar)
        let identifiers = controller.toolbarDefaultItemIdentifiers(controller.toolbar)
        #expect(identifiers.map(\.rawValue) == ["general", "profiles", "advanced", "about"])
        #expect(controller.toolbarSelectableItemIdentifiers(controller.toolbar) == identifiers)
        let items = identifiers.compactMap { controller.toolbar(controller.toolbar, itemForItemIdentifier: $0, willBeInsertedIntoToolbar: true) }
        #expect(items.map(\.label) == ["General", "Profiles", "Advanced", "About"])
        #expect(items.allSatisfy { $0.image != nil && $0.action == #selector(SettingsWindowController.paneChosen(_:)) })
        #expect(controller.pane == .general && window.title == "General")
        #expect(controller.toolbar.selectedItemIdentifier?.rawValue == "general")
        for pane in SettingsPane.allCases {
            controller.show(pane)
            #expect(window.title == pane.title)
            #expect(controller.toolbar.selectedItemIdentifier?.rawValue == pane.rawValue)
            let content = try #require(window.contentView)
            content.layoutSubtreeIfNeeded()
            #expect(!content.hasAmbiguousLayout, "\(pane)")
            #expect(window.contentRect(forFrameRect: window.frame).width == SettingsLayout.width, "\(pane)")
        }
        #expect(!window.isVisible && window.windowNumber <= 0)
    }

    @Test("the last pane is stored and restored the next time the window opens")
    func restoresLastPane() throws {
        let rig = try SettingsRig()
        let first = rig.window()
        #expect(first.pane == .general)
        first.show(.advanced)
        #expect(rig.store.current.lastPane == .advanced)
        let second = rig.window()
        #expect(second.pane == .advanced && second.window.title == "Advanced")
        #expect(SettingsStore(stateDirectory: rig.store.stateDirectory).current.lastPane == .advanced, "kept in settings.json")
    }

    @Test("choosing a pane while settings.json cannot be read leaves the file alone")
    func paneChoiceKeepsUnusableFile() throws {
        let rig = try SettingsRig()
        let broken = "{\"version\": 2, \"detachedKeepSeconds\": 3600}"
        try rig.store.stateDirectory.write(Data(broken.utf8), named: SettingsStore.fileName)
        let fresh = SettingsStore(stateDirectory: rig.store.stateDirectory)
        #expect(fresh.problem != nil)
        let controller = SettingsWindowController(
            source: SettingsWindowSource(store: fresh, profiles: rig.profiles.source, capabilityRows: { sampleCapabilities })) {}
        controller.show(.profiles)
        #expect(controller.pane == .profiles)
        #expect(try String(contentsOf: fresh.fileURL, encoding: .utf8) == broken)
        #expect(fresh.problem != nil)
    }

    // MARK: General

    @Test("General: the keep time pop-up offers the five times, shows the stored one, and a choice is stored at once")
    func generalPane() throws {
        let rig = try SettingsRig()
        let pane = rig.window().general
        #expect(pane.keepPopUp.itemTitles == ["1 hour", "8 hours", "24 hours", "3 days", "1 week"])
        #expect(pane.shownKeep == .oneDay, "the default is 24 hours")
        pane.keepPopUp.selectItem(withTitle: "1 week")
        pane.keepChosen(pane.keepPopUp)
        #expect(rig.store.current.detachedKeep == .oneWeek)
        #expect(rig.store.detachedKeepSeconds == 604_800)
        #expect(pane.problem.isHidden)
        #expect(rig.window().general.shownKeep == .oneWeek)
    }

    @Test("General: a keep time that cannot be saved still applies, and the pane says so")
    func generalSaveProblem() throws {
        let store = SettingsStore(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-settings-test")))
        let pane = GeneralSettingsPane(store: store) { _ in }
        pane.keepPopUp.selectItem(withTitle: "1 hour")
        pane.keepChosen(pane.keepPopUp)
        #expect(store.current.detachedKeep == .oneHour)
        #expect(!pane.problem.isHidden && pane.problem.stringValue.contains("applies until Offstage quits"))
    }

    @Test("General: while settings.json can't be used the pane names the problem and says the switchable tools are refused (ofs-dc5)")
    func generalUnusableFile() throws {
        let state = try settingsScratchState()
        try state.write(Data("not json".utf8), named: SettingsStore.fileName)
        let pane = GeneralSettingsPane(store: SettingsStore(stateDirectory: state)) { _ in }
        #expect(!pane.problem.isHidden)
        #expect(pane.problem.stringValue == "settings.json is not a JSON object. Until the file can be read, Offstage uses the "
            + "defaults and refuses the tools you can switch off in Profiles, for every profile. Changing a setting replaces the file.")
        try state.write(Data(#"{"version": 1}"#.utf8), named: SettingsStore.fileName)
        pane.refresh()
        #expect(pane.problem.isHidden, "a file fixed by hand clears it at the next refresh")
    }

    // MARK: Profiles

    @Test("Profiles: the map's folders and profiles, its problems, and the tool switches of every known profile")
    func profilesPaneShows() throws {
        let rig = try SettingsRig()
        rig.profiles.map = SettingsProfiles.Map(
            rows: [.init(folder: "~/clients/acme", profile: "acme"), .init(folder: "relative", profile: "x")],
            problems: ["entry \"relative\": the key is not an absolute path"])
        rig.profiles.profiles = [
            .init(storeKey: "name:acme", name: "acme", detail: "Named in the profile map"),
            .init(storeKey: "folder:/site", name: "site~3f9a2c1d5e6b", detail: "A project folder's own profile"),
        ]
        try rig.store.update { $0.profiles["name:old"] = ProfileToolSettings(name: "old", allowsEvaluate: false) }
        let controller = rig.window()
        controller.show(.profiles)
        let pane = controller.profiles
        #expect(pane.mapTable.numberOfRows == 2)
        let folder = pane.tableView(pane.mapTable, viewFor: pane.mapTable.tableColumns[0], row: 0) as? NSTextField
        let profile = pane.tableView(pane.mapTable, viewFor: pane.mapTable.tableColumns[1], row: 0) as? NSTextField
        #expect(folder?.stringValue == "~/clients/acme" && profile?.stringValue == "acme" && profile?.isEditable == true)
        #expect(pane.problemsLabel.stringValue.contains("not an absolute path"))
        #expect(pane.profiles.map(\.name) == ["acme", "old", "site~3f9a2c1d5e6b"], "stored switches show even with no session")
        #expect(pane.toolsTable.numberOfRows == 3)
        let boxes = (0..<3).compactMap { pane.tableView(pane.toolsTable, viewFor: pane.toolsTable.tableColumns[1], row: $0) as? NSButton }
        #expect(boxes.map(\.state) == [.on, .off, .on], "everything allowed unless switched off")
        #expect(pane.noProfilesLabel.isHidden)
    }

    @Test("Profiles: switching evaluate off and on is stored at once, keyed by the profile's identity")
    func evaluateSwitch() throws {
        let rig = try SettingsRig()
        rig.profiles.profiles = [.init(storeKey: "folder:/a/site", name: "site~1", detail: ""), .init(storeKey: "folder:/b/site", name: "site~1", detail: "")]
        let controller = rig.window()
        let pane = controller.profiles
        let box = try #require(pane.tableView(pane.toolsTable, viewFor: pane.toolsTable.tableColumns[1], row: 0) as? NSButton)
        box.state = .off
        pane.evaluateToggled(box)
        #expect(!rig.store.current.allowsEvaluate(storeKey: pane.profiles[0].storeKey))
        #expect(rig.store.current.allowsEvaluate(storeKey: pane.profiles[1].storeKey), "a profile with the same name keeps its own switch")
        pane.setEvaluate(true, row: 0)
        #expect(rig.store.current.allowsEvaluate(storeKey: pane.profiles[0].storeKey))
    }

    @Test("Profiles: switching evaluate keeps the profile's read-only default (ofs-5uz.32) and saved-logins setting (ofs-5mq.3)")
    func evaluateSwitchKeepsReadOnly() throws {
        let rig = try SettingsRig()
        rig.profiles.profiles = [.init(storeKey: "name:work", name: "work", detail: "")]
        try rig.store.update { $0.profiles["name:work"] = ProfileToolSettings(name: "work", startsReadOnly: true, keepsSavedLogins: false) }
        let controller = rig.window()
        controller.profiles.setEvaluate(false, row: 0)
        #expect(!rig.store.current.allowsEvaluate(storeKey: "name:work"))
        #expect(rig.store.current.startsReadOnly(storeKey: "name:work"))
        #expect(!rig.store.current.keepsSavedLogins(storeKey: "name:work"))
    }

    @Test("Profiles: + adds the chosen folder with a profile named after it; a folder already listed is selected instead")
    func addFolder() throws {
        let rig = try SettingsRig()
        rig.profiles.map = SettingsProfiles.Map(rows: [.init(folder: "/work/acme", profile: "acme")], problems: [])
        let controller = rig.window()
        let pane = controller.profiles
        rig.profiles.chosenFolder = "/Volumes/Work/My Site!"
        pane.addFolder()
        #expect(rig.profiles.chooserCalls == 1)
        #expect(rig.profiles.saved.last == [.init(folder: "/work/acme", profile: "acme"), .init(folder: "/Volumes/Work/My Site!", profile: "my-site-")])
        #expect(pane.mapTable.selectedRow == 1)
        rig.profiles.chosenFolder = "/work/acme"
        pane.addFolder()
        #expect(rig.profiles.saved.count == 1, "nothing written for a folder already listed")
        #expect(pane.mapTable.selectedRow == 0)
        rig.profiles.chosenFolder = nil
        pane.addFolder()
        #expect(rig.profiles.saved.count == 1, "a canceled chooser changes nothing")
        #expect(ProfilesSettingsPane.suggestedName(forFolder: "/x/.hidden") == "hidden")
        #expect(ProfilesSettingsPane.suggestedName(forFolder: "/x/---") == "profile")
    }

    @Test("Profiles: − removes the selected folder; renaming keeps the name rule and shows it when broken")
    func removeAndRename() throws {
        let rig = try SettingsRig()
        rig.profiles.map = SettingsProfiles.Map(rows: [.init(folder: "/a", profile: "one"), .init(folder: "/b", profile: nil)], problems: [])
        let controller = rig.window()
        let pane = controller.profiles
        pane.rename(row: 1, to: "Work")
        #expect(rig.profiles.saved.last == [.init(folder: "/a", profile: "one"), .init(folder: "/b", profile: "work")])
        pane.rename(row: 0, to: "not valid!")
        #expect(rig.profiles.saved.count == 1, "a broken name is not written")
        #expect(!pane.problem.isHidden && pane.problem.stringValue.contains("the rule"))
        pane.mapTable.selectRowIndexes([0], byExtendingSelection: false)
        pane.removeSelectedFolder()
        #expect(rig.profiles.saved.last == [.init(folder: "/b", profile: "work")])
        #expect(pane.problem.isHidden)
    }

    @Test("Profiles: a map the file cannot hold is locked: no editing, the reason shown; a failed save says so")
    func lockedAndFailing() throws {
        let rig = try SettingsRig()
        rig.profiles.map = SettingsProfiles.Map(rows: [], problems: [], lockedReason: "profiles.json can't be used: bad")
        let controller = rig.window()
        let pane = controller.profiles
        #expect(!pane.mapTable.isEnabled)
        #expect(!pane.addRemove.isEnabled(forSegment: 0) && !pane.addRemove.isEnabled(forSegment: 1))
        #expect(pane.problemsLabel.stringValue.contains("can't be used: bad"))
        rig.profiles.chosenFolder = "/x"
        pane.addFolder()
        #expect(rig.profiles.chooserCalls == 0 && rig.profiles.saved.isEmpty)

        rig.profiles.map = SettingsProfiles.Map(rows: [], problems: [])
        rig.profiles.saveError = SaveFailed()
        pane.refresh()
        #expect(pane.addRemove.isEnabled(forSegment: 0))
        #expect(pane.problemsLabel.stringValue == ProfilesSettingsPane.noProblems)
        #expect(!pane.noProfilesLabel.isHidden, "no profile known yet")
        pane.add(folder: "/x")
        #expect(pane.problem.stringValue.contains("disk full"))
    }

    // MARK: Advanced

    @Test("Advanced: what the Capabilities submenu showed: the usable count, then each feature with its state in words")
    func advancedPane() throws {
        let rig = try SettingsRig()
        let controller = rig.window()
        controller.show(.advanced)
        let pane = controller.advanced
        #expect(pane.heading.stringValue == "2 of 3 features usable")
        #expect(pane.featureRows == Array(sampleCapabilities.dropFirst()))
        let group = try #require(pane.featureGroup)
        #expect(group.rows.count == 3 && group.title == nil)
        #expect(group.rows.compactMap(\.title) == ["input.click", "input.hover", "reader.extract (unavailable)"])
        let states = group.rows.map { $0.control.accessibilityLabel() }
        #expect(states == ["Available", "Not checked", "Unavailable"])
        #expect(group.rows.allSatisfy { $0.noteLabel == nil }, "no gray line: the summary is the tooltip")
        #expect(group.rows[2].titleLabel?.toolTip == "missing\nreason", "the reasons are in the tooltip, as in the submenu")
        #expect(group.rows[2].control.toolTip == "missing\nreason")
        #expect(group.helpButtons.count == 1 && group.rows[2].help != nil, "only the unavailable feature has help")
        group.rows[2].help?.presentHelp = { _, _ in }
        group.rows[2].help?.showHelp(nil)
        #expect(group.rows[2].help?.helpController?.texts == ["reader.extract (unavailable)", "missing", "reason"])
    }

    @Test("Advanced: before the launch checks finish it says they are running")
    func advancedChecking() throws {
        let pane = AdvancedSettingsPane(rows: { [] })
        #expect(pane.heading.stringValue == AdvancedSettingsPane.checking)
        #expect(pane.featureGroup == nil && pane.listScroll.isHidden)
    }

    @Test("the shell's settings live in its own state folder")
    func shellSettings() throws {
        let state = try settingsScratchState()
        let shell = HostShell(stateDirectory: state, version: "test")
        #expect(shell.settings.fileURL == state.root.appending(path: "settings.json"))
        #expect(shell.settings.detachedKeepSeconds == 86_400)
    }
}

// MARK: - First run

@MainActor
@Suite("First run: no menu-bar text, the restore steps behind the help button (ofs-ml8.18, 2026-12-28)")
struct FirstRunHelpTests {
    @Test("the window no longer says Offstage works from the menu bar, and shows the restore steps only in help")
    func noMenuBarText() throws {
        let controller = FirstRunWindowController(renderer: nil) { _ in }
        let shown = texts(in: try #require(controller.window.contentView)).joined(separator: "\n")
        #expect(!shown.localizedCaseInsensitiveContains("works from the menu bar"))
        #expect(!shown.contains("Dock icon"))
        #expect(!shown.contains(FirstRunWindowController.restoreHeading))
        #expect(!shown.contains(MenuBarIconHelp.restoreSteps))
        #expect(shown.contains(FirstRunWindowController.statesHeading))
    }

    @Test("the help button is the standard round one, and it reveals the restore steps in a popover anchored to it")
    func helpButton() throws {
        let controller = FirstRunWindowController(renderer: nil) { _ in }
        var presented: [(NSPopover, NSButton)] = []
        controller.presentHelp = { presented.append(($0, $1)) }
        #expect(controller.helpButton.bezelStyle == .helpButton)
        #expect(controller.helpButton.accessibilityLabel() == FirstRunWindowController.restoreHeading)
        #expect(controller.helpButton.target === controller)
        #expect(controller.helpButton.isDescendant(of: try #require(controller.window.contentView)))
        #expect(controller.helpTexts.isEmpty, "nothing is built before the person asks")
        #expect(controller.helpButton.action == #selector(FirstRunWindowController.showHelp(_:)))
        controller.showHelp(controller.helpButton)
        #expect(presented.count == 1 && presented.first?.1 === controller.helpButton)
        #expect(controller.helpTexts == [FirstRunWindowController.restoreHeading, FirstRunWindowController.restore])
        #expect(FirstRunWindowController.restore.contains("System Settings"))
        #expect(presented.first?.0.isShown == false, "the stand-in showed nothing")
        controller.showHelp(nil)
        #expect(presented.count == 2 && presented[1].0 === presented[0].0, "the same popover each time")
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }
}
