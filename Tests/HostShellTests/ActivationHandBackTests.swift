import Darwin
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
        var activated: [pid_t] = []
        var deactivations = 0

        var system: ActivationHandBack.System {
            ActivationHandBack.System(
                isActive: { [unowned self] in active },
                frontmost: { [unowned self] in front },
                ownProcess: Self.own,
                activate: { [unowned self] process in
                    guard !refuses.contains(process) else { return false }
                    activated.append(process)
                    active = false
                    front = process
                    return true
                },
                deactivate: { [unowned self] in
                    deactivations += 1
                    active = false
                })
        }

        /// What `NSApp.activate()` does after `willActivate`.
        func offstageActivates() {
            active = true
            front = Self.own
        }
    }

    @Test("the app that was frontmost when Offstage came forward gets activation back when the window closes")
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
