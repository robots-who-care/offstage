import AppKit
import Foundation
import Testing

@testable import HostShell

/// The shell's side of `offstage://` links (ofs-ml8.28), with the stand-in presenter: the span a link holds, a launch a link
/// started, and Settings at a pane. No window is ordered in, no menu opens, nothing activates.
@MainActor
@Suite("Links: the person's span, a launch by link and Settings at a pane (ofs-ml8.28)")
struct LinkPersonWindowTests {
    @MainActor
    private struct Rig {
        let counters = HostCounters()
        let presenter = StandInPresenter()
        let menu = StatusMenu()
        let store: SettingsStore
        let firstRun: FirstRunStore
        let coordinator: PersonWindowCoordinator

        init(firstRunSeen: Bool = true) throws {
            let base = FileManager.default.temporaryDirectory.appending(path: "offstage-link-window-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
            try state.prepare()
            store = SettingsStore(stateDirectory: state)
            firstRun = FirstRunStore(stateDirectory: state)
            if firstRunSeen { try firstRun.record(.skipped) }
            let menu = menu
            coordinator = PersonWindowCoordinator(
                counters: counters, presenter: presenter,
                statusMenu: .init(presence: { StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: nil) },
                                  menu: { menu.menu }),
                firstRunStore: firstRun, iconRenderer: nil,
                settings: SettingsWindowSource(store: store, profiles: nil, capabilityRows: { [] }))
        }

        func expectNothingShown() {
            for window in presenter.presented + presenter.broughtForward {
                #expect(!window.isVisible)
                #expect(window.windowNumber <= 0, "the window reached the window server")
            }
        }
    }

    @Test("a link that shows nothing holds the span while it runs, then gives activation back and closes it after the grace")
    func windowlessLink() throws {
        let rig = try Rig()
        rig.coordinator.beginLink()
        #expect(rig.counters.scopes.isOpen(.humanReveal), "the activation macOS gives the link is the person's")
        rig.coordinator.endLink()
        #expect(rig.presenter.yields == 1, "the person's keys go back to the app they were using")
        #expect(rig.counters.scopes.isOpen(.humanReveal), "the span outlasts the link by the grace, for the resign")
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isAnyOpen)
        rig.coordinator.endLink()
        #expect(rig.presenter.yields == 1, "an end with no matching begin does nothing")
        #expect(rig.presenter.menuOpenings == 0 && rig.presenter.presented.isEmpty)
    }

    @Test("a Settings link opens the window at its pane, attributed; with the window open it shows the pane and brings it forward")
    func settingsAtPane() throws {
        let rig = try Rig()
        rig.coordinator.beginLink()
        rig.coordinator.showSettings(pane: .profiles)
        rig.coordinator.endLink()
        let controller = try #require(rig.coordinator.settingsController)
        #expect(controller.pane == .profiles)
        #expect(rig.presenter.presented == [controller.window])
        #expect(rig.counters.isPersonWindow(controller.window))
        #expect(rig.presenter.yields == 0, "the open window keeps activation")
        #expect(rig.store.current.lastPane == .profiles, "stored as a toolbar click would store it")

        rig.coordinator.showSettings(pane: .about)
        #expect(controller.pane == .about)
        #expect(rig.presenter.broughtForward == [controller.window])
        rig.coordinator.showSettings()
        #expect(controller.pane == .about, "Settings… without a pane leaves the shown one")
        #expect(rig.presenter.presented.count == 1, "never a second window")

        controller.window.close()
        #expect(rig.presenter.yields == 1)
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isAnyOpen)
        rig.coordinator.showSettings()
        #expect(rig.coordinator.settingsController?.pane == .about, "the next Settings… restores the link's pane")
        rig.expectNothingShown()
    }

    @Test("a later launch a link started opens no menu: its span opens at launch and ends once the link has run")
    func launchByLink() throws {
        let rig = try Rig()
        guard case .skip = rig.coordinator.prepareFirstRun(origin: .person, openedByLink: true) else {
            Issue.record("the first run was seen")
            return
        }
        #expect(rig.counters.scopes.isOpen(.humanReveal), "the launch's activation is attributed")
        rig.coordinator.presentPendingFirstRun()
        #expect(rig.presenter.menuOpenings == 0, "the link answers the launch, not a reopen")
        #expect(rig.presenter.presented.isEmpty)
        // The link (a pause) runs, then the launch lets go.
        rig.coordinator.beginLink()
        rig.coordinator.endLink()
        #expect(rig.presenter.yields == 0, "the launch still holds the span")
        rig.coordinator.finishLinkLaunch()
        #expect(rig.presenter.yields == 1)
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isAnyOpen)
        rig.coordinator.finishLinkLaunch()
        #expect(rig.presenter.yields == 1, "once only")
        rig.expectNothingShown()
    }

    @Test("a launch by link that opens Settings keeps the span with the window after the launch lets go")
    func launchByLinkWithWindow() throws {
        let rig = try Rig()
        rig.coordinator.prepareFirstRun(origin: .person, openedByLink: true)
        rig.coordinator.presentPendingFirstRun()
        rig.coordinator.beginLink()
        rig.coordinator.showSettings(pane: .general)
        rig.coordinator.endLink()
        rig.coordinator.finishLinkLaunch()
        #expect(rig.presenter.yields == 0)
        #expect(rig.counters.scopes.isOpen(.humanReveal))
        try #require(rig.coordinator.settingsWindow).close()
        #expect(rig.presenter.yields == 1)
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isAnyOpen)
        rig.expectNothingShown()
    }

    @Test("the first launch shows the first run even when a link started it; a launchd launch with a link opens nothing")
    func firstLaunchByLink() throws {
        let rig = try Rig(firstRunSeen: false)
        #expect(rig.coordinator.prepareFirstRun(origin: .person, openedByLink: true) == .show)
        rig.coordinator.presentPendingFirstRun()
        #expect(rig.coordinator.firstRunWindow != nil)
        rig.coordinator.finishLinkLaunch()
        #expect(rig.presenter.yields == 0, "the first run is up")
        rig.expectNothingShown()

        let agent = try Rig(firstRunSeen: false)
        guard case .skip = agent.coordinator.prepareFirstRun(origin: .agent, openedByLink: true) else {
            Issue.record("a launchd launch never shows the first run")
            return
        }
        #expect(!agent.counters.scopes.isAnyOpen)
        agent.coordinator.presentPendingFirstRun()
        agent.coordinator.finishLinkLaunch()
        #expect(agent.presenter.presented.isEmpty && agent.presenter.yields == 0 && !agent.counters.scopes.isAnyOpen)
    }
}
