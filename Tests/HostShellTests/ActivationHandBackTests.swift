import AppKit
import Darwin
import Foundation
import Testing
@testable import HostShell

/// The hand-back's choices over a stand-in system: nothing here activates or deactivates a real app (ofs-ml8.15).
@MainActor
@Suite("Giving activation back to the app the person was using")
struct ActivationHandBackTests {
    /// A stand-in for the window server: which app is frontmost, whether Offstage is active, and what was asked.
    @MainActor
    final class Stand {
        static let own: pid_t = 100
        var active = false
        var front: pid_t? = 200
        var refuses: Set<pid_t> = []
        /// An accepted hand-back brings the app forward but leaves AppKit counting Offstage active (ofs-4k2).
        var leavesActive = false
        var activated: [pid_t] = []
        var deactivations = 0
        var scheduled: [(delay: Duration, body: @MainActor () -> Void)] = []

        var system: ActivationHandBack.System {
            ActivationHandBack.System(
                isActive: { [unowned self] in active },
                frontmost: { [unowned self] in front },
                ownProcess: Self.own,
                activate: { [unowned self] process in
                    guard !refuses.contains(process) else { return false }
                    activated.append(process)
                    if !leavesActive { active = false }
                    front = process
                    return true
                },
                deactivate: { [unowned self] in
                    deactivations += 1
                    active = false
                },
                schedule: { [unowned self] delay, body in scheduled.append((delay, body)) })
        }

        /// Runs what was scheduled, in order.
        func runScheduled() {
            let due = scheduled
            scheduled = []
            due.forEach { $0.body() }
        }

        /// What `NSApp.activate()` does after `willActivate`.
        func offstageActivates() {
            active = true
            front = Self.own
        }
    }

    @Test("the app that was frontmost when Offstage came forward gets activation back when the window closes; the check after it finds Offstage inactive and does nothing")
    func handsBackToPrevious() {
        let stand = Stand()
        let handBack = ActivationHandBack(system: stand.system)
        handBack.willActivate()
        stand.offstageActivates()
        #expect(handBack.previous == 200)
        handBack.handBack()
        #expect(stand.activated == [200])
        #expect(stand.deactivations == 0)
        #expect(handBack.previous == nil, "forgotten after the hand-back")
        #expect(stand.scheduled.map(\.delay) == [ActivationHandBack.settleCheck] && ActivationHandBack.settleCheck < PersonWindowCoordinator.leaveGrace)
        stand.runScheduled()
        #expect(stand.deactivations == 0)
    }

    @Test("a hand-back the app accepted while AppKit still counts Offstage active: the check deactivates Offstage once (ofs-4k2)")
    func checkDeactivatesWhenStillActive() {
        let stand = Stand()
        stand.leavesActive = true
        let handBack = ActivationHandBack(system: stand.system)
        handBack.willActivate()
        stand.offstageActivates()
        handBack.handBack()
        #expect(stand.activated == [200] && stand.front == 200)
        #expect(stand.active && stand.deactivations == 0, "nothing more until the check")
        stand.runScheduled()
        #expect(!stand.active && stand.deactivations == 1)
        #expect(stand.activated == [200], "the check activates nothing")
    }

    @Test("Offstage coming forward for the person before the check, or a later hand-back, calls the check off; meanwhile the app in front is remembered (ofs-4k2)")
    func checkCalledOff() {
        let stand = Stand()
        stand.leavesActive = true
        let handBack = ActivationHandBack(system: stand.system)
        handBack.willActivate()
        stand.offstageActivates()
        handBack.handBack()
        // The person opens another window at once: AppKit still counts Offstage active, the person's app is in front.
        handBack.willActivate()
        #expect(handBack.previous == 200, "the app in front is remembered although AppKit counts Offstage active")
        stand.runScheduled()
        #expect(stand.active && stand.deactivations == 0, "the check was called off")
        // That window closes: its own hand-back and check.
        stand.offstageActivates()
        handBack.handBack()
        handBack.handBack()
        #expect(stand.scheduled.count == 1, "the second hand-back, with Offstage still active and nothing remembered, deactivated at once")
        #expect(stand.deactivations == 1 && !stand.active)
        stand.runScheduled()
        #expect(stand.deactivations == 1, "the first hand-back's check does nothing after a later hand-back")
    }

    @Test("a second window, or one brought forward while Offstage is active, keeps the app remembered first")
    func keepsFirstWhileActive() {
        let stand = Stand()
        let handBack = ActivationHandBack(system: stand.system)
        handBack.willActivate()
        stand.offstageActivates()
        handBack.willActivate()
        stand.offstageActivates()
        #expect(handBack.previous == 200, "Offstage itself is never remembered")
        handBack.handBack()
        #expect(stand.activated == [200])
    }

