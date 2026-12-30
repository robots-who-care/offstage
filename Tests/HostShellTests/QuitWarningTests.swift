import AppKit
import Foundation
import Testing

@testable import HostShell

/// ofs-aua: the person's Quit warns first while Claude Code sessions are connected. Everything here runs with the stand-in
/// presenter (`StandInPresenter`): the alert is built, never ordered in, and nothing activates; the quit itself is a
/// counter, so nothing terminates.

private func quitScratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-quit-warning-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

private func attached(_ folder: String, id: String = UUID().uuidString, name: String? = nil) -> QuitWarningSession {
    QuitWarningSession(claudeSessionID: id, sessionName: name, projectFolder: folder)
}

private func detached(_ folder: String, id: String = UUID().uuidString) -> QuitWarningSession {
    QuitWarningSession(claudeSessionID: id, projectFolder: folder, isDetached: true)
}

private func commandKey(_ key: String) throws -> NSEvent {
    try #require(NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
        characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 12))
}

// MARK: - The decision

@Suite("Quit warning: the decision (ofs-aua)")
struct QuitWarningDecisionTests {
    @Test("the person's Quit with a connected session warns, naming it; idle and driving count alike")
    func connectedWarns() {
        let decision = QuitWarningDecision.decide(asker: .person, sessions: [attached("offstage")], isEnabled: true)
        #expect(decision == .warn(QuitWarning(sessionLabels: ["offstage"])))
    }

    @Test("no session at all: quit at once")
    func noneQuits() {
        #expect(QuitWarningDecision.decide(asker: .person, sessions: [], isEnabled: true) == .quitNow(.noConnectedSession))
    }

    @Test("detached sessions only: quit at once; with an attached one, only the attached are counted and named")
    func detachedDoNotCount() {
        let onlyDetached = [detached("docs"), detached("shop")]
        #expect(QuitWarningDecision.decide(asker: .person, sessions: onlyDetached, isEnabled: true) == .quitNow(.noConnectedSession))
        let mixed = [detached("docs"), attached("offstage"), detached("shop")]
        guard case .warn(let warning) = QuitWarningDecision.decide(asker: .person, sessions: mixed, isEnabled: true) else {
            Issue.record("an attached session must warn")
            return
        }
        #expect(warning.sessionCount == 1 && warning.sessionLabels == ["offstage"])
    }

    @Test("every asker that is not the person quits at once, whatever the sessions and the setting",
          arguments: QuitAsker.allCases.filter { $0 != .person })
    func nonPersonNeverWarns(_ asker: QuitAsker) {
        for isEnabled in [true, false] {
            for sessions in [[], [attached("offstage")], [attached("a"), attached("b"), detached("c")]] {
                #expect(QuitWarningDecision.decide(asker: asker, sessions: sessions, isEnabled: isEnabled) == .quitNow(.notThePerson),
                        "\(asker) with \(sessions.count) sessions, warning \(isEnabled)")
            }
        }
    }

    @Test("the askers are the person, the system, SIGTERM, the dev hook and another process's quit event")
    func askers() {
        #expect(QuitAsker.allCases == [.person, .system, .signal, .devHook, .otherProcess])
    }

    @Test("turned off: the person's Quit quits at once even with sessions connected")
    func turnedOff() {
        #expect(QuitWarningDecision.decide(asker: .person, sessions: [attached("offstage")], isEnabled: false) == .quitNow(.turnedOff))
    }
}

// MARK: - The words

