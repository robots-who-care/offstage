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

        public init(isActive: @escaping @MainActor () -> Bool, frontmost: @escaping @MainActor () -> pid_t?, ownProcess: pid_t,
                    activate: @escaping @MainActor (pid_t) -> Bool, deactivate: @escaping @MainActor () -> Void) {
            self.isActive = isActive
            self.frontmost = frontmost
            self.ownProcess = ownProcess
            self.activate = activate
            self.deactivate = deactivate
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

    private let system: System
    /// The app to give activation back to, or nil.
    public private(set) var previous: pid_t?

    public init(system: System = .appKit) {
        self.system = system
    }

    /// Call just before Offstage activates for the person. Remembers the frontmost app when Offstage is not already active;
    /// while it is (a second window, or one brought forward), the app remembered first is kept.
    public func willActivate() {
        guard !system.isActive(), let front = system.frontmost(), front != system.ownProcess else { return }
        previous = front
    }

    /// Call when the last of the person's windows has closed. When Offstage is active, the remembered app gets activation
    /// back; when there is none, or it does not take it, Offstage deactivates. Forgets the app either way.
    public func handBack() {
        defer { previous = nil }
        guard system.isActive() else { return }
        if let previous, previous != system.ownProcess, system.activate(previous) { return }
        system.deactivate()
    }
}
