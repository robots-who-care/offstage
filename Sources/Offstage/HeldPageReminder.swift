import Foundation
import HostShell
import OSLog

/// One reminder per reveal that the agent is waiting for a page the person holds (ofs-ml8.4; docs/architecture.md, "The
/// human lease"): a page left open behind other windows is flagged in its menu row, and by one notification once the
/// window has been unfocused for `unfocusedDelay` (5 minutes) while the agent waits for it.
///
/// - **The agent waits** from its first action refused while the person holds the page (`agentWaiting`, from the reveal's
///   lease), or from the moment the person took over a `request_human` handoff, whose call waits with no limit once they
///   have the page.
/// - **Due** at the later of the window losing its focus and the agent beginning to wait, plus `unfocusedDelay`, while the
///   window stays unfocused: the window coming back into focus cancels it, and losing it again starts the count again.
/// - **Once per reveal.** A posted reminder is not posted again for the same reveal, and it is withdrawn when the reveal
///   ends (the page handed back, the window closed).
/// - **Silent in test runs.** Nothing is posted while the test runs' opt-out holds or the notification permission is not
///   given (`Seams.mayPost`); the reminder is then counted as withheld and not tried again for the reveal.
///
/// The only timer is one sleep per reveal while a reminder is due; an idle app has none.
@MainActor
final class HeldPageReminder {
    /// How long the window must be unfocused, after the agent began to wait, before the reminder posts.
    static let unfocusedDelay: Duration = .seconds(300)
    /// The notification's body.
    static let body = "The agent is waiting for its page."
    /// The category a Show Session action belongs to (registered with the other categories by the notification center).
    static let categoryIdentifier = "offstage.held-page"

    /// The notification identifier of a session's reminder.
    static func identifier(_ claudeSessionID: String) -> String { "offstage.held-page.\(claudeSessionID)" }

    /// What the reminder asks of the clock, the notification center and the menu; tests pass a stepping clock and stand-ins.
    struct Seams {
        /// The clock the delay is measured on.
        var now: @MainActor () -> ContinuousClock.Instant = { .now }
        /// Runs `body` once after `delay`; the returned closure cancels it.
        var schedule: @MainActor (_ delay: Duration, _ body: @escaping @MainActor () -> Void) -> (@MainActor () -> Void) =
            HeldPageReminder.sleepThen
        /// Whether a notification may be posted now: a center exists, the permission is given, and the test runs' opt-out
        /// is off.
        var mayPost: @MainActor () -> Bool
        /// Posts the notification (the system's center).
        var post: @MainActor (_ notification: PersonNotification) -> Void
        /// Takes a posted notification away.
        var withdraw: @MainActor (_ id: String) -> Void
        /// The session's name as its menu row shows it, for the title.
        var title: @MainActor (_ claudeSessionID: String) -> String
    }

    /// What became of a reveal's reminder, for tests and the log.
    enum Outcome: String, Equatable {
        case pending, posted, withheld
    }

    private struct Reveal {
        var unfocusedSince: ContinuousClock.Instant?
        var agentWaitingSince: ContinuousClock.Instant?
        var outcome: Outcome = .pending
        var cancel: (@MainActor () -> Void)?
    }

    private let seams: Seams
    private let log: @MainActor (String) -> Void
    private var reveals: [String: Reveal] = [:]

    init(seams: Seams, log: @escaping @MainActor (String) -> Void = { HostLog.host.notice("\($0, privacy: .public)") }) {
        self.seams = seams
        self.log = log
    }

    /// The reminder's state for a revealed session; nil when the session is not revealed.
    func outcome(of claudeSessionID: String) -> Outcome? { reveals[claudeSessionID]?.outcome }

    /// When the reminder of a revealed session is due, or nil when none is (the window is focused, the agent is not
    /// waiting, or it was posted or withheld already).
    func dueAt(_ claudeSessionID: String) -> ContinuousClock.Instant? {
        guard let reveal = reveals[claudeSessionID], reveal.outcome == .pending,
              let unfocused = reveal.unfocusedSince, let waiting = reveal.agentWaitingSince else { return nil }
        return max(unfocused, waiting) + Self.unfocusedDelay
    }