@Suite("Quit warning: the alert's words (ofs-aua)")
struct QuitWarningTextTests {
    @Test("one session: the message counts it, the text names it and says what quitting does, in the singular")
    func oneSession() {
        let warning = QuitWarning(sessions: [attached("offstage")])
        #expect(warning.messageText == "1 session is using Offstage. Quit anyway?")
        #expect(warning.informativeText == "offstage\n\n"
            + "Quitting closes its pages and stops any call it is making; Offstage starts again on its agent's next browser call.")
    }

    @Test("several sessions: plural, one per line, the session's name before its folder")
    func severalSessions() {
        let warning = QuitWarning(sessions: [attached("shop", name: "Checkout bug"), attached("docs"), attached("offstage")])
        #expect(warning.messageText == "3 sessions are using Offstage. Quit anyway?")
        #expect(warning.informativeText == "Checkout bug\ndocs\noffstage\n\n"
            + "Quitting closes their pages and stops any calls they are making; Offstage starts again on an agent's next browser call.")
    }

    @Test("five sessions are all named; past five, four are named and the last line says how many more")
    func truncation() {
        let five = QuitWarning(sessionLabels: ["a", "b", "c", "d", "e"])
        #expect(five.listedLines == ["a", "b", "c", "d", "e"])
        let six = QuitWarning(sessionLabels: ["a", "b", "c", "d", "e", "f"])
        #expect(six.listedLines == ["a", "b", "c", "d", "and 2 more"])
        #expect(six.messageText == "6 sessions are using Offstage. Quit anyway?")
        let twelve = QuitWarning(sessionLabels: (1...12).map { "s\($0)" })
        #expect(twelve.listedLines == ["s1", "s2", "s3", "s4", "and 8 more"])
        #expect(twelve.informativeText.hasPrefix("s1\ns2\ns3\ns4\nand 8 more\n\nQuitting closes their pages"))
        #expect(QuitWarning.listLimit == 5)
    }

    @Test("two unnamed sessions of one folder add their short session ids; a named one and a unique folder do not")
    func duplicateFolders() {
        let labels = QuitWarning(sessions: [
            attached("offstage", id: "aaaaaa111"), attached("offstage", id: "bbbbbb222"), attached("docs", id: "cccccc333"),
            attached("shop", id: "dddddd444", name: "offstage"),
        ]).sessionLabels
        #expect(labels == ["offstage · aaaaaa", "offstage · bbbbbb", "docs", "offstage"])
    }

    @Test("a line break in a name or folder becomes a space; an empty folder falls back to the short id")
    func oneLinePerSession() {
        let labels = QuitWarning(sessions: [
            attached("two\nlines", id: "aaaaaa"), attached("x", id: "bbbbbb", name: "a\r\nname"), attached("", id: "cccccc999"),
        ]).sessionLabels
        #expect(labels == ["two lines", "a name", "cccccc"])
    }

    @Test("the session facts the menu has become the warning's sessions")
    func fromMenuFacts() {
        let facts = SessionMenuFacts(claudeSessionID: "abcdef123", sessionName: "Named", projectFolder: "shop", profile: "work",
                                     isDetached: true)
        #expect(QuitWarningSession(facts) == QuitWarningSession(claudeSessionID: "abcdef123", sessionName: "Named",
                                                                projectFolder: "shop", isDetached: true))
    }
}

// MARK: - The alert

@MainActor
@Suite("Quit warning: the alert itself, never shown (ofs-aua)")
struct QuitWarningAlertTests {
    @Test("a standard warning alert: the message, the list, Quit (Return) then Cancel (Escape), and Don't ask again")
    func alertContents() throws {
        let warning = QuitWarning(sessionLabels: ["offstage", "docs"])
        let controller = QuitWarningAlertController(warning: warning) { _ in }
        let alert = controller.alert
        #expect(alert.alertStyle == .warning)
        #expect(alert.messageText == warning.messageText)
        #expect(alert.informativeText == warning.informativeText)
        #expect(controller.buttons.map(\.title) == ["Quit", "Cancel"])
        #expect(controller.buttons.map(\.keyEquivalent) == ["\r", "\u{1b}"], "Quit is the default button; Cancel answers Escape")
        #expect(alert.showsSuppressionButton)
        let suppression = try #require(controller.suppressionButton)
        #expect(suppression.title == "Don't ask again" && suppression.state == .off)
        #expect(controller.buttons.allSatisfy { $0.target === controller }, "the buttons answer through the controller, not a modal loop")
        #expect(controller.window.accessibilitySubrole() == .dialog, "VoiceOver reads it as a dialog")
        #expect(!controller.window.hidesOnDeactivate, "with no Dock icon, an alert hidden on deactivation would be hard to find")
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0, "building it shows nothing")
    }

    @Test("Quit and Cancel each answer once, with the checkbox's state; after close() nothing answers")
    func answers() throws {
        var answers: [QuitWarningAnswer] = []
        let quitting = QuitWarningAlertController(warning: QuitWarning(sessionLabels: ["a"])) { answers.append($0) }
        quitting.suppressionButton?.state = .on
        quitting.chooseButton(quitting.buttons[0])
        quitting.chooseButton(quitting.buttons[1])
        #expect(answers == [.quit(dontAskAgain: true)])

        let cancelling = QuitWarningAlertController(warning: QuitWarning(sessionLabels: ["a"])) { answers.append($0) }
        cancelling.chooseButton(cancelling.buttons[1])
        #expect(answers == [.quit(dontAskAgain: true), .cancel(dontAskAgain: false)])

        let closed = QuitWarningAlertController(warning: QuitWarning(sessionLabels: ["a"])) { answers.append($0) }
        closed.close()
        closed.chooseButton(closed.buttons[0])
        #expect(answers.count == 2)
        #expect(!closed.window.isVisible && closed.window.windowNumber <= 0)
    }
}