    @Test("when the remembered app has quit or will not take activation, Offstage deactivates as before")
    func fallsBackToDeactivate() {
        let stand = Stand()
        let handBack = ActivationHandBack(system: stand.system)
        handBack.willActivate()
        stand.offstageActivates()
        stand.refuses = [200]
        handBack.handBack()
        #expect(stand.activated.isEmpty)
        #expect(stand.deactivations == 1)
    }

    @Test("with no app frontmost before, Offstage deactivates")
    func noPreviousApp() {
        let stand = Stand()
        stand.front = nil
        let handBack = ActivationHandBack(system: stand.system)
        handBack.willActivate()
        stand.offstageActivates()
        handBack.handBack()
        #expect(stand.activated.isEmpty)
        #expect(stand.deactivations == 1)
    }

    @Test("when Offstage is no longer active (the person switched away), nothing is activated or deactivated")
    func notActiveDoesNothing() {
        let stand = Stand()
        let handBack = ActivationHandBack(system: stand.system)
        handBack.willActivate()
        stand.offstageActivates()
        stand.active = false
        stand.front = 300
        handBack.handBack()
        #expect(stand.activated.isEmpty && stand.deactivations == 0)
        #expect(handBack.previous == nil)
        // The next time Offstage comes forward, the app in front then is the one remembered.
        handBack.willActivate()
        #expect(handBack.previous == 300)
    }
}

/// The hand-back path in the counters (ofs-4k2): the coordinator, a presenter that activates and hands back through a real
/// `ActivationHandBack`, and a stand-in for AppKit and the window server that tells the counters what `FocusWatcher`
/// would hear. Nothing here activates, deactivates or shows anything real; the windows are never ordered in.
@MainActor
@Suite("The hand-back path in the counters")
struct HandBackCountingTests {
    /// AppKit's view of Offstage (`NSApp.isActive`, and the notifications it posts) and the window server's frontmost
    /// app, on one clock that the test advances.
    @MainActor
    final class AppKitStandIn {
        static let own: pid_t = 100
        static let person: pid_t = 200
        let counters: HostCounters
        /// What `NSApp.isActive` answers.
        private(set) var isActive = false
        /// The frontmost app, as the window server has it.
        private(set) var front: pid_t? = person
        /// An accepted hand-back brings the person's app forward but posts no resign and leaves AppKit counting Offstage
        /// active: the sitting's case.
        var handBackLeavesActive = false
        private(set) var deactivateCalls = 0
        private var now: Duration = .zero
        private var timeline: [(due: Duration, order: Int, body: @MainActor () -> Void)] = []
        private var order = 0

        init(counters: HostCounters) {
            self.counters = counters
        }

        var system: ActivationHandBack.System {
            ActivationHandBack.System(
                isActive: { [unowned self] in isActive },
                frontmost: { [unowned self] in front },
                ownProcess: Self.own,
                activate: { [unowned self] process in
                    front = process
                    if !handBackLeavesActive { resign() }
                    return true
                },
                deactivate: { [unowned self] in
                    deactivateCalls += 1
                    resign()
                    if front == Self.own { front = Self.person }
                },
                schedule: { [unowned self] delay, body in schedule(after: delay, body) })
        }

        /// `NSApp.activate()`: while AppKit counts Offstage active it changes nothing; otherwise Offstage becomes active
        /// (`didBecomeActive`) and frontmost (`didActivateApplication` for Offstage).
        func activate() {
            guard !isActive else { return }
            isActive = true
            counters.countActivation()
            if front != Self.own {
                front = Self.own
                counters.countFrontmostChange()
            }
        }

        /// AppKit's resign (`didResignActive`).
        private func resign() {
            guard isActive else { return }
            isActive = false
            counters.countDeactivation()
        }

        func schedule(after delay: Duration, _ body: @escaping @MainActor () -> Void) {
            order += 1
            timeline.append((now + delay, order, body))
        }

        /// Moves the clock on by `span`, running what falls due in time order.
        func advance(by span: Duration) {
            let end = now + span
            while let next = timeline.filter({ $0.due <= end }).min(by: { ($0.due, $0.order) < ($1.due, $1.order) }) {
                timeline.removeAll { $0.order == next.order }
                now = next.due
                next.body()
            }
            now = end
        }
    }

    /// Activates for the person and hands back as `AppKitPersonPresenter` does, over the stand-in.
    @MainActor
    final class Presenter: PersonWindowPresenting {
        let stand: AppKitStandIn
        let handBack: ActivationHandBack

        init(stand: AppKitStandIn) {
            self.stand = stand
            handBack = ActivationHandBack(system: stand.system)
        }

        func openStatusMenu(deadline: Duration, highlighting: NSUserInterfaceItemIdentifier?, opened: @escaping @MainActor (Bool) -> Void,
                            closed: @escaping @MainActor () -> Void) {
            opened(false)
        }

