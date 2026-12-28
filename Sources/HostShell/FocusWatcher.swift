import AppKit
import SPIGuard

/// Counts activations, deactivations and frontmost changes to Offstage.
///
/// A frontmost change counts when Offstage itself, or a process it is responsible for, becomes frontmost (ofs-jx1).
/// Another app becoming frontmost never counts, during an agent action too: Offstage opens no other app (no page can hand
/// a URL to Launch Services, and the app calls `NSWorkspace` open nowhere), so such a change is the user switching apps,
/// or a 1Password or permission prompt in its own app; the e2e harness logs those.
///
/// Inside a person-initiated span (`.humanReveal`) `HostCounters` files each of these events as attributed instead
/// (ofs-ml8.18).
@MainActor
final class FocusWatcher: CounterWatcher {
    private unowned let counters: HostCounters
    private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    /// The process responsible for a pid (`SPIProcesses.responsibleProcess`), or nil when it cannot be read; a seam for
    /// tests.
    var responsibleProcess: (pid_t) -> pid_t? = { try? SPIProcesses.responsibleProcess(for: $0) }

    init(counters: HostCounters) {
        self.counters = counters
    }

    func start() {
        observe(NotificationCenter.default, NSApplication.didBecomeActiveNotification) { watcher, _ in
            watcher.counters.countActivation()
        }
        observe(NotificationCenter.default, NSApplication.didResignActiveNotification) { watcher, _ in
            watcher.counters.countDeactivation()
        }
        observe(NSWorkspace.shared.notificationCenter, NSWorkspace.didActivateApplicationNotification) { watcher, processID in
            watcher.recordFrontmostChange(toProcess: processID)
        }
    }

    func stop() {
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name,
        handler: @escaping @MainActor (FocusWatcher, pid_t?) -> Void
    ) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            // Notification is not Sendable; the one thing the handlers need from it is the process.
            let application = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let processID = application?.processIdentifier
            MainActor.assumeIsolated { if let self { handler(self, processID) } }
        }
        observers.append((center, token))
    }

    func recordFrontmostChange(toProcess processID: pid_t?) {
        guard let processID, processID > 0 else { return }
        let ownProcess = ProcessInfo.processInfo.processIdentifier
        if processID == ownProcess || responsibleProcess(processID) == ownProcess { counters.countFrontmostChange() }
    }
}