// MARK: - The coordinator

@MainActor
private final class QuitRig {
    let counters = HostCounters()
    let presenter = StandInPresenter()
    let store: SettingsStore
    let menu = StatusMenu()
    var sessions: [QuitWarningSession] = []
    private(set) var terminations = 0
    /// What the coordinator had done to the alert when the quit started: whether it was still up.
    private(set) var alertUpAtTermination: [Bool] = []
    var coordinator: PersonWindowCoordinator!

    init(sessions: [QuitWarningSession] = [], withQuit: Bool = true) throws {
        let state = try quitScratchState()
        store = SettingsStore(stateDirectory: state)
        let firstRun = FirstRunStore(stateDirectory: state)
        try firstRun.record(.skipped)
        self.sessions = sessions
        let menu = menu
        let quit = PersonWindowCoordinator.QuitAccess(
            sessions: { [unowned self] in self.sessions },
            terminate: { [unowned self] in
                self.terminations += 1
                self.alertUpAtTermination.append(self.coordinator.quitWarningController != nil)
            })
        coordinator = PersonWindowCoordinator(
            counters: counters, presenter: presenter,
            statusMenu: .init(presence: { StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: nil) }, menu: { menu.menu }),
            firstRunStore: firstRun, iconRenderer: nil,
            settings: SettingsWindowSource(store: store, profiles: nil, capabilityRows: { [] }),
            quit: withQuit ? quit : nil)
        menu.onQuit = { [unowned self] in self.coordinator.requestQuit() }
    }

    /// The alert the coordinator has up now.
    func alert() throws -> QuitWarningAlertController {
        try #require(coordinator.quitWarningController)
    }

    func expectNothingShown() {
        for window in presenter.presented + presenter.broughtForward {
            #expect(!window.isVisible)
            #expect(window.windowNumber <= 0, "the window reached the window server")
        }
    }
}

@MainActor
@Suite("Quit warning: the person's Quit, with a stand-in presenter (ofs-aua)")
struct QuitWarningCoordinatorTests {
    @Test("with a connected session the alert comes first: presented, attributed, in a person span; nothing of the quit starts")
    func warnsFirst() throws {
        let rig = try QuitRig(sessions: [attached("offstage"), detached("docs")])
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        #expect(alert.warning.sessionLabels == ["offstage"])
        #expect(rig.presenter.presented.count == 1 && rig.presenter.presented.first === alert.window)
        #expect(rig.counters.isPersonWindow(alert.window), "attributed before the presenter activates the app")
        #expect(rig.counters.scopes.isOpen(.humanReveal))
        #expect(rig.terminations == 0, "no terminate request yet, so no goodbye, no flush, no quit state change")
        #expect(!FileManager.default.fileExists(atPath: rig.store.fileURL.path), "nothing written")
        rig.expectNothingShown()
    }

