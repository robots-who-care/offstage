import AppKit
import Foundation
import Testing

@testable import HostShell

/// Records what the coordinator asks for and shows nothing: no menu opens, no window is ordered in, nothing activates.
/// Shared with `SettingsTests`.
@MainActor
final class StandInPresenter: PersonWindowPresenting {
    enum MenuBehavior { case opens, neverOpens }

    var menuBehavior = MenuBehavior.opens
    private(set) var menuOpenings = 0
    private(set) var presented: [NSWindow] = []
    private(set) var broughtForward: [NSWindow] = []
    private(set) var yields = 0
    private var menuClose: (@MainActor () -> Void)?
    private var scheduled: [(delay: Duration, body: @MainActor () -> Void)] = []

    var isMenuOpen: Bool { menuClose != nil }
    var scheduledCount: Int { scheduled.count }

    /// The item each menu opening was asked to highlight, in order (ofs-4hx).
    private(set) var highlights: [NSUserInterfaceItemIdentifier?] = []

    func openStatusMenu(deadline: Duration, highlighting: NSUserInterfaceItemIdentifier?, opened: @escaping @MainActor (Bool) -> Void,
                        closed: @escaping @MainActor () -> Void) {
        menuOpenings += 1
        highlights.append(highlighting)
        switch menuBehavior {
        case .opens:
            menuClose = closed
            opened(true)
        case .neverOpens:
            opened(false)
        }
    }

    /// The person closes the menu.
    func closeMenu() {
        let close = menuClose
        menuClose = nil
        close?()
    }

    func present(_ window: NSWindow) { presented.append(window) }
    func bringForward(_ window: NSWindow) { broughtForward.append(window) }
    func yieldActivation() { yields += 1 }
    func schedule(after delay: Duration, _ body: @escaping @MainActor () -> Void) { scheduled.append((delay, body)) }

    /// Runs what was scheduled so far with a delay of at most `limit`, and anything those schedule in turn within it;
    /// longer delays (the menu's hold limit) stay pending.
    func runScheduled(upTo limit: Duration = .seconds(10)) {
        while case let due = scheduled.filter({ $0.delay <= limit }), !due.isEmpty {
            scheduled.removeAll { $0.delay <= limit }
            due.forEach { $0.body() }
        }
    }
}

private func scratchState() throws -> StateDirectory {
    let base = FileManager.default.temporaryDirectory.appending(path: "offstage-person-window-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
    try state.prepare()
    return state
}

private let shown = StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: nil)
private let hiddenBySystem = StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: false)

@MainActor
private struct Rig {
    let counters = HostCounters()
    let presenter = StandInPresenter()
    let menu = StatusMenu()
    let store: FirstRunStore
    let coordinator: PersonWindowCoordinator

    /// `firstRunSeen`: the store already holds a record, as after the person's first run, so a reopen opens the menu.
    init(presence: StatusItemPresence?, firstRunSeen: Bool = true) throws {
        store = FirstRunStore(stateDirectory: try scratchState())
        if firstRunSeen { try store.record(.skipped) }
        let menu = menu
        coordinator = PersonWindowCoordinator(
            counters: counters, presenter: presenter,
            statusMenu: .init(presence: { presence }, menu: { menu.menu }),
            firstRunStore: store, iconRenderer: nil)
    }

    /// Nothing the coordinator built is on screen or was ever ordered in.
    func expectNothingShown() {
        for window in presenter.presented + presenter.broughtForward {
            #expect(!window.isVisible)
            #expect(window.windowNumber <= 0, "the window reached the window server")
        }
    }
}

@Suite("Reopen decision (ofs-ml8.18)")
struct ReopenDecisionTests {
    @Test("the menu when the icon is shown, the fallback window when it is not or there is no status item")
    func decides() {
        #expect(ReopenResponse.decide(presence: shown, hasOpenPersonWindow: false) == .statusMenu)
        #expect(ReopenResponse.decide(presence: hiddenBySystem, hasOpenPersonWindow: false)
            == .fallbackWindow(reasons: hiddenBySystem.reasons))
        guard case .fallbackWindow = ReopenResponse.decide(presence: nil, hasOpenPersonWindow: false) else {
            Issue.record("no status item must give the fallback window")
            return
        }
    }

    @Test("a window the person already has open is brought forward, whatever the icon")
    func bringsForward() {
        #expect(ReopenResponse.decide(presence: shown, hasOpenPersonWindow: true) == .bringForward)
        #expect(ReopenResponse.decide(presence: nil, hasOpenPersonWindow: true) == .bringForward)
    }

    @Test("each signal that says hidden makes the icon hidden; only all three clear make it shown")
    func presenceSignals() {
        #expect(shown.isShown && shown.reasons.isEmpty)
        #expect(StatusItemPresence(isVisible: true, isInMenubar: true, systemVisibility: true).isShown)
        #expect(!StatusItemPresence(isVisible: false, isInMenubar: true, systemVisibility: nil).isShown)
        #expect(!StatusItemPresence(isVisible: true, isInMenubar: false, systemVisibility: nil).isShown)
        #expect(!hiddenBySystem.isShown)
        #expect(StatusItemPresence(isVisible: false, isInMenubar: false, systemVisibility: false).reasons.count == 3)
    }

    @Test("the menu bar host's choice is read from the app's own defaults key for the autosave name, Booleans only")
    func systemVisibilityKey() {
        let key = "NSStatusItem VisibleCC offstage.status-item"
        #expect(StatusItemPresence.systemVisibilityKey(autosaveName: StatusItemController.autosaveName) == key)
        #expect(StatusItemPresence.systemVisibility(autosaveName: "offstage.status-item", lookup: { $0 == key ? false : nil }) == false)
        #expect(StatusItemPresence.systemVisibility(autosaveName: "offstage.status-item", lookup: { $0 == key ? NSNumber(value: true) : nil }) == true)
        #expect(StatusItemPresence.systemVisibility(autosaveName: "offstage.status-item", lookup: { _ in nil }) == nil)
        #expect(StatusItemPresence.systemVisibility(autosaveName: "offstage.status-item", lookup: { _ in "no" }) == nil)
    }

    @Test("the presence encodes its verdict and reasons for the shell report")
    func presenceEncodes() throws {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(hiddenBySystem)) as? [String: Any]
        #expect(object?["isShown"] as? Bool == false)
        #expect((object?["reasons"] as? [String])?.count == 1)
        #expect(try JSONDecoder().decode(StatusItemPresence.self, from: JSONEncoder().encode(hiddenBySystem)) == hiddenBySystem)
    }
}

