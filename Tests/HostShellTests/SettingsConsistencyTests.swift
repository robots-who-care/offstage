import AppKit
import Foundation
import Testing

@testable import HostShell

// The Profiles and Advanced panes in the same grouped rows as General, and the labels VoiceOver reads on every Settings
// control (ofs-d27, ofs-8n9). Nothing is shown: panes and windows are built and never ordered in.

private func consistencyScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-settings-consistency-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

@MainActor
private func standInProfiles() -> SettingsProfilesSource {
    SettingsProfilesSource(
        map: { SettingsProfiles.Map(rows: [.init(folder: "~/Projects/site", profile: "site")], problems: []) },
        saveMap: { _ in },
        profiles: { [.init(storeKey: "name:site", name: "site", detail: "Named in the profile map")] },
        validateName: { $0 }, nameRule: "the rule", storeKey: { "name:" + $0 }, chooseFolder: { _, chosen in chosen(nil) })
}

@MainActor
private func standInPasswords() -> SettingsPasswordsSource {
    SettingsPasswordsSource(
        accounts: { SettingsPasswords.Accounts(rows: [.init(account: "acct-one", label: "personal", fileIndex: 0)]) },
        saveAccounts: { _ in }, state: { _ in SettingsPasswords.State(kind: .needsApproval, detail: "no approval yet") },
        check: { _ in .listed(items: 0) }, accountProblem: { _ in nil }, labelProblem: { _ in nil })
}

private let consistencyCapabilities = [
    CapabilityMenuRow(title: "2 of 3 features usable", mark: .unavailable, detail: "Features built on private WebKit interfaces"),
    CapabilityMenuRow(title: "input.click", mark: .available, detail: "clicks"),
    CapabilityMenuRow(title: "input.hover", mark: .unprobed, detail: "hovers"),
    CapabilityMenuRow(title: "reader.extract (unavailable)", mark: .unavailable, detail: "missing\nreason"),
]

/// Every text field in `view` that is shown, depth first.
@MainActor
private func shownFields(in view: NSView) -> [NSTextField] {
    guard !view.isHidden else { return [] }
    return ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(shownFields(in:))
}

@MainActor
@Suite("Settings: the Profiles and Advanced panes in grouped rows (ofs-d27)")
struct SettingsPaneGroupTests {
    private func profilesPane() throws -> ProfilesSettingsPane {
        ProfilesSettingsPane(store: SettingsStore(stateDirectory: try consistencyScratchState()), source: standInProfiles()) { _ in }
    }

    @Test("Profiles: a Folders group holds the map table, + and − and the notice; a Tools group holds the switches table")
    func profilesGroups() throws {
        let pane = try profilesPane()
        #expect(pane.foldersGroup.title == "Folders" && pane.toolsGroup.title == "Tools")
        #expect(pane.foldersGroup.rows.count == 1 && pane.toolsGroup.rows.count == 1)
        #expect(pane.mapTable.isDescendant(of: pane.foldersGroup.box) && pane.addRemove.isDescendant(of: pane.foldersGroup.box))
        #expect(pane.notice.isDescendant(of: pane.foldersGroup.box) && pane.problemsLabel.isDescendant(of: pane.foldersGroup.box))
        #expect(pane.toolsTable.isDescendant(of: pane.toolsGroup.box) && pane.noProfilesLabel.isDescendant(of: pane.toolsGroup.box))
        #expect(!pane.toolsTable.isDescendant(of: pane.foldersGroup.box))
        #expect(pane.foldersGroup.rows[0].noteLabel?.stringValue == ProfilesSettingsPane.foldersNote)
        #expect(pane.toolsGroup.rows[0].noteLabel?.stringValue == ProfilesSettingsPane.toolsNote)
        // The Moved Folders holder sits above, hidden while no offer of a moved folder's saved logins waits (ofs-507).
        #expect(pane.offersContainer.isHidden && pane.view.subviews.first { !$0.isHidden } === pane.foldersGroup.view)
    }