    @Test("Cancel: the alert goes, activation is given back, the span closes after the grace, and the quit never starts")
    func cancel() throws {
        let rig = try QuitRig(sessions: [attached("offstage")])
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        alert.chooseButton(alert.buttons[1])
        #expect(rig.coordinator.quitWarningController == nil)
        #expect(rig.terminations == 0)
        #expect(rig.presenter.yields == 1)
        #expect(rig.counters.scopes.isOpen(.humanReveal), "the span outlasts the alert by the grace, for the resign")
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isOpen(.humanReveal))
        #expect(rig.store.current.warnsBeforeQuitting)
        #expect(!FileManager.default.fileExists(atPath: rig.store.fileURL.path), "Cancel writes nothing")
        rig.expectNothingShown()
    }

    @Test("Quit: the alert goes, activation is given back, then the quit starts once, as it always has")
    func quit() throws {
        let rig = try QuitRig(sessions: [attached("offstage"), attached("docs")])
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        alert.chooseButton(alert.buttons[0])
        #expect(rig.terminations == 1)
        #expect(rig.alertUpAtTermination == [false], "the alert is down before the terminate request")
        #expect(rig.presenter.yields == 1)
        #expect(rig.store.current.warnsBeforeQuitting, "the setting is unchanged without Don't ask again")
        alert.chooseButton(alert.buttons[0])
        #expect(rig.terminations == 1, "an answered alert answers nothing more")
        rig.expectNothingShown()
    }

    @Test("no session, or detached ones only: the quit starts at once, with no alert, no span and nothing shown")
    func noConnectedSession() throws {
        for sessions in [[], [detached("docs"), detached("shop")]] {
            let rig = try QuitRig(sessions: sessions)
            rig.coordinator.requestQuit()
            #expect(rig.terminations == 1)
            #expect(rig.presenter.presented.isEmpty && rig.coordinator.quitWarningController == nil)
            #expect(!rig.counters.scopes.isAnyOpen)
        }
    }

    @Test("the sessions are read when the person quits, not before")
    func readsSessionsAtQuit() throws {
        let rig = try QuitRig()
        rig.sessions = [attached("late")]
        rig.coordinator.requestQuit()
        #expect(try rig.alert().warning.sessionLabels == ["late"])
    }

    @Test("Don't ask again with Quit turns the warning off in settings.json; the next Quit starts at once")
    func dontAskAgainWithQuit() throws {
        let rig = try QuitRig(sessions: [attached("offstage")])
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        alert.suppressionButton?.state = .on
        alert.chooseButton(alert.buttons[0])
        #expect(rig.terminations == 1)
        #expect(!rig.store.current.warnsBeforeQuitting)
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: rig.store.fileURL)) as? [String: Any])
        #expect(written["warnBeforeQuitting"] as? Bool == false)
        #expect(SettingsStore(stateDirectory: rig.store.stateDirectory).current.warnsBeforeQuitting == false, "kept for the next launch")
        rig.coordinator.requestQuit()
        #expect(rig.terminations == 2 && rig.presenter.presented.count == 1, "no second alert")
    }

    @Test("Don't ask again with Cancel turns it off too, and the quit does not start")
    func dontAskAgainWithCancel() throws {
        let rig = try QuitRig(sessions: [attached("offstage")])
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        alert.suppressionButton?.state = .on
        alert.chooseButton(alert.buttons[1])
        #expect(rig.terminations == 0)
        #expect(!rig.store.current.warnsBeforeQuitting)
    }

    @Test("the General switch turns the warning back on after Don't ask again, and the next Quit warns again")
    func switchTurnsItBackOn() throws {
        let rig = try QuitRig(sessions: [attached("offstage")])
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        alert.suppressionButton?.state = .on
        alert.chooseButton(alert.buttons[1])
        let pane = GeneralSettingsPane(store: rig.store) { _ in }
        #expect(!pane.shownWarnsBeforeQuitting, "the switch shows Don't ask again")
        pane.quitWarningSwitch.state = .on
        pane.quitWarningSwitched(pane.quitWarningSwitch)
        #expect(rig.store.current.warnsBeforeQuitting)
        rig.coordinator.requestQuit()
        #expect(rig.coordinator.quitWarningController != nil && rig.presenter.presented.count == 2)
        #expect(rig.terminations == 0)
    }

    @Test("a second Quit while the alert is up brings it forward instead of opening another")
    func secondQuitBringsForward() throws {
        let rig = try QuitRig(sessions: [attached("offstage")])
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        rig.coordinator.requestQuit()
        #expect(rig.presenter.presented.count == 1)
        #expect(rig.presenter.broughtForward.count == 1 && rig.presenter.broughtForward.first === alert.window)
        #expect(rig.terminations == 0)
    }

    @Test("a logout, restart, shutdown or SIGTERM while the alert is up wins: the alert goes unanswered, nothing is stored, and that quit goes on by itself")
    func systemQuitDuringAlert() throws {
        let rig = try QuitRig(sessions: [attached("offstage")])
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        alert.suppressionButton?.state = .on
        rig.coordinator.closeQuitWarning(because: "terminate request 1, origin system logout")
        #expect(rig.coordinator.quitWarningController == nil)
        #expect(rig.terminations == 0, "the system's own request is the quit; the coordinator starts none")
        #expect(rig.store.current.warnsBeforeQuitting && !FileManager.default.fileExists(atPath: rig.store.fileURL.path),
                "no answer, so the checkbox is not stored")
        #expect(rig.presenter.yields == 1)
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isOpen(.humanReveal))
        alert.chooseButton(alert.buttons[0])
        #expect(rig.terminations == 0, "a click that lands after it went does nothing")
        rig.coordinator.closeQuitWarning(because: "SIGTERM")
        #expect(rig.presenter.yields == 1, "with no alert up it does nothing")
        rig.expectNothingShown()
    }

    @Test("the menu's Quit, the fallback window's Quit and ⌘Q in a window of Offstage's all reach the warning")
    func everyPersonRoute() throws {
        _ = NSApplication.shared
        let rig = try QuitRig(sessions: [attached("offstage")])
        // The status menu's Quit item (⌘Q while the menu is open is the same item).
        rig.menu.menu.performActionForItem(at: rig.menu.menu.items.count - 1)
        let fromMenu = try rig.alert()
        fromMenu.chooseButton(fromMenu.buttons[1])
        // The fallback window's Quit button (it carries ⌘Q), as a click sends it.
        let fallback = FallbackMenuWindowController(menu: rig.menu.menu) {}
        let button = try #require(fallback.actionButtons.first { $0.title == "Quit Offstage" })
        #expect(button.keyEquivalent == "q" && button.keyEquivalentModifierMask == .command)
        #expect(NSApplication.shared.sendAction(try #require(button.action), to: button.target, from: button))
        let fromFallback = try rig.alert()
        fromFallback.chooseButton(fromFallback.buttons[1])
        // ⌘Q in the Settings window the coordinator presented.
        rig.coordinator.showSettings()
        let settings = try #require(rig.coordinator.settingsWindow as? PersonWindow)
        #expect(settings.performKeyEquivalent(with: try commandKey("q")))
        let fromSettings = try rig.alert()
        fromSettings.chooseButton(fromSettings.buttons[1])
        #expect(rig.terminations == 0)
        #expect(!PersonWindowLayout.makeWindow(title: "bare").performKeyEquivalent(with: try commandKey("q")),
                "a window nobody wired leaves ⌘Q alone")
        rig.expectNothingShown()
        withExtendedLifetime(fallback) {}
    }

    @Test("a reopen while the alert is up brings the alert forward and opens nothing else")
    func reopenBringsAlertForward() throws {
        let rig = try QuitRig(sessions: [attached("offstage")])
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        let before = rig.presenter.presented.count
        rig.coordinator.handleReopen()
        #expect(rig.presenter.presented.count == before)
        #expect(rig.presenter.broughtForward.contains { $0 === alert.window })
    }

    @Test("Don't ask again with Settings open on General turns the shown switch Off at once")
    func openSettingsSwitchFollows() throws {
        let rig = try QuitRig(sessions: [attached("offstage")])
        rig.coordinator.showSettings()
        let general = try #require(rig.coordinator.settingsController?.general)
        #expect(general.shownWarnsBeforeQuitting)
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        alert.suppressionButton?.state = .on
        alert.chooseButton(alert.buttons[1])
        #expect(!general.shownWarnsBeforeQuitting)
    }

    @Test("with Settings open, answering the alert keeps activation: Settings still holds the span")
    func settingsKeepsSpan() throws {
        let rig = try QuitRig(sessions: [attached("offstage")])
        rig.coordinator.showSettings()
        rig.coordinator.requestQuit()
        let alert = try rig.alert()
        alert.chooseButton(alert.buttons[1])
        #expect(rig.presenter.yields == 0)
        rig.presenter.runScheduled()
        #expect(rig.counters.scopes.isOpen(.humanReveal))
        rig.coordinator.settingsWindow?.close()
        #expect(rig.presenter.yields == 1)
    }

    @Test("without the app's quit access the person's Quit does nothing and opens no span")
    func noQuitAccess() throws {
        let rig = try QuitRig(sessions: [attached("offstage")], withQuit: false)
        rig.coordinator.requestQuit()
        #expect(rig.terminations == 0 && rig.presenter.presented.isEmpty && !rig.counters.scopes.isAnyOpen)
    }
}