@MainActor
@Suite("Reopen and first-run windows, with a stand-in presenter (ofs-ml8.18)")
struct PersonWindowCoordinatorTests {
    @Test("a reopen with the icon shown opens the menu, inside an attributed span that closes after the menu does")
    func reopenOpensMenu() throws {
        let rig = try Rig(presence: shown)
        rig.coordinator.handleReopen()
        #expect(rig.presenter.menuOpenings == 1)
        #expect(rig.presenter.presented.isEmpty)
        #expect(rig.counters.scopes.isOpen(.humanReveal))
        rig.presenter.closeMenu()
        #expect(rig.presenter.yields == 1, "activation is given back once the menu closes")
        #expect(rig.counters.scopes.isOpen(.humanReveal), "the span outlasts the menu by the grace, for the resign")
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isOpen(.humanReveal))
    }

    @Test("a reopen with the icon hidden shows the fallback window, attributed, and the span closes after it does")
    func reopenShowsFallback() throws {
        let rig = try Rig(presence: hiddenBySystem)
        rig.coordinator.handleReopen()
        #expect(rig.presenter.menuOpenings == 0)
        let window = try #require(rig.presenter.presented.first)
        #expect(rig.presenter.presented.count == 1)
        #expect(window === rig.coordinator.fallbackWindow)
        #expect(window.title == FallbackMenuWindowController.windowTitle)
        #expect(rig.counters.isPersonWindow(window))
        #expect(rig.counters.scopes.isOpen(.humanReveal))
        rig.expectNothingShown()
        rig.presenter.runScheduled()
        #expect(rig.counters.scopes.isOpen(.humanReveal), "the window keeps the span open")
        window.close()
        #expect(rig.coordinator.fallbackWindow == nil)
        #expect(rig.presenter.yields == 1)
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isOpen(.humanReveal))
    }

    @Test("without a status item a reopen shows the fallback window")
    func reopenWithoutStatusItem() throws {
        let rig = try Rig(presence: nil)
        rig.coordinator.handleReopen()
        #expect(rig.presenter.presented.count == 1)
        #expect(rig.coordinator.fallbackWindow != nil)
    }

    @Test("a menu that does not open by the deadline gives way to the fallback window")
    func menuThatNeverOpens() throws {
        let rig = try Rig(presence: shown)
        rig.presenter.menuBehavior = .neverOpens
        rig.coordinator.handleReopen()
        #expect(rig.presenter.menuOpenings == 1)
        #expect(rig.presenter.presented.count == 1)
        #expect(rig.coordinator.fallbackWindow != nil)
        #expect(rig.presenter.yields == 0, "the window is up: activation stays")
        #expect(rig.counters.scopes.isOpen(.humanReveal))
        rig.expectNothingShown()
    }

    @Test("a reopen while the menu is open does nothing more; after it closes, the next one opens it again")
    func reopenWhileMenuOpen() throws {
        let rig = try Rig(presence: shown)
        rig.coordinator.handleReopen()
        rig.coordinator.handleReopen()
        #expect(rig.presenter.menuOpenings == 1)
        rig.presenter.closeMenu()
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isOpen(.humanReveal))
        rig.coordinator.handleReopen()
        #expect(rig.presenter.menuOpenings == 2)
    }

    @Test("a menu that never reports closing lets the span go after the limit, and its late close does nothing")
    func menuThatNeverClosesIsLetGo() throws {
        let rig = try Rig(presence: shown)
        rig.coordinator.handleReopen()
        #expect(rig.presenter.isMenuOpen)
        #expect(rig.presenter.scheduledCount == 1, "the hold limit is scheduled once the menu opens")
        rig.presenter.runScheduled()
        #expect(rig.counters.scopes.isOpen(.humanReveal), "short of the limit the open menu keeps the span")
        rig.presenter.runScheduled(upTo: PersonWindowCoordinator.menuHoldLimit)
        #expect(!rig.counters.scopes.isOpen(.humanReveal), "past the limit the span closes")
        #expect(rig.presenter.yields == 1)
        rig.presenter.closeMenu()
        #expect(rig.presenter.yields == 1, "the late close releases nothing more")
        rig.coordinator.handleReopen()
        #expect(rig.presenter.menuOpenings == 2, "the next reopen opens the menu again")
        rig.presenter.closeMenu()
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isOpen(.humanReveal))
    }

    @Test("a second reopen brings the open window forward instead of opening another")
    func secondReopenBringsForward() throws {
        let rig = try Rig(presence: hiddenBySystem)
        rig.coordinator.handleReopen()
        rig.coordinator.handleReopen()
        #expect(rig.presenter.presented.count == 1)
        #expect(rig.presenter.broughtForward.count == 1)
        #expect(rig.presenter.broughtForward.first === rig.coordinator.fallbackWindow)
    }

    @Test("the activation macOS gives a reopen just before AppKit delivers it is re-filed as attributed")
    func refilesActivationJustBefore() throws {
        var clock = ContinuousClock.now
        let counters = HostCounters(now: { clock })
        counters.countActivation()
        counters.countFrontmostChange()
        clock += .milliseconds(300)
        counters.enterPersonSpan()
        var snapshot = counters.snapshot()
        #expect(snapshot.activations == 0 && snapshot.frontmostChanges == 0)
        #expect(snapshot.attributedActivations == 1 && snapshot.attributedFrontmostChanges == 1)
        counters.leavePersonSpan()

        // Older than the grace: a steal stays a steal.
        counters.countActivation()
        clock += HostCounters.personActionGrace + .milliseconds(1)
        counters.enterPersonSpan()
        snapshot = counters.snapshot()
        #expect(snapshot.activations == 1 && snapshot.attributedActivations == 1)
        counters.leavePersonSpan()
    }

    @Test("the first run on a person's launch: recorded as shown at once, presented after the launch checks, attributed")
    func firstRunShown() throws {
        let rig = try Rig(presence: shown, firstRunSeen: false)
        #expect(rig.coordinator.prepareFirstRun(origin: .person) == .show)
        guard case .record(let record) = rig.store.read() else {
            Issue.record("the shown record must be written before the window appears")
            return
        }
        #expect(record.outcome == .shown)
        #expect(rig.counters.scopes.isOpen(.humanReveal), "the launch's activation falls inside the span")
        #expect(rig.presenter.presented.isEmpty)
        rig.coordinator.presentPendingFirstRun()
        let window = try #require(rig.presenter.presented.first)
        #expect(window === rig.coordinator.firstRunWindow)
        #expect(window.title == FirstRunWindowController.windowTitle)
        #expect(rig.counters.isPersonWindow(window))
        rig.expectNothingShown()
        rig.coordinator.presentPendingFirstRun()
        #expect(rig.presenter.presented.count == 1, "presenting again does nothing")
    }

    @Test("Skip, the close button and Show Menu each end the first run, record it, and give activation back")
    func firstRunOutcomes() throws {
        for (end, expected) in [("skip", FirstRunRecord.Outcome.skipped), ("close", .closed), ("show menu", .finished)] {
            let rig = try Rig(presence: shown, firstRunSeen: false)
            rig.coordinator.prepareFirstRun(origin: .person)
            rig.coordinator.presentPendingFirstRun()
            let controller = try #require(rig.coordinator.firstRunController)
            switch end {
            case "skip": controller.skip(nil)
            case "close": controller.window.close()
            default: controller.showMenu(nil)
            }
            #expect(rig.coordinator.firstRunWindow == nil, "\(end)")
            guard case .record(let record) = rig.store.read() else {
                Issue.record("\(end): no record")
                continue
            }
            #expect(record.outcome == expected, "\(end)")
            rig.presenter.runScheduled()
            if expected == .finished {
                #expect(rig.presenter.menuOpenings == 1, "Show Menu opens the menu")
                #expect(rig.counters.scopes.isOpen(.humanReveal), "the menu keeps the span open")
                rig.presenter.closeMenu()
                rig.presenter.runScheduled()
            } else {
                #expect(rig.presenter.menuOpenings == 0, "\(end)")
            }
            #expect(rig.presenter.yields == 1, "\(end)")
            #expect(!rig.counters.scopes.isOpen(.humanReveal), "\(end)")
            #expect(FirstRun.decide(origin: .person, stored: rig.store.read()) != .show, "\(end): never again")
            rig.expectNothingShown()
        }
    }

    @Test("a launchd launch, a command-line mode or a suppressed launch shows nothing, records nothing and opens no span")
    func nothingForAgentLaunch() throws {
        for origin in [LaunchOrigin.agent, .commandLine, .suppressed] {
            let rig = try Rig(presence: shown, firstRunSeen: false)
            guard case .skip = rig.coordinator.prepareFirstRun(origin: origin) else {
                Issue.record("\(origin) would show the first run")
                continue
            }
            rig.coordinator.presentPendingFirstRun()
            #expect(rig.presenter.presented.isEmpty, "\(origin)")
            #expect(rig.store.read() == .none, "\(origin)")
            #expect(!rig.counters.scopes.isAnyOpen, "\(origin)")
            var snapshot = rig.counters.snapshot()
            snapshot.alertBeepsSuppressed = 0
            #expect(snapshot.isAllZero, "\(origin)")
        }
    }

    @Test("an unusable state folder skips the first run rather than show it at every launch")
    func unusableStateFolder() throws {
        let rig = try Rig(presence: shown, firstRunSeen: false)
        guard case .skip = rig.coordinator.prepareFirstRun(origin: .person, stateProblem: "mkdir failed") else {
            Issue.record("must skip")
            return
        }
        rig.coordinator.presentPendingFirstRun()
        #expect(rig.presenter.presented.isEmpty, "no first run")
        #expect(rig.presenter.menuOpenings == 1, "a person's launch still gets the menu")
        rig.presenter.closeMenu()
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isAnyOpen)
        #expect(rig.store.read() == .none, "nothing was recorded in the unusable folder")
    }

    @Test("a person's first reopen after a helper's launch shows the first run, once; the next reopen opens the menu")
    func firstReopenShowsFirstRun() throws {
        let rig = try Rig(presence: shown, firstRunSeen: false)
        guard case .skip = rig.coordinator.prepareFirstRun(origin: .agent) else {
            Issue.record("a helper's launch must skip")
            return
        }
        rig.coordinator.presentPendingFirstRun()
        #expect(rig.presenter.presented.isEmpty && rig.presenter.menuOpenings == 0, "a helper's launch shows nothing")
        #expect(!rig.counters.scopes.isAnyOpen)

        rig.coordinator.handleReopen()
        let controller = try #require(rig.coordinator.firstRunController, "the first reopen shows the first run")
        #expect(rig.presenter.menuOpenings == 0)
        #expect(rig.presenter.presented == [controller.window])
        #expect(rig.counters.scopes.isOpen(.humanReveal))
        guard case .record(let record) = rig.store.read() else {
            Issue.record("recorded as shown before it appears")
            return
        }
        #expect(record.outcome == .shown)
        controller.skip(nil)
        rig.presenter.runScheduled()
        #expect(!rig.counters.scopes.isOpen(.humanReveal))

        rig.coordinator.handleReopen()
        #expect(rig.presenter.menuOpenings == 1, "never again: the next reopen opens the menu")
        #expect(rig.presenter.presented.count == 1)
        rig.presenter.closeMenu()
        rig.presenter.runScheduled()
        rig.expectNothingShown()
    }

    @Test("a person's cold launch after the first run is answered as a reopen after the launch checks, in a span opened at launch")
    func coldLaunchAnswersAsReopen() throws {
        for presence in [shown, hiddenBySystem] {
            let rig = try Rig(presence: presence)
            guard case .skip = rig.coordinator.prepareFirstRun(origin: .person) else {
                Issue.record("the first run was seen")
                return
            }
            #expect(rig.counters.scopes.isOpen(.humanReveal), "the launch's activation is attributed")
            #expect(rig.presenter.menuOpenings == 0 && rig.presenter.presented.isEmpty, "nothing before the launch checks")
            rig.coordinator.presentPendingFirstRun()
            if presence.isShown {
                #expect(rig.presenter.menuOpenings == 1)
                rig.presenter.closeMenu()
            } else {
                let window = try #require(rig.coordinator.fallbackWindow, "a hidden icon gets the fallback window")
                #expect(rig.presenter.presented == [window])
                window.close()
            }
            rig.presenter.runScheduled()
            #expect(!rig.counters.scopes.isAnyOpen)
            rig.expectNothingShown()
        }
    }

    @Test("a reopen while the first run is up brings it forward")
    func reopenDuringFirstRun() throws {
        let rig = try Rig(presence: shown, firstRunSeen: false)
        rig.coordinator.prepareFirstRun(origin: .person)
        rig.coordinator.presentPendingFirstRun()
        rig.coordinator.handleReopen()
        #expect(rig.presenter.menuOpenings == 0)
        #expect(rig.presenter.broughtForward.first === rig.coordinator.firstRunWindow)
    }
}

