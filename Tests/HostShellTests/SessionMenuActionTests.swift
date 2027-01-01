import AppKit
import Foundation
import Testing

@testable import HostShell

/// The items under a session's row for End Session and the profile's saved logins (ofs-ml8.9), and the status menu's last
/// items while VoiceOver runs (ofs-t1w). Built in memory; no menu is opened and no window is shown.
@MainActor
@Suite("Status menu: End Session, the profile's saved logins and VoiceOver (ofs-ml8.9, ofs-t1w)")
struct SessionMenuActionTests {
    private func row(
        _ id: String? = "claude-a", logins: SessionProfileLogins? = SessionProfileLogins(storeKey: "name:work", name: "work")
    ) -> SessionMenuRow {
        SessionMenuRow(title: "Checkout", subtitle: nil, badge: .idle, claudeSessionID: id, canReveal: true, profileLogins: logins)
    }

    private func send(_ item: NSMenuItem) throws {
        _ = NSApp.sendAction(try #require(item.action), to: item.target, from: item)
    }

    @Test("the facts carry the profile's saved logins to the row, and a row made without them has none")
    func factsReachTheRow() {
        let logins = SessionProfileLogins(storeKey: "name:work", name: "work", keepsSavedLogins: false)
        let facts = SessionMenuFacts(claudeSessionID: "claude-a", projectFolder: "shop", profile: "work", profileLogins: logins)
        #expect(SessionMenuRow(facts).profileLogins == logins)
        #expect(SessionMenuRow(SessionMenuFacts(claudeSessionID: "claude-a", projectFolder: "shop", profile: "work")).profileLogins == nil)
    }

    @Test("without handlers a row has no End Session and no saved-logins item")
    func noHandlersNoItems() {
        _ = NSApplication.shared
        #expect(SessionMenuItems.items(for: [row()], choose: { _ in }).map(\.title) == ["Checkout"])
    }

    @Test("End Session sits indented under the row and sends its Claude session id")
    func endSessionItem() throws {
        _ = NSApplication.shared
        var ended: [String] = []
        let items = SessionMenuItems.items(for: [row("claude-a"), row("claude-b")], endSession: { ended.append($0) })
        #expect(items.map(\.title) == ["Checkout", "End Session", "Checkout", "End Session"])
        let end = items[1]
        #expect(end.indentationLevel == 1 && end.isEnabled && end.state == .off && end.badge == nil)
        #expect(end.toolTip == SessionMenuItems.endSessionToolTip)
        try send(end)
        try send(items[3])
        #expect(ended == ["claude-a", "claude-b"])
    }

    @Test("a row made without a Claude session id gets neither item")
    func anonymousRow() {
        _ = NSApplication.shared
        let items = SessionMenuItems.items(
            for: [row(nil)], setProfileKeepsSavedLogins: { _, _ in }, endSession: { _ in })
        #expect(items.map(\.title) == ["Checkout"])
    }

    @Test("the saved-logins item is unchecked while the profile keeps its logins, and choosing it asks to keep none")
    func savedLoginsOn() throws {
        _ = NSApplication.shared
        var asked: [(String, Bool)] = []
        let items = SessionMenuItems.items(for: [row()], setProfileKeepsSavedLogins: { asked.append(($0.storeKey, $1)) })
        #expect(items.map(\.title) == ["Checkout", "Don't Save Logins for This Profile"])
        let item = items[1]
        #expect(item.state == .off && item.indentationLevel == 1 && item.isEnabled)
        #expect(item.toolTip == "New sessions on the \u{201C}work\u{201D} profile will start signed out and save nothing. This session keeps "
            + "working as it is, and logins already saved aren't deleted.")
        try send(item)
        #expect(asked.map(\.0) == ["name:work"] && asked.map(\.1) == [false])
    }

