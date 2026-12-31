import AppKit
import Foundation
import Testing

@testable import HostShell

/// A private state folder for one test, under the temporary directory: never the person's own.
private func passkeysScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-passkeys-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

/// A passkeys source that keeps its sites in memory and records what the group removes. Sites are made up; nothing here
/// touches the Keychain.
@MainActor
private final class StandInPasskeys {
    var listing = SettingsPasskeys.Listing(rows: [])
    var removed: [SettingsPasskeys.Site] = []
    var removeError: (any Error)?
    var reads = 0

    static let work = SettingsPasskeys.Site(site: "example.com", profile: "work", count: 2, lastUsed: Date(timeIntervalSince1970: 1_800_000_000),
                                            scope: "scope-work")
    static let orphan = SettingsPasskeys.Site(site: "a.test", profile: nil, count: 1, lastUsed: Date(timeIntervalSince1970: 1_790_000_000),
                                              scope: "scope-gone")

    var source: SettingsPasskeysSource {
        SettingsPasskeysSource(
            sites: {
                self.reads += 1
                return self.listing
            },
            remove: { site in
                if let error = self.removeError { throw error }
                self.removed.append(site)
                self.listing.rows.removeAll { $0 == site }
                return site.count
            })
    }
}

private struct Denied: Error, CustomStringConvertible {
    var description: String { "the Keychain refused" }
}

@MainActor
@Suite("Settings: the agent's passkeys in General (ofs-0y0.19)")
struct SettingsPasskeysTests {
    private func group(_ stand: StandInPasskeys, log: @escaping @MainActor (String) -> Void = { _ in }) -> PasskeysSettingsGroup {
        PasskeysSettingsGroup(source: stand.source, log: log)
    }

    @Test("a heading, a help button, a table of site, profile, count and last use, and Remove dimmed until a row is chosen")
    func rows() {
        let stand = StandInPasskeys()
        stand.listing.rows = [StandInPasskeys.orphan, StandInPasskeys.work]
        let group = group(stand)
        #expect(group.group.title == "Agent passkeys")
        #expect(group.group.help === group.help)
        #expect(group.table.tableColumns.map(\.title) == ["Site", "Profile", "Passkeys", "Last used"])
        #expect(group.table.numberOfRows == 2)
        #expect((0..<2).map { group.text(row: $0, column: PasskeysSettingsGroup.Column.site) } == ["a.test", "example.com"])
        #expect((0..<2).map { group.text(row: $0, column: PasskeysSettingsGroup.Column.profile) } == ["No profile", "work"])
        #expect((0..<2).map { group.text(row: $0, column: PasskeysSettingsGroup.Column.count) } == ["1", "2"])
        #expect(!group.text(row: 1, column: PasskeysSettingsGroup.Column.lastUsed).isEmpty)
        #expect(group.noPasskeysLabel.isHidden)
        #expect(!group.removeButton.isEnabled)
        group.table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(group.removeButton.isEnabled)
        #expect(group.removeButton.accessibilityLabel() == "Remove the agent's passkeys for example.com")
        #expect(group.table.accessibilityLabel() == "Agent passkeys")
        #expect(group.help.accessibilityLabel() == "Help for agent passkeys")
    }

    @Test("Remove takes the chosen site's passkeys in its profile, says how many went, and reads the list again")
    func remove() async throws {
        let stand = StandInPasskeys()
        stand.listing.rows = [StandInPasskeys.orphan, StandInPasskeys.work]
        var lines: [String] = []
        let group = group(stand) { lines.append($0) }
        group.table.selectRowIndexes([1], byExtendingSelection: false)
        let readsBefore = stand.reads
        let task = try #require(group.remove(row: 1))
        #expect(!group.removeButton.isEnabled, "dimmed while it runs")
        #expect(group.remove(row: 0) == nil, "one removal at a time")
        await task.value
        #expect(stand.removed == [StandInPasskeys.work])
        #expect(stand.reads > readsBefore)
        #expect(group.rows == [StandInPasskeys.orphan])
        #expect(group.status.stringValue == "Removed 2 passkeys for example.com." && !group.status.isHidden)
        #expect(lines == ["settings: removed 2 agent passkey(s) for one site"], "the log names no site")
    }