@MainActor
@Suite("Opening the status menu from code (ofs-ml8.18)")
struct MenuOpenAttemptTests {
    @Test("an attempt reports the opening once and then the closing; before the deadline only")
    func reportsOnce() {
        var events: [String] = []
        let attempt = MenuOpenAttempt(opened: { events.append("opened \($0)") }, closed: { events.append("closed") })
        attempt.menuDidOpen()
        attempt.menuDidOpen()
        attempt.expire()
        attempt.menuDidClose()
        attempt.menuDidClose()
        #expect(events == ["opened true", "closed"])
    }

    @Test("a menu that never opens is reported once at the deadline, and a late opening is ignored")
    func expires() {
        var events: [String] = []
        let attempt = MenuOpenAttempt(opened: { events.append("opened \($0)") }, closed: { events.append("closed") })
        attempt.expire()
        attempt.menuDidOpen()
        attempt.menuDidClose()
        attempt.expire()
        #expect(events == ["opened false"])
    }

    @Test("the tracker hears the menu's delegate calls and its tracking notifications, and takes the first of each")
    func trackerHearsBoth() async throws {
        let menu = NSMenu(title: "Offstage")
        let other = NSMenu(title: "Other")
        let tracker = MenuOpenTracker()
        tracker.follow(menu)
        defer { tracker.stopFollowing() }
        #expect(menu.delegate === tracker)
        var events: [String] = []
        tracker.attempt = MenuOpenAttempt(opened: { events.append("opened \($0)") }, closed: { events.append("closed") })
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: other)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu)
        try await Task.sleep(for: .milliseconds(50))
        tracker.menuWillOpen(menu)
        #expect(events == ["opened true"], "another menu's tracking is not ours, and the second opening is ignored")
        tracker.menuDidClose(menu)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu)
        try await Task.sleep(for: .milliseconds(50))
        #expect(events == ["opened true", "closed"])
        #expect(tracker.attempt == nil)
    }
}

