import AppKit

/// Gives activation back to the app the person was using when Offstage came forward for them (ofs-ml8.15).
///
/// `NSApp.deactivate()` alone leaves the choice to the system, which can leave no app active: the person closes a reveal
/// window and their keystrokes go to an app with no window on screen. So the app that was frontmost when Offstage
/// activated for the person is remembered, and when the last of the person's windows closes it gets activation back
/// through cooperative activation (`NSRunningApplication.activate(from:options:)`, which succeeds only because Offstage is
/// the active app handing it over). When that app has quit, or will not take activation, Offstage deactivates as before.
/// Only an app the person was using is ever activated, and only at the moment Offstage gives up activation it had for
/// them.
///
/// **The check after a hand-back** (ofs-4k2). Cooperative activation can bring the person's app forward while AppKit
/// still counts Offstage as the active app: no resign arrives, so the counters see no deactivation, and the next
/// `NSApp.activate()` (Settings from the status menu) changes nothing AppKit reports, so no activation is counted either.
/// So `settleCheck` after a hand-back that was accepted, the hand-back looks again; when Offstage still reports itself
/// active, it deactivates, which brings AppKit into line (its resign then falls in the person's span, which stays open
/// `PersonWindowCoordinator.leaveGrace` after the hand-back). Anything that activates Offstage for the person in
/// between (`willActivate`), or a later hand-back, calls the check off.
@MainActor
public final class ActivationHandBack {
    /// What the hand-back reads and does; `appKit` in the app, a stand-in in tests.
    public struct System {
        /// Whether Offstage is the active app.
        public var isActive: @MainActor () -> Bool
        /// The process of the frontmost app, or nil when there is none.
        public var frontmost: @MainActor () -> pid_t?
        /// Offstage's own process.
        public var ownProcess: pid_t
        /// Hands activation to the app with that process; false when it is gone or does not take it.
        public var activate: @MainActor (pid_t) -> Bool
        /// Gives up activation and lets the system choose.
        public var deactivate: @MainActor () -> Void
        /// Runs the body on the main actor after the delay: the check after a hand-back.
        public var schedule: @MainActor (Duration, @escaping @MainActor () -> Void) -> Void

        public init(isActive: @escaping @MainActor () -> Bool, frontmost: @escaping @MainActor () -> pid_t?, ownProcess: pid_t,
                    activate: @escaping @MainActor (pid_t) -> Bool, deactivate: @escaping @MainActor () -> Void,
                    schedule: @escaping @MainActor (Duration, @escaping @MainActor () -> Void) -> Void = System.mainQueue) {
            self.isActive = isActive
            self.frontmost = frontmost
            self.ownProcess = ownProcess
            self.activate = activate
            self.deactivate = deactivate
            self.schedule = schedule
        }

        /// Runs `body` on the main queue after `delay`.
        public static func mainQueue(_ delay: Duration, _ body: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay.timeInterval) {
                MainActor.assumeIsolated { body() }
            }
        }

        public static var appKit: System {
            System(
                isActive: { NSApp.isActive },
                frontmost: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
                ownProcess: ProcessInfo.processInfo.processIdentifier,
                activate: { process in
                    guard let app = NSRunningApplication(processIdentifier: process), !app.isTerminated else { return false }
                    return app.activate(from: NSRunningApplication.current, options: [])
                },
                deactivate: { NSApp.deactivate() })
        }
    }

    /// How long after an accepted hand-back the hand-back looks again whether AppKit still counts Offstage as active. Well
    /// inside `PersonWindowCoordinator.leaveGrace`, so a resign it brings is the person's.
    public static let settleCheck: Duration = .milliseconds(250)

    private let system: System
    /// The app to give activation back to, or nil.
    public private(set) var previous: pid_t?
    /// Bumped by `willActivate` and by each hand-back: a check from an earlier hand-back does nothing.
    private var generation = 0

    public init(system: System = .appKit) {
        self.system = system
    }

    /// Call just before Offstage activates for the person. Remembers the frontmost app when Offstage is not already active;
    /// while it is (a second window, or one brought forward), the app remembered first is kept. When AppKit counts Offstage
    /// active but another app is frontmost and none is remembered (a hand-back AppKit has not seen yet), that app is
    /// remembered. Calls off the check after a hand-back.
    public func willActivate() {
        generation += 1
        guard let front = system.frontmost(), front != system.ownProcess, previous == nil || !system.isActive() else { return }
        previous = front
    }

    /// Call when the last of the person's windows has closed. When Offstage is active, the remembered app gets activation
    /// back; when there is none, or it does not take it, Offstage deactivates. Forgets the app either way. After a hand-back
    /// the remembered app accepted, `settleCheck` later, Offstage deactivates if AppKit still counts it active.
    public func handBack() {
        generation += 1
        defer { previous = nil }
        guard system.isActive() else { return }
        if let previous, previous != system.ownProcess, system.activate(previous) {
            let handed = generation
            system.schedule(Self.settleCheck) { [weak self] in
                guard let self, self.generation == handed, self.system.isActive() else { return }
                self.system.deactivate()
            }
            return
        }
        system.deactivate()
    }
}