    /// The person opened the session's window; it opens focused.
    func revealBegan(_ claudeSessionID: String) {
        reveals[claudeSessionID]?.cancel?()
        reveals[claudeSessionID] = Reveal()
    }

    /// The reveal ended: a posted reminder is withdrawn, and the next reveal may remind again.
    func revealEnded(_ claudeSessionID: String) {
        guard let reveal = reveals.removeValue(forKey: claudeSessionID) else { return }
        reveal.cancel?()
        if reveal.outcome == .posted { seams.withdraw(Self.identifier(claudeSessionID)) }
    }

    /// The window became key (true) or stopped being key (false).
    func windowFocusChanged(_ claudeSessionID: String, isFocused: Bool) {
        guard var reveal = reveals[claudeSessionID] else { return }
        if isFocused {
            reveal.unfocusedSince = nil
        } else if reveal.unfocusedSince == nil {
            reveal.unfocusedSince = seams.now()
        }
        reveals[claudeSessionID] = reveal
        reschedule(claudeSessionID)
    }

    /// The agent began to wait for the page (an action refused while the person holds it, or a handoff they took over). Only
    /// the first time of a reveal counts.
    func agentWaiting(_ claudeSessionID: String) {
        guard reveals[claudeSessionID] != nil, reveals[claudeSessionID]?.agentWaitingSince == nil else { return }
        reveals[claudeSessionID]?.agentWaitingSince = seams.now()
        reschedule(claudeSessionID)
    }

    private func reschedule(_ claudeSessionID: String) {
        reveals[claudeSessionID]?.cancel?()
        reveals[claudeSessionID]?.cancel = nil
        guard let due = dueAt(claudeSessionID) else { return }
        let delay = max(.zero, seams.now().duration(to: due))
        reveals[claudeSessionID]?.cancel = seams.schedule(delay) { [weak self] in self?.fire(claudeSessionID) }
    }

    private func fire(_ claudeSessionID: String) {
        guard let due = dueAt(claudeSessionID) else { return }
        // A clock that has not reached the due time yet (a timer that woke early) waits again.
        guard seams.now() >= due else {
            reschedule(claudeSessionID)
            return
        }
        reveals[claudeSessionID]?.cancel = nil
        guard seams.mayPost() else {
            reveals[claudeSessionID]?.outcome = .withheld
            log("held page: the reminder was not posted (notifications are off, or off for a test run)")
            return
        }
        reveals[claudeSessionID]?.outcome = .posted
        seams.post(PersonNotification(id: Self.identifier(claudeSessionID), title: PersonNotification.title(seams.title(claudeSessionID)),
                                      body: Self.body, claudeSessionID: claudeSessionID, categoryIdentifier: Self.categoryIdentifier))
        log("held page: reminded the person that the agent is waiting for its page")
    }

    /// The product's timer: one sleep, canceled with its task.
    static func sleepThen(_ delay: Duration, _ body: @escaping @MainActor () -> Void) -> (@MainActor () -> Void) {
        let task = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            body()
        }
        return { task.cancel() }
    }
}

extension HeldPageReminder.Seams {
    /// The product's: the system's center the app made (nil in a process without one), posting only while the shell's
    /// notifier says posting is on and the person gave the permission, titled as the session's menu row.
    @MainActor
    static func product(center: @escaping @MainActor () -> (any NotificationPosting)?, shell: HostShell?,
                        title: @escaping @MainActor (String) -> String) -> Self {
        Self(
            mayPost: { [weak shell] in
                guard center() != nil, let snapshot = shell?.notifications.snapshot() else { return false }
                return snapshot.posting == .on && [.authorized, .provisional].contains(snapshot.authorization)
            },
            post: { center()?.post($0) },
            withdraw: { center()?.withdraw([$0]) },
            title: title)
    }
}