@MainActor
@Suite("Fallback window and first-run window contents (ofs-ml8.18)")
struct PersonWindowContentTests {
    private func sampleMenu() -> StatusMenu {
        let menu = StatusMenu()
        menu.showSessions([
            SessionMenuRow(title: "Checkout bug", subtitle: "Cart · Shop", badge: .needsYou, toolTip: "shop · 9f3c1a · work"),
            SessionMenuRow(title: "docs · 1a2b3c · default", subtitle: nil, badge: .idle),
        ])
        return menu
    }

    @Test("the fallback window has the menu's items, in order, with subtitles, Settings… and Quit, and no submenu without handlers")
    func fallbackMatchesMenu() {
        let menu = sampleMenu()
        let controller = FallbackMenuWindowController(menu: menu.menu) {}
        let expected = StatusMenuEntry.entries(of: menu.menu)
        #expect(controller.shownEntries() == expected)
        #expect(expected.map(\.title) == ["Sessions", "Checkout bug", "docs · 1a2b3c · default", "", "Pause Agents", "Settings…",
                                          "Quit Offstage"],
                "no name or version, and no control for the icon row (ofs-ml8.29); Pause Agents beside Settings… (ofs-1q4)")
        #expect(expected.contains { $0.title == "Checkout bug" && $0.subtitle == "Needs you · Cart · Shop" && $0.toolTip == nil },
                "a row opening a submenu carries no tooltip (ofs-d7w)")
        #expect(!expected.contains { $0.kind == .submenu }, "the Capabilities submenu left the menu (ofs-ml8.19); a row without handlers opens nothing")
        #expect(!expected.map(\.title).contains("Capabilities"))
        #expect(expected.suffix(4).map(\.title) == ["", "Pause Agents", "Settings…", "Quit Offstage"])
        #expect(expected.suffix(3).allSatisfy { $0.kind == .action })
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }

    @Test("the fallback window follows the menu, and an empty session list shows No sessions as the menu does")
    func fallbackFollowsMenu() {
        let menu = StatusMenu()
        let controller = FallbackMenuWindowController(menu: menu.menu) {}
        #expect(controller.shownEntries().map(\.title).contains(SessionMenuItems.emptyTitle))
        menu.showSessions([SessionMenuRow(title: "Named", subtitle: nil, badge: .driving)])
        controller.update(menu: menu.menu)
        #expect(controller.shownEntries() == StatusMenuEntry.entries(of: menu.menu))
        #expect(!controller.shownEntries().map(\.title).contains(SessionMenuItems.emptyTitle))
    }

    @Test("the fallback window's Settings… and Quit buttons send the menu items' own actions with their key equivalents")
    func fallbackQuitButton() throws {
        // The button sends its item's action through the application object; creating it shows nothing.
        _ = NSApplication.shared
        let menu = StatusMenu()
        var settingsChosen = 0
        var quitChosen = 0
        menu.onSettings = { settingsChosen += 1 }
        menu.onQuit = { quitChosen += 1 }
        let controller = FallbackMenuWindowController(menu: menu.menu) {}
        let quit = try #require(controller.actionButtons.first { $0.title == "Quit Offstage" })
        #expect(quit.keyEquivalent == "q" && quit.keyEquivalentModifierMask == .command)
        let action = try #require(quit.target as? MenuItemAction)
        #expect(action.item.action.map(NSStringFromSelector) == "runClosureAction:", "the person's Quit, which may warn first (ofs-aua)")
        // The button's selector is the action's own method, not NSObject's performSelector: (which would crash).
        #expect(quit.action.map(NSStringFromSelector) == "sendItemAction:")
        #expect(action.responds(to: try #require(quit.action)))
        // A click runs the menu's Quit handler, as choosing the item does; nothing terminates.
        #expect(NSApplication.shared.sendAction(try #require(quit.action), to: quit.target, from: quit))
        #expect(quitChosen == 1)
        let settings = try #require(controller.actionButtons.first { $0.title == "Settings…" })
        #expect(settings.keyEquivalent == "," && settings.keyEquivalentModifierMask == .command)
        #expect(settings.action.map(NSStringFromSelector) == "sendItemAction:")
        let settingsAction = try #require(settings.target as? MenuItemAction)
        #expect(settingsAction.item.action.map(NSStringFromSelector) == "runClosureAction:")
        // As a click does: the button's action to its target, through the application object.
        #expect(NSApplication.shared.sendAction(try #require(settings.action), to: settings.target, from: settings))
        #expect(settingsChosen == 1, "the button opens Settings as the menu item does")
        withExtendedLifetime(menu) {}
    }

    @Test("the fallback window says how to bring the icon back, in System Settings")
    func fallbackNote() {
        #expect(FallbackMenuWindowController.note.contains("System Settings"))
        #expect(FallbackMenuWindowController.note.contains("Menu Bar"))
    }

    @Test("the first run explains every icon state in words, has Skip and Show Menu, and asks for nothing")
    func firstRunContents() throws {
        #expect(Set(FirstRunWindowController.stateLines.map(\.state)) == Set(StatusIconState.allCases))
        let controller = FirstRunWindowController(renderer: nil) { _ in }
        #expect(controller.skipButton.title == "Skip" && controller.skipButton.keyEquivalent == "\u{1b}")
        #expect(controller.showMenuButton.title == "Show Menu" && controller.showMenuButton.keyEquivalent == "\r")
        #expect(FirstRunWindowController.restore.contains("System Settings"))
        let words = ([FirstRunWindowController.restore] + FirstRunWindowController.stateLines.map(\.text)).joined(separator: " ").lowercased()
        #expect(!words.contains("permission") && !words.contains("allow access"))
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }

    @Test("with the glyphs, each state row's icon carries the state's VoiceOver description")
    func firstRunIconLabels() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let assets = root.appendingPathComponent("assets/menubar")
        let outline = try #require(StatusGlyph.load(contentsOf: assets.appendingPathComponent("lucide-spotlight.svg")))
        let filled = try #require(StatusGlyph.load(contentsOf: assets.appendingPathComponent("lucide-extended-spotlight-filled.svg")))
        let controller = FirstRunWindowController(renderer: StatusIconRenderer(outline: outline, filled: filled)) { _ in }
        #expect(controller.stateImageViews.map { $0.accessibilityLabel() ?? "" }
            == FirstRunWindowController.stateLines.map(\.state.accessibilityDescription))
    }

    @Test("both windows lay out to their content: the standard width, a real height, nothing ambiguous")
    func windowsLayOut() {
        let fallback = FallbackMenuWindowController(menu: sampleMenu().menu) {}
        let firstRun = FirstRunWindowController(renderer: nil) { _ in }
        for window in [fallback.window, firstRun.window] {
            guard let content = window.contentView else {
                Issue.record("\(window.title) has no content")
                continue
            }
            content.layoutSubtreeIfNeeded()
            let size = window.contentRect(forFrameRect: window.frame).size
            #expect(size.width == PersonWindowLayout.contentWidth + 2 * PersonWindowLayout.margin, "\(window.title)")
            #expect(size.height > 150, "\(window.title)")
            #expect(!content.hasAmbiguousLayout, "\(window.title)")
            #expect(!window.isVisible && window.windowNumber <= 0, "\(window.title)")
        }
    }

    @Test("the first run reports one outcome, however many ways it is ended")
    func firstRunReportsOnce() {
        var outcomes: [FirstRunRecord.Outcome] = []
        let controller = FirstRunWindowController(renderer: nil) { outcomes.append($0) }
        controller.skip(nil)
        controller.showMenu(nil)
        controller.window.close()
        #expect(outcomes == [.skipped])
    }
}