    @Test("a folder profile's tooltips name its project folder, never the profile id, nor the words browser or profile")
    func savedLoginsFolder() throws {
        _ = NSApplication.shared
        for keeps in [true, false] {
            let logins = SessionProfileLogins(storeKey: "folder:/private/tmp/placeholder/Shop", name: "shop~3f9a2c1d5e6b", folder: "shop",
                                              keepsSavedLogins: keeps)
            let item = SessionMenuItems.items(for: [row(logins: logins)], setProfileKeepsSavedLogins: { _, _ in })[1]
            let tip = try #require(item.toolTip)
            #expect(item.title == "Don't Save Logins for This Folder")
            #expect(tip.hasPrefix("New sessions in the \u{201C}shop\u{201D} project folder "), "\(tip)")
            #expect(tip.hasSuffix("This session keeps working as it is, and logins already saved aren't deleted."), "\(tip)")
            for word in ["3f9a2c1d5e6b", "~", "/private", "browser", "profile"] {
                #expect(!tip.contains(word), "\(word) in \(tip)")
            }
        }
        let off = SessionProfileLogins(storeKey: "folder:/private/tmp/placeholder/Shop", name: "shop~3f9a2c1d5e6b", folder: "shop")
        #expect(SessionMenuItems.savedLoginsToolTip(off, isOn: false) == "New sessions in the \u{201C}shop\u{201D} project folder will start "
            + "signed out and save nothing. This session keeps working as it is, and logins already saved aren't deleted.")
    }

    @Test("the item is checked while the profile keeps none, and choosing it asks to keep them again")
    func savedLoginsOff() throws {
        _ = NSApplication.shared
        var asked: [Bool] = []
        let off = SessionProfileLogins(storeKey: "name:work", name: "work", keepsSavedLogins: false)
        let items = SessionMenuItems.items(for: [row(logins: off)], setProfileKeepsSavedLogins: { asked.append($1) })
        let item = items[1]
        #expect(item.state == .on)
        #expect(item.title == "Don't Save Logins for This Profile")
        #expect(item.toolTip?.contains("start signed out and save nothing. Choose this again to let new sessions save logins.") == true)
        #expect(item.toolTip?.hasSuffix("logins already saved aren't deleted.") == true)
        try send(item)
        #expect(asked == [true])
    }

    @Test("the item is dimmed while settings.json cannot be used, and a row with no profile has none")
    func savedLoginsUnavailable() {
        _ = NSApplication.shared
        let locked = SessionProfileLogins(storeKey: "name:work", name: "work", isEditable: false)
        let dimmed = SessionMenuItems.items(for: [row(logins: locked)], setProfileKeepsSavedLogins: { _, _ in })
        #expect(dimmed.map(\.isEnabled) == [true, false])
        #expect(SessionMenuItems.items(for: [row(logins: nil)], setProfileKeepsSavedLogins: { _, _ in }).map(\.title) == ["Checkout"])
    }

    @Test("order under a read-only row: Turn Off Read-Only, the saved-logins item, End Session")
    func order() {
        _ = NSApplication.shared
        let readOnly = SessionMenuRow(
            title: "Checkout", subtitle: nil, badge: .idle, claudeSessionID: "claude-a", isReadOnly: true,
            profileLogins: SessionProfileLogins(storeKey: "name:work", name: "work"))
        let items = SessionMenuItems.items(
            for: [readOnly], turnOffReadOnly: { _ in }, setProfileKeepsSavedLogins: { _, _ in }, endSession: { _ in })
        #expect(items.map(\.title) == ["Checkout", "Turn Off Read-Only", "Don't Save Logins for This Profile", "End Session"])
    }

    @Test("the status menu follows handlers set at any time, and the items come with the rows' own state")
    func statusMenuWiring() throws {
        _ = NSApplication.shared
        let menu = StatusMenu()
        menu.showSessions([row()])
        #expect(menu.sessionTitles == ["Checkout"])
        var ended: [String] = []
        var asked: [Bool] = []
        menu.onEndSession = { ended.append($0) }
        menu.onSetProfileKeepsSavedLogins = { asked.append($1) }
        #expect(menu.sessionTitles == ["Checkout", "Don't Save Logins for This Profile", "End Session"])
        try send(try #require(menu.menu.items.first { $0.title == "End Session" }))
        try send(try #require(menu.menu.items.first { $0.title == "Don't Save Logins for This Profile" }))
        #expect(ended == ["claude-a"] && asked == [false])
        // A detached session can be ended too.
        menu.showSessions([])
        #expect(menu.sessionTitles == ["No sessions"])
    }

    // MARK: VoiceOver (ofs-t1w)

    @Test("with VoiceOver off the icon row shows and Settings… and Quit Offstage are hidden behind it")
    func voiceOverOff() throws {
        let menu = StatusMenu(voiceOver: ManualVoiceOverMonitor(isRunning: false))
        #expect(!menu.showsPlainItems)
        #expect(menu.titles.suffix(3) == [StatusMenuActionRow.itemTitle, "Settings…", "Quit Offstage"])
        #expect(menu.rowItem.view === menu.actionRow && !menu.rowItem.isHidden)
        #expect(menu.menu.items.filter(\.isHidden).map(\.title) == ["Settings…", "Quit Offstage"])
    }

    @Test("with VoiceOver on the row is hidden, the last two items are plain Settings… (⌘,) and Quit Offstage (⌘Q), visible")
    func voiceOverOn() throws {
        let menu = StatusMenu(voiceOver: ManualVoiceOverMonitor(isRunning: true))
        #expect(menu.showsPlainItems)
        let visible = menu.menu.items.filter { !$0.isHidden }.map { $0.isSeparatorItem ? "-" : $0.title }
        #expect(visible == ["No sessions", "-", "Pause Agents", "-", "Settings…", "Quit Offstage"])
        #expect(menu.titles.suffix(2) == ["Settings…", "Quit Offstage"])
        let settings = try #require(menu.menu.items.first { $0.title == "Settings…" })
        let quit = try #require(menu.menu.items.last)
        #expect(settings.keyEquivalent == "," && settings.keyEquivalentModifierMask == .command)
        #expect(quit.title == "Quit Offstage" && quit.keyEquivalent == "q" && quit.keyEquivalentModifierMask == .command)
        #expect(settings.isEnabled && quit.isEnabled && settings.action != nil && quit.action != nil)
        #expect(settings.view == nil && quit.view == nil, "ordinary items, each one VoiceOver stop")
    }

    @Test("the plain items run the same actions as the row's buttons")
    func plainItemsRunTheActions() throws {
        _ = NSApplication.shared
        let monitor = ManualVoiceOverMonitor(isRunning: true)
        let menu = StatusMenu(voiceOver: monitor)
        var settings = 0
        var quits = 0
        menu.onSettings = { settings += 1 }
        menu.onQuit = { quits += 1 }
        try send(try #require(menu.menu.items.first { $0.title == "Settings…" }))
        try send(try #require(menu.menu.items.first { $0.title == "Quit Offstage" }))
        #expect(settings == 1 && quits == 1)
    }

    @Test("the menu follows VoiceOver starting and stopping, and the same state leaves it alone")
    func followsChanges() {
        let monitor = ManualVoiceOverMonitor(isRunning: false)
        let menu = StatusMenu(voiceOver: monitor)
        monitor.set(true)
        #expect(menu.showsPlainItems && menu.rowItem.isHidden && !menu.settingsItem.isHidden && !menu.quitItem.isHidden)
        monitor.set(true)
        #expect(menu.showsPlainItems)
        monitor.set(false)
        #expect(!menu.showsPlainItems && !menu.rowItem.isHidden && menu.settingsItem.isHidden && menu.quitItem.isHidden)
    }

    @Test("the session rows and the pause item are untouched by VoiceOver")
    func sessionsUnaffected() {
        let monitor = ManualVoiceOverMonitor(isRunning: false)
        let menu = StatusMenu(voiceOver: monitor)
        menu.showSessions([row()])
        monitor.set(true)
        #expect(menu.sessionTitles == ["Checkout"])
        #expect(menu.pauseItem.title == "Pause Agents")
    }

    @Test("the system monitor reads NSWorkspace's state")
    func systemMonitor() {
        let monitor = SystemVoiceOverMonitor()
        #expect(monitor.isRunning == NSWorkspace.shared.isVoiceOverEnabled)
    }
}