// MARK: - The setting

@MainActor
@Suite("Quit warning: the setting and the General switch (ofs-aua)")
struct QuitWarningSettingTests {
    @Test("on by default; stored as warnBeforeQuitting, a JSON Boolean; anything else reads as on; unknown keys kept")
    func storedSetting() throws {
        let state = try quitScratchState()
        let store = SettingsStore(stateDirectory: state)
        #expect(store.current.warnsBeforeQuitting && OffstageSettings().warnsBeforeQuitting)
        try state.write(Data(#"{"version": 1, "warnBeforeQuitting": false, "later": {"x": 1}}"#.utf8), named: SettingsStore.fileName)
        let off = SettingsStore(stateDirectory: state)
        #expect(!off.current.warnsBeforeQuitting)
        try off.update { $0.warnsBeforeQuitting = true }
        let written = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: off.fileURL)) as? [String: Any])
        #expect(written["warnBeforeQuitting"] as? Bool == true)
        #expect((written["later"] as? [String: Any])?["x"] as? Int == 1)
        var status = stat()
        #expect(stat(off.fileURL.path, &status) == 0 && status.st_mode & 0o777 == 0o600)
        for odd in [#"0"#, #""no""#, #"null"#] {
            try state.write(Data(#"{"version": 1, "warnBeforeQuitting": \#(odd)}"#.utf8), named: SettingsStore.fileName)
            #expect(SettingsStore(stateDirectory: state).current.warnsBeforeQuitting, "\(odd) is not a Boolean")
        }
    }

    @Test("the General switch shows the setting, changes it at once, and carries its words for VoiceOver")
    func generalSwitch() throws {
        let store = SettingsStore(stateDirectory: try quitScratchState())
        let pane = GeneralSettingsPane(store: store) { _ in }
        #expect(pane.shownWarnsBeforeQuitting, "on by default")
        #expect(pane.quitWarningSwitch.accessibilityLabel() == "Warn before quitting while sessions are connected")
        #expect(pane.quitWarningSwitch.accessibilityLabel() == GeneralSettingsPane.quitWarningLabel)
        #expect(pane.quitWarningSwitch.accessibilityHelp() == GeneralSettingsPane.quitWarningNote)
        pane.quitWarningSwitch.state = .off
        pane.quitWarningSwitched(pane.quitWarningSwitch)
        #expect(!store.current.warnsBeforeQuitting)
        #expect(SettingsStore(stateDirectory: store.stateDirectory).current.warnsBeforeQuitting == false)
        #expect(pane.problem.isHidden)
        try store.update { $0.warnsBeforeQuitting = true }
        pane.refresh()
        #expect(pane.shownWarnsBeforeQuitting, "a refresh shows a change made elsewhere (the alert's Don't ask again)")
    }

    @Test("a switch change that cannot be saved still applies, and the pane says so")
    func switchSaveProblem() {
        let store = SettingsStore(stateDirectory: StateDirectory(root: URL(fileURLWithPath: "/nonexistent-offstage-quit-warning-test")))
        let pane = GeneralSettingsPane(store: store) { _ in }
        pane.quitWarningSwitch.state = .off
        pane.quitWarningSwitched(pane.quitWarningSwitch)
        #expect(!store.current.warnsBeforeQuitting)
        #expect(!pane.problem.isHidden && pane.problem.stringValue.contains("applies until Offstage quits"))
    }

    @Test("the General pane still lays out to its content with the switch: nothing ambiguous, never on screen")
    func generalLayout() throws {
        let controller = SettingsWindowController(
            source: SettingsWindowSource(store: SettingsStore(stateDirectory: try quitScratchState()), profiles: nil, capabilityRows: { [] })) {}
        controller.show(.general)
        let content = try #require(controller.window.contentView)
        content.layoutSubtreeIfNeeded()
        #expect(!content.hasAmbiguousLayout)
        #expect(controller.general.quitWarningSwitch.window === controller.window)
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }
}