// MARK: - The status item's dev switch and the restore steps (ofs-wfs)

/// Every label's text in `view`, depth first.
@MainActor
private func labelTexts(in view: NSView) -> [String] {
    var found: [String] = []
    var pending: [NSView] = [view]
    while let next = pending.popLast() {
        if let field = next as? NSTextField { found.append(field.stringValue) }
        pending.append(contentsOf: next.subviews)
    }
    return found
}

/// Log lines, kept in memory.
@MainActor
private final class Lines {
    var all: [String] = []
    var write: @MainActor (String) -> Void { { [unowned self] in self.all.append($0) } }
}

@MainActor
@Suite("Status item dev switch: a reopen counts the icon as hidden, nothing else changes (ofs-wfs)")
struct StatusItemDevSwitchTests {
    @Test("auto passes the app's reading through; hidden marks it forced, with the switch's reason first; no status item stays nil")
    func applies() {
        let devSwitch = StatusItemDevSwitch()
        #expect(devSwitch.mode == .auto)
        #expect(devSwitch.applied(to: shown) == shown)
        #expect(devSwitch.applied(to: hiddenBySystem) == hiddenBySystem)
        #expect(devSwitch.applied(to: nil) == nil)
        devSwitch.set(.hidden, real: shown)
        let forced = devSwitch.applied(to: shown)
        #expect(forced?.forcedHidden == true && forced?.isShown == false)
        #expect(forced?.reasons == [StatusItemDevSwitch.forcedReason])
        #expect(devSwitch.applied(to: hiddenBySystem)?.reasons == [StatusItemDevSwitch.forcedReason] + hiddenBySystem.reasons)
        #expect(devSwitch.applied(to: nil) == nil, "no status item is answered with the fallback window already")
        #expect(forced.map { ReopenResponse.decide(presence: $0, hasOpenPersonWindow: false) }
            == .fallbackWindow(reasons: [StatusItemDevSwitch.forcedReason]))
        devSwitch.set(.auto, real: shown)
        #expect(devSwitch.applied(to: shown) == shown)
    }

    @Test("each change is logged once with the app's own reading; setting the mode in force changes and logs nothing")
    func logsChanges() {
        let lines = Lines()
        let devSwitch = StatusItemDevSwitch(log: lines.write)
        #expect(!devSwitch.set(.auto, real: shown))
        #expect(lines.all.isEmpty)
        #expect(devSwitch.set(.hidden, real: shown))
        #expect(!devSwitch.set(.hidden, real: shown))
        #expect(devSwitch.set(.auto, real: hiddenBySystem))
        #expect(devSwitch.set(.hidden, real: nil))
        #expect(lines.all == [
            "status item: counted as hidden by the dev switch from now on; a reopen shows the fallback window (the app's own reading: shown)",
            "status item: the dev switch is off; a reopen follows the app's own reading again (hidden: \(hiddenBySystem.reasons[0]))",
            "status item: counted as hidden by the dev switch from now on; a reopen shows the fallback window (the app's own reading: hidden: there is no status item)",
        ])
    }

    @Test("a forced presence encodes its mark; the app's own reading keeps its keys, and both round-trip")
    func encodes() throws {
        let forced = shown.forcedToHidden()
        let object = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(forced)) as? [String: Any])
        #expect(object["forcedHidden"] as? Bool == true && object["isShown"] as? Bool == false)
        #expect(try JSONDecoder().decode(StatusItemPresence.self, from: JSONEncoder().encode(forced)) == forced)
        let plain = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(shown)) as? [String: Any])
        #expect(plain["forcedHidden"] == nil)
        #expect(try JSONDecoder().decode(StatusItemPresence.self, from: JSONEncoder().encode(shown)) == shown)
    }

    @Test("with the icon really shown, hidden makes a reopen show the fallback window and never try the menu; auto opens the menu again")
    func reopenFollowsSwitch() throws {
        let store = FirstRunStore(stateDirectory: try scratchState())
        try store.record(.skipped)
        let counters = HostCounters()
        let presenter = StandInPresenter()
        let menu = StatusMenu()
        let lines = Lines()
        let devSwitch = StatusItemDevSwitch()
        let coordinator = PersonWindowCoordinator(
            counters: counters, presenter: presenter, statusMenu: .init(presence: { shown }, menu: { menu.menu }),
            firstRunStore: store, iconRenderer: nil, statusItemDevSwitch: devSwitch, log: lines.write)

        devSwitch.set(.hidden, real: shown)
        coordinator.handleReopen()
        #expect(presenter.menuOpenings == 0, "the menu is not tried")
        let window = try #require(coordinator.fallbackWindow)
        #expect(presenter.presented.count == 1 && presenter.presented.first === window)
        #expect(counters.isPersonWindow(window))
        #expect(lines.all.contains("reopen: the icon is not in the menu bar (\(StatusItemDevSwitch.forcedReason)); showing the fallback window"))
        // The window has the menu's Settings… and Quit buttons and no pull-down (ofs-ml8.19, item 9).
        var views: [NSView] = [try #require(window.contentView)]
        var buttons: [NSButton] = []
        while let view = views.popLast() {
            if let button = view as? NSButton { buttons.append(button) }
            views.append(contentsOf: view.subviews)
        }
        #expect(Set(buttons.map(\.title)).isSuperset(of: ["Settings…", "Quit Offstage"]), "\(buttons.map(\.title))")
        #expect(!buttons.contains { $0 is NSPopUpButton }, "no pull-down")
        for presented in presenter.presented + presenter.broughtForward {
            #expect(!presented.isVisible && presented.windowNumber <= 0, "the window reached the window server")
        }
        window.close()
        presenter.runScheduled()
        #expect(coordinator.fallbackWindow == nil && !counters.scopes.isOpen(.humanReveal))

        devSwitch.set(.auto, real: shown)
        coordinator.handleReopen()
        #expect(presenter.menuOpenings == 1, "auto follows the app's own reading: the menu opens")
        #expect(presenter.presented.count == 1, "no second window")
        presenter.closeMenu()
        presenter.runScheduled()
        #expect(!counters.scopes.isOpen(.humanReveal))
        withExtendedLifetime(menu) {}
    }

    @Test("a person's first launch after the first run follows the switch too: the fallback window, not the menu")
    func launchFollowsSwitch() throws {
        let store = FirstRunStore(stateDirectory: try scratchState())
        try store.record(.finished)
        let presenter = StandInPresenter()
        let menu = StatusMenu()
        let devSwitch = StatusItemDevSwitch()
        devSwitch.set(.hidden, real: shown)
        let coordinator = PersonWindowCoordinator(
            counters: HostCounters(), presenter: presenter, statusMenu: .init(presence: { shown }, menu: { menu.menu }),
            firstRunStore: store, iconRenderer: nil, statusItemDevSwitch: devSwitch)
        #expect(coordinator.prepareFirstRun(origin: .person) != .show)
        coordinator.presentPendingFirstRun()
        #expect(presenter.menuOpenings == 0 && coordinator.fallbackWindow != nil)
        coordinator.fallbackWindow?.close()
        withExtendedLifetime(menu) {}
    }
}