    @Test("Profiles: each group's gray line sits directly under its table and buttons; the notice and problems follow it")
    func profilesNoteOrder() throws {
        let pane = try profilesPane()
        let folders = pane.foldersGroup.rows[0]
        let foldersNote = try #require(folders.noteLabel)
        // The row: the table with + and − under it, then the note, then the lines that change with the map.
        let content = try #require(folders.control as? NSStackView)
        #expect(content.arrangedSubviews.count == 2 && pane.mapTable.isDescendant(of: content.arrangedSubviews[0]))
        #expect(content.arrangedSubviews[1] === pane.addRemove)
        #expect(folders.view.arrangedSubviews.map(ObjectIdentifier.init)
            == [content, foldersNote, pane.notice, pane.problemsLabel].map(ObjectIdentifier.init))
        let tools = pane.toolsGroup.rows[0]
        let toolsNote = try #require(tools.noteLabel)
        #expect(pane.toolsTable.isDescendant(of: tools.control))
        #expect(tools.view.arrangedSubviews.map(ObjectIdentifier.init)
            == [tools.control, toolsNote, pane.noProfilesLabel].map(ObjectIdentifier.init))
        // Laid out, the note is right under + and −, above the problems line.
        let host = NSView(frame: NSRect(origin: .zero, size: pane.view.fittingSize))
        host.addSubview(pane.view)
        host.layoutSubtreeIfNeeded()
        let strip = pane.addRemove.convert(pane.addRemove.bounds, to: host)
        let note = foldersNote.convert(foldersNote.bounds, to: host)
        let problems = pane.problemsLabel.convert(pane.problemsLabel.bounds, to: host)
        #expect(!pane.problemsLabel.isHidden && pane.problemsLabel.stringValue == ProfilesSettingsPane.noProblems)
        #expect(note.maxY <= strip.minY + 0.5 && problems.maxY <= note.minY + 0.5, "strip \(strip), note \(note), problems \(problems)")
    }

    @Test("Profiles: each group's gray line is short and the longer guidance sits behind a help button")
    func profilesHelp() throws {
        let pane = try profilesPane()
        for group in [pane.foldersGroup, pane.toolsGroup] {
            let note = try #require(group.rows[0].noteLabel?.stringValue)
            #expect(note.count < 70 && !note.contains(". "), "one short sentence: \(note)")
            let help = try #require(group.help)
            #expect(help.bezelStyle == .helpButton && help.cell?.accessibilityLabel() == help.accessibilityLabel())
            help.presentHelp = { _, _ in }
            help.showHelp(nil)
            #expect(help.helpController?.texts.count ?? 0 >= 2)
        }
        let folders = try #require(pane.foldersGroup.help?.helpController?.texts.joined(separator: " "))
        #expect(folders.contains("--profile") && folders.contains("drag folders from the Finder"))
        // The old three-sentence block is nowhere in the pane.
        for field in shownFields(in: pane.view) { #expect(!field.stringValue.contains("--profile"), "\(field.stringValue)") }
        pane.closeHelp()
    }

    @Test("Profiles: the groups are the content width and the pane lays out unambiguously in the window, never shown")
    func profilesLayout() throws {
        let controller = SettingsWindowController(source: SettingsWindowSource(
            store: SettingsStore(stateDirectory: try consistencyScratchState()), profiles: standInProfiles(), passwords: nil,
            capabilityRows: { consistencyCapabilities })) {}
        controller.show(.profiles, remember: false)
        let content = try #require(controller.window.contentView)
        content.layoutSubtreeIfNeeded()
        #expect(!content.hasAmbiguousLayout)
        for group in [controller.profiles.foldersGroup, controller.profiles.toolsGroup] {
            #expect(abs(group.box.frame.width - SettingsLayout.contentWidth) < 0.5)
        }
        controller.show(.advanced, remember: false)
        let advanced = try #require(controller.window.contentView)
        advanced.layoutSubtreeIfNeeded()
        #expect(!advanced.hasAmbiguousLayout)
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }

    @Test("Advanced: one row per feature, name on the left and state on the right, no gray lines; long lists scroll")
    func advancedRows() throws {
        let pane = AdvancedSettingsPane(rows: { consistencyCapabilities })
        let group = try #require(pane.featureGroup)
        #expect(group.rows.count == 3 && group.separators.count == 2)
        #expect(pane.heading.stringValue == "2 of 3 features usable" && !pane.headingNote.isHidden)
        let host = NSView(frame: NSRect(origin: .zero, size: pane.view.fittingSize))
        host.addSubview(pane.view)
        host.layoutSubtreeIfNeeded()
        for row in group.rows {
            let title = try #require(row.titleLabel)
            #expect(title.frame.minX < row.control.convert(row.control.bounds, to: row.view).minX)
        }
        // Many features: the list keeps its height and scrolls.
        let many = (0..<30).map { CapabilityMenuRow(title: "feature.\($0)", mark: .available, detail: "d") }
        let long = AdvancedSettingsPane(rows: { [consistencyCapabilities[0]] + many })
        #expect(long.listScroll.frame.height == 0 || long.listHeightForTest == AdvancedSettingsPane.listHeight)
    }

    @Test("Advanced: the list is rebuilt only when the features change")
    func advancedRefresh() throws {
        nonisolated(unsafe) var rows = consistencyCapabilities
        let pane = AdvancedSettingsPane(rows: { rows })
        let first = try #require(pane.featureGroup)
        pane.refresh()
        #expect(pane.featureGroup === first, "same features: same group")
        rows[2] = CapabilityMenuRow(title: "input.hover", mark: .available, detail: "hovers")
        pane.refresh()
        #expect(pane.featureGroup !== first && pane.featureGroup?.rows[1].control.accessibilityLabel() == "Available")
        rows = []
        pane.refresh()
        #expect(pane.featureGroup == nil && pane.listScroll.isHidden && pane.heading.stringValue == AdvancedSettingsPane.checking)
    }
}

