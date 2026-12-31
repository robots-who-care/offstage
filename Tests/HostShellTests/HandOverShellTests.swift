import AppKit
import Foundation
import Testing

@testable import HostShell

/// ofs-y16: what the shell tells a copy a person started about whether the person is done with it, and the first run a
/// handed-over link shows. Nothing is shown: deferred windows, never ordered in, and a stand-in presenter.
@MainActor
@Suite("Hand-over: idle and the first run (ofs-y16)", .serialized)
struct HandOverShellTests {
    private let shown = StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: nil)

    private func scratchState() throws -> StateDirectory {
        let base = FileManager.default.temporaryDirectory.appending(path: "offstage-hand-over-shell-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
        try state.prepare()
        return state
    }

    private func coordinator(store: FirstRunStore, presenter: StandInPresenter) -> PersonWindowCoordinator {
        let menu = StatusMenu()
        let presence = shown
        return PersonWindowCoordinator(
            counters: HostCounters(), presenter: presenter, statusMenu: .init(presence: { presence }, menu: { menu.menu }),
            firstRunStore: store, iconRenderer: nil)
    }

    @Test("idle until a reopen's menu opens, and told once the span closes after the menu does, not before")
    func idleAroundMenu() throws {
        let store = FirstRunStore(stateDirectory: try scratchState())
        try store.record(.skipped)
        let presenter = StandInPresenter()
        let coordinator = coordinator(store: store, presenter: presenter)
        var idles = 0
        coordinator.onIdle = { idles += 1 }
        #expect(coordinator.isIdle)
        coordinator.handleReopen()
        #expect(!coordinator.isIdle)
        presenter.closeMenu()
        #expect(coordinator.isIdle)
        #expect(idles == 0, "the span outlasts the menu by the grace")
        presenter.runScheduled()
        #expect(idles == 1)
    }

    @Test("the first run keeps a person's copy busy from the launch until its window closes")
    func idleAroundFirstRun() throws {
        let presenter = StandInPresenter()
        let coordinator = coordinator(store: FirstRunStore(stateDirectory: try scratchState()), presenter: presenter)
        var idles = 0
        coordinator.onIdle = { idles += 1 }
        #expect(coordinator.prepareFirstRun(origin: .person) == .show)
        #expect(!coordinator.isIdle, "waiting for the launch checks")
        coordinator.presentPendingFirstRun()
        let controller = try #require(coordinator.firstRunController)
        presenter.runScheduled()
        #expect(!coordinator.isIdle, "the window is up")
        #expect(idles == 0)
        controller.skip(nil)
        presenter.runScheduled()
        #expect(coordinator.isIdle)
        #expect(idles == 1)
        for window in presenter.presented { #expect(window.windowNumber <= 0, "the window reached the window server") }
    }

    @Test("a handed-over link shows the first run when it was never shown, once, and records it")
    func firstRunForLink() throws {
        let store = FirstRunStore(stateDirectory: try scratchState())
        let presenter = StandInPresenter()
        let coordinator = coordinator(store: store, presenter: presenter)
        #expect(coordinator.prepareFirstRun(origin: .agent) != .show, "launchd's copy shows nothing at launch")
        #expect(coordinator.presentFirstRunIfNeverShown())
        #expect(coordinator.firstRunWindow != nil)
        #expect(presenter.presented.count == 1)
        guard case .record(let record) = store.read() else {
            Issue.record("the first run was not recorded")
            return
        }
        #expect(record.outcome == .shown)
        #expect(!coordinator.presentFirstRunIfNeverShown(), "not twice while it is up")
        try #require(coordinator.firstRunController).skip(nil)
        #expect(!coordinator.presentFirstRunIfNeverShown(), "never again once seen")
        #expect(presenter.presented.count == 1)
    }

    @Test("with a record, a handed-over link shows no first run")
    func noFirstRunWhenSeen() throws {
        let store = FirstRunStore(stateDirectory: try scratchState())
        try store.record(.finished)
        let presenter = StandInPresenter()
        let coordinator = coordinator(store: store, presenter: presenter)
        _ = coordinator.prepareFirstRun(origin: .agent)
        #expect(!coordinator.presentFirstRunIfNeverShown())
        #expect(presenter.presented.isEmpty)
    }

    @Test("the status menu is open from its opening to its closing however it was opened, and its closing is told once")
    func menuOpenWithoutAttempt() async throws {
        let menu = NSMenu(title: "Offstage")
        let tracker = MenuOpenTracker()
        tracker.follow(menu)
        defer { tracker.stopFollowing() }
        var closes = 0
        tracker.onClosed = { closes += 1 }
        #expect(!tracker.isOpen)
        tracker.menuWillOpen(menu)
        #expect(tracker.isOpen, "a person's own click, with no attempt")
        tracker.menuDidClose(menu)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!tracker.isOpen)
        #expect(closes == 1, "the delegate call and the notification are one closing")
    }
}