@MainActor
@Suite("Restore steps name only what macOS 27 shows (ofs-wfs)")
struct RestoreStepsTests {
    @Test("the steps name System Settings' Menu Bar pane and its Menu Bar Controls… button, with Apple's ellipsis, and never the macOS 26 list")
    func wording() {
        let steps = MenuBarIconHelp.restoreSteps
        #expect(steps.contains("System Settings") && steps.contains("choose Menu Bar,"))
        #expect(steps.contains("Menu Bar Controls\u{2026}"), "the button's label ends in the ellipsis character, as System Settings writes it")
        #expect(!steps.contains("Menu Bar Controls..."))
        #expect(steps.contains("if it is listed"), "true whether or not Offstage is in the sheet")
        let every = [MenuBarIconHelp.restoreSteps, MenuBarIconHelp.crowdedBar, MenuBarIconHelp.hiddenMenuBar, MenuBarIconHelp.reopen]
        for text in every {
            #expect(!text.contains("Allow in the Menu Bar"), "\(text)")
            #expect(!text.localizedCaseInsensitiveContains("drag"), "Offstage does not allow its item to be dragged off: \(text)")
        }
        #expect(MenuBarIconHelp.crowdedBar.contains("arrow"))
    }

    @Test("the fallback window shows the restore steps and the crowded bar note under its heading")
    func fallbackShowsSteps() throws {
        let controller = FallbackMenuWindowController(menu: StatusMenu().menu) {}
        let shown = labelTexts(in: try #require(controller.window.contentView))
        #expect(shown.contains(FallbackMenuWindowController.heading))
        let note = try #require(shown.first { $0.hasPrefix("Here is its menu.") })
        #expect(note == FallbackMenuWindowController.note)
        #expect(note.contains(MenuBarIconHelp.restoreSteps) && note.contains(MenuBarIconHelp.crowdedBar))
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }

    @Test("the first run's help popover shows the restore steps, the crowded bar, the hidden menu bar and the reopen")
    func firstRunHelpShowsSteps() {
        let controller = FirstRunWindowController(renderer: nil) { _ in }
        var presented = 0
        controller.presentHelp = { _, _ in presented += 1 }
        controller.showHelp(controller.helpButton)
        #expect(presented == 1)
        let body = controller.helpTexts.last ?? ""
        for part in [MenuBarIconHelp.restoreSteps, MenuBarIconHelp.crowdedBar, MenuBarIconHelp.hiddenMenuBar, MenuBarIconHelp.reopen] {
            #expect(body.contains(part), "\(part)")
        }
        #expect(!controller.window.isVisible && controller.window.windowNumber <= 0)
    }
}

@Suite("A press in the status menu opens the person span like a click (ofs-87b)")
struct MenuPressAttributionTests {
    @MainActor
    private func turnRunLoop(until done: () -> Bool) {
        for _ in 0..<100 where !done() {
            _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
    }

    @Test("VoiceOver's accessibility press on the gear opens the span before the menu ends, so what follows is attributed, and the span closes after the action")
    @MainActor
    func accessibilityPressOnTheGear() throws {
        _ = NSApplication.shared
        let rig = try Rig(presence: shown)
        rig.menu.beginPersonAction = { rig.coordinator.beginPersonAction() }
        var chosen = 0
        rig.menu.onSettings = { chosen += 1 }
        let gear = try #require(rig.menu.actionRow.controls.first { $0.action == .settings }?.button)
        #expect(gear is ActionRowButton)
        #expect(rig.counters.scopes.isOpen(.humanReveal) == false)
        // The press VoiceOver sends: no mouse event, the button's accessibility action.
        #expect(gear.accessibilityPerformPress())
        #expect(rig.counters.scopes.isOpen(.humanReveal), "the span opened at the press")
        #expect(!rig.coordinator.isIdle)
        // What the press causes before the action runs is the person's: an activation and a frontmost change.
        rig.counters.countActivation()
        rig.counters.countFrontmostChange()
        #expect(chosen == 0, "the action waits for the menu's tracking to end")
        turnRunLoop { chosen > 0 }
        #expect(chosen == 1)
        let snapshot = rig.counters.snapshot()
        #expect(snapshot.activations == 0 && snapshot.frontmostChanges == 0)
        #expect(snapshot.attributedActivations == 1 && snapshot.attributedFrontmostChanges == 1)
        // The press lets go on the next turn of the queue; the span closes a grace later.
        rig.presenter.runScheduled()
        #expect(rig.coordinator.isIdle)
        #expect(!rig.counters.scopes.isOpen(.humanReveal))
        rig.expectNothingShown()
    }

    @Test("an activation just before the press is re-filed as attributed, as for a click")
    @MainActor
    func activationBeforeThePress() throws {
        _ = NSApplication.shared
        let rig = try Rig(presence: shown)
        rig.menu.beginPersonAction = { rig.coordinator.beginPersonAction() }
        rig.counters.countActivation()
        #expect(rig.counters.snapshot().activations == 1)
        let gear = try #require(rig.menu.actionRow.controls.first { $0.action == .settings }?.button)
        #expect(gear.accessibilityPerformPress())
        let snapshot = rig.counters.snapshot()
        #expect(snapshot.activations == 0 && snapshot.attributedActivations == 1)
        rig.presenter.runScheduled()
    }

    @Test("the plain Settings and Quit items VoiceOver shows open the span around their action")
    @MainActor
    func plainItems() throws {
        _ = NSApplication.shared
        let rig = try Rig(presence: shown)
        rig.menu.beginPersonAction = { rig.coordinator.beginPersonAction() }
        rig.menu.showPlainItems(true)
        var spanOpenDuring: [Bool] = []
        rig.menu.onSettings = { spanOpenDuring.append(rig.counters.scopes.isOpen(.humanReveal)) }
        rig.menu.onQuit = { spanOpenDuring.append(rig.counters.scopes.isOpen(.humanReveal)) }
        for item in [rig.menu.settingsItem, rig.menu.quitItem] {
            let index = rig.menu.menu.index(of: item)
            rig.menu.menu.performActionForItem(at: index)
        }
        #expect(spanOpenDuring == [true, true])
        rig.presenter.runScheduled()
        #expect(rig.coordinator.isIdle && !rig.counters.scopes.isOpen(.humanReveal))
    }
}