@MainActor
@Suite("Settings: every control's label is on the element VoiceOver reads (ofs-8n9)")
struct SettingsAccessibilityTests {
    private func controller() throws -> SettingsWindowController {
        SettingsWindowController(source: SettingsWindowSource(
            store: SettingsStore(stateDirectory: try consistencyScratchState()), profiles: standInProfiles(),
            passwords: standInPasswords(), capabilityRows: { consistencyCapabilities })) {}
    }

    /// The controls of every pane, including the cells the tables make.
    private func allControls(_ controller: SettingsWindowController) -> [NSControl] {
        var found: [NSControl] = []
        for pane in [SettingsPane.general, .profiles, .advanced, .about] {
            controller.show(pane, remember: false)
            found += SettingsAccessibility.controls(in: controller.window.contentView ?? NSView())
        }
        let profiles = controller.profiles
        for column in profiles.toolsTable.tableColumns {
            for row in 0..<profiles.toolsTable.numberOfRows {
                if let view = profiles.tableView(profiles.toolsTable, viewFor: column, row: row) {
                    found += SettingsAccessibility.controls(in: view)
                }
            }
        }
        return found
    }

    @Test("every button, pop-up and segmented control has its label on its cell, equal to the view's, not just on the view")
    func labelsOnCells() throws {
        let controller = try controller()
        let controls = allControls(controller)
        #expect(controls.count >= 10, "the walk found the controls: \(controls.count)")
        #expect(controls.contains { $0 is NSPopUpButton } && controls.contains { $0 is NSSegmentedControl })
        #expect(controls.contains { ($0 as? NSButton)?.bezelStyle == .helpButton })
        #expect(controls.contains { ($0 as? NSButton)?.bezelStyle == .disclosure })
        #expect(controls.contains { ($0 as? NSButton)?.allowsMixedState == false && ($0 as? NSButton)?.title.isEmpty == true })
        for control in controls {
            let cellLabel = try #require(control.cell?.accessibilityLabel(), "\(type(of: control)) \(control.toolTip ?? control.accessibilityLabel() ?? "?")")
            #expect(!cellLabel.isEmpty)
            #expect(cellLabel == control.accessibilityLabel(), "the view and the cell agree: \(cellLabel)")
            #expect(SettingsAccessibility.read(control) == cellLabel)
        }
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }

    @Test("the keep-time pop-up, both + and − controls, Check and the evaluate boxes are labeled on their cells")
    func namedControls() throws {
        let controller = try controller()
        #expect(controller.general.keepPopUp.cell?.accessibilityLabel() == GeneralSettingsPane.keepAccessibilityLabel)
        #expect(controller.general.keepPopUp.cell?.accessibilityHelp() == GeneralSettingsPane.keepNote)
        #expect(controller.profiles.addRemove.cell?.accessibilityLabel() == "Add or remove a folder")
        let passwords = controller.general.passwords
        #expect(passwords.addRemove.cell?.accessibilityLabel() == "Add or remove a 1Password account")
        #expect(passwords.checkButton.cell?.accessibilityLabel() == passwords.checkButton.accessibilityLabel())
        #expect(passwords.checkButton.cell?.accessibilityLabel()?.hasPrefix("Check account") == true)
        let profiles = controller.profiles
        let box = try #require(profiles.tableView(profiles.toolsTable, viewFor: profiles.toolsTable.tableColumns[1], row: 0) as? NSButton)
        #expect(box.cell?.accessibilityLabel() == "Allow evaluate for profile site")
    }

    @Test("a control with no source (nothing to check) still has a label on its cell")
    func unsourced() throws {
        let general = GeneralSettingsPane(store: SettingsStore(stateDirectory: try consistencyScratchState()), passwords: nil) { _ in }
        #expect(general.passwords.checkButton.cell?.accessibilityLabel() == "Check the selected account")
        #expect(general.passwords.addRemove.cell?.accessibilityLabel() == "Add or remove a 1Password account")
    }
}