        func present(_ window: NSWindow) {
            handBack.willActivate()
            stand.activate()
        }

        func bringForward(_ window: NSWindow) {
            present(window)
        }

        func yieldActivation() {
            handBack.handBack()
        }

        func schedule(after delay: Duration, _ body: @escaping @MainActor () -> Void) {
            stand.schedule(after: delay, body)
        }
    }

    @MainActor
    private struct Rig {
        let counters = HostCounters()
        let stand: AppKitStandIn
        let presenter: Presenter
        let coordinator: PersonWindowCoordinator

        init(handBackLeavesActive: Bool) throws {
            let base = FileManager.default.temporaryDirectory.appending(path: "offstage-hand-back-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let state = StateDirectory(root: base.appending(path: "Offstage", directoryHint: .isDirectory))
            try state.prepare()
            let firstRun = FirstRunStore(stateDirectory: state)
            try firstRun.record(.skipped)
            stand = AppKitStandIn(counters: counters)
            stand.handBackLeavesActive = handBackLeavesActive
            presenter = Presenter(stand: stand)
            coordinator = PersonWindowCoordinator(
                counters: counters, presenter: presenter, statusMenu: .init(presence: { nil }, menu: { nil }),
                firstRunStore: firstRun, iconRenderer: nil,
                settings: SettingsWindowSource(store: SettingsStore(stateDirectory: state), profiles: nil, capabilityRows: { [] }))
        }

        /// The person closes the Settings window.
        func closeSettings() throws {
            let window = try #require(coordinator.settingsWindow)
            window.close()
            #expect(coordinator.settingsWindow == nil)
            #expect(window.windowNumber <= 0, "the window reached the window server")
        }
    }

    @Test("a hand-back AppKit does not see: the check deactivates Offstage inside the person's span, so one attributed deactivation is counted, and Settings from the menu then counts one attributed activation (ofs-4k2)")
    func staleActiveHandBack() throws {
        let rig = try Rig(handBackLeavesActive: true)
        rig.coordinator.showSettings()
        var counts = rig.counters.snapshot()
        #expect(counts.attributedActivations == 1 && counts.attributedFrontmostChanges == 1)
        #expect(rig.stand.isActive && rig.presenter.handBack.previous == AppKitStandIn.person)
        try rig.closeSettings()
        // The person's app is in front, but AppKit still counts Offstage active and has posted no resign.
        #expect(rig.stand.front == AppKitStandIn.person && rig.stand.isActive)
        #expect(rig.counters.snapshot().attributedDeactivations == 0)
        rig.stand.advance(by: ActivationHandBack.settleCheck)
        #expect(!rig.stand.isActive && rig.stand.deactivateCalls == 1, "status would show the app inactive")
        counts = rig.counters.snapshot()
        #expect(counts.attributedDeactivations == 1 && counts.deactivations == 0, "the resign is the person's")
        #expect(rig.counters.scopes.isOpen(.humanReveal), "the span outlasts the check")
        rig.stand.advance(by: PersonWindowCoordinator.leaveGrace)
        #expect(!rig.counters.scopes.isOpen(.humanReveal))

        // Settings from the status menu again: AppKit activates, and the person's app is remembered again.
        rig.coordinator.showSettings()
        counts = rig.counters.snapshot()
        #expect(counts.attributedActivations == 2 && counts.attributedFrontmostChanges == 2)
        #expect(rig.stand.isActive && rig.presenter.handBack.previous == AppKitStandIn.person)
        try rig.closeSettings()
        rig.stand.advance(by: .seconds(2))
        counts = rig.counters.snapshot()
        #expect(counts.attributedDeactivations == 2 && !rig.stand.isActive)
        #expect(counts.activations == 0 && counts.frontmostChanges == 0 && counts.deactivations == 0, "nothing counted as unattributed")
    }

    @Test("a hand-back AppKit sees: the resign comes with it, the check does nothing, and the counts are the same")
    func handBackThatTook() throws {
        let rig = try Rig(handBackLeavesActive: false)
        rig.coordinator.showSettings()
        try rig.closeSettings()
        #expect(!rig.stand.isActive && rig.stand.front == AppKitStandIn.person)
        #expect(rig.counters.snapshot().attributedDeactivations == 1)
        rig.stand.advance(by: .seconds(2))
        #expect(rig.stand.deactivateCalls == 0, "the check found Offstage inactive")
        rig.coordinator.showSettings()
        try rig.closeSettings()
        rig.stand.advance(by: .seconds(2))
        let counts = rig.counters.snapshot()
        #expect(counts.attributedActivations == 2 && counts.attributedDeactivations == 2 && counts.attributedFrontmostChanges == 2)
        #expect(counts.activations == 0 && counts.frontmostChanges == 0 && counts.deactivations == 0)
        #expect(rig.stand.deactivateCalls == 0)
    }
}