    @Test("a removal that fails says why and keeps the row")
    func removeFails() async throws {
        let stand = StandInPasskeys()
        stand.listing.rows = [StandInPasskeys.work]
        stand.removeError = Denied()
        let group = group(stand)
        await group.remove(row: 0)?.value
        #expect(group.rows == [StandInPasskeys.work])
        #expect(group.status.stringValue == "Offstage couldn't remove the passkeys for example.com: the Keychain refused.")
    }

    @Test("no passkeys: the empty note; a store that cannot be read: the reason and no empty note")
    func emptyAndProblem() {
        let stand = StandInPasskeys()
        let empty = group(stand)
        #expect(!empty.noPasskeysLabel.isHidden && empty.noPasskeysLabel.stringValue == PasskeysSettingsGroup.noPasskeys)
        #expect(!empty.removeButton.isEnabled && empty.status.isHidden)

        stand.listing = SettingsPasskeys.Listing(rows: [], problem: "the Keychain is locked")
        empty.refresh()
        #expect(empty.noPasskeysLabel.isHidden)
        #expect(empty.status.stringValue == "Offstage couldn't read its passkeys: the Keychain is locked." && !empty.status.isHidden)
        stand.listing = SettingsPasskeys.Listing(rows: [StandInPasskeys.work])
        empty.refresh()
        #expect(empty.status.isHidden && empty.rows.count == 1)
    }

    @Test("a refresh keeps the chosen site chosen when it is still listed")
    func refreshKeepsSelection() {
        let stand = StandInPasskeys()
        stand.listing.rows = [StandInPasskeys.orphan, StandInPasskeys.work]
        let group = group(stand)
        group.table.selectRowIndexes([1], byExtendingSelection: false)
        stand.listing.rows = [StandInPasskeys.work]
        group.refresh()
        #expect(group.table.selectedRow == 0 && group.removeButton.isEnabled)
    }

    @Test("without the app's source the group says passkeys are not available and offers nothing")
    func noSource() {
        let group = PasskeysSettingsGroup(source: nil) { _ in }
        #expect(group.status.stringValue == PasskeysSettingsGroup.unavailableText && !group.status.isHidden)
        #expect(group.tableScroll.superview?.isHidden == true && group.removeButton.superview?.isHidden == true)
        #expect(group.remove(row: 0) == nil)
    }

    @Test("the help popover says who is asked, where the keys live, and what Remove leaves at the site")
    func help() {
        let group = group(StandInPasskeys())
        group.help.presentHelp = { _, _ in }
        group.help.showHelp(group.help)
        let texts = group.help.helpController?.texts ?? []
        #expect(texts == [PasskeysSettingsGroup.helpHeading] + PasskeysSettingsGroup.helpParagraphs)
        let joined = texts.joined(separator: " ")
        for words in ["asks you first", "login keychain", "Secure Enclave", "never sees the key", "Allow for This Session", "Remove deletes"] {
            #expect(joined.contains(words), "\(words)")
        }
        group.help.closeHelp()
    }

    @Test("in the window: General holds the group below 1Password, the layout is unambiguous at the content width, nothing on screen")
    func inTheWindow() throws {
        let stand = StandInPasskeys()
        stand.listing.rows = [StandInPasskeys.work]
        let store = SettingsStore(stateDirectory: try passkeysScratchState())
        let controller = SettingsWindowController(
            source: SettingsWindowSource(store: store, profiles: nil, passkeys: stand.source, capabilityRows: { [] })) {}
        controller.show(.general, remember: false)
        let window = controller.window
        let pane = controller.general
        #expect(pane.passkeys.rows == [StandInPasskeys.work])
        #expect(pane.passkeys.view.isDescendant(of: pane.view))
        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()
        #expect(!content.hasAmbiguousLayout)
        #expect(abs(pane.passkeys.group.box.frame.width - SettingsLayout.contentWidth) < 0.5)
        let reads = stand.reads
        pane.refresh()
        #expect(stand.reads == reads + 1, "showing the pane again reads the passkeys again")
        #expect(!window.isVisible && window.windowNumber <= 0)
    }
}
