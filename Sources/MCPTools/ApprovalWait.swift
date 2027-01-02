import Credentials
import Foundation
import Synchronization

/// What one sign_in or fill_totp call learned about the password manager's approval (ofs-ml8.7): the spans in which its
/// own provider calls waited on the person to approve Offstage there, as the provider reports them for the calling task
/// (`ApprovalWaitReport`), and how each ended. The call blocks through the wait (the provider bounds it at 60 s), so the
/// reply says afterward that it waited, and a wait that ran out says "approval timed out".
///
/// - **Only the call's own waits.** The record is bound as the calling task's `ApprovalWaitReport.observer`, so another
///   account's state, another session's call or a status read never count.
/// - **A grace.** A span counts once it has lasted `grace` (or timed out): a read the password manager only might have
///   re-authorized, and that answered at once, is no wait for the person.
/// - **While it lasts** the call counts as waiting for the person (`HumanWait`, as a login's first-fill question does):
///   the session's menu row says needs you, the icon shows it and the Mac may idle-sleep. The call also sends one MCP
///   progress notification saying it waits for approval (`ToolProgress`, when the request carried a progress token).
///   `onChange` (true when the wait begins, false when it ends) is called with the record's lock held, so a false can never
///   come before its true; it must not call back into the record.
final class ApprovalWait: Sendable {
    /// The record of the call running now, for the reply's sentences.
    @TaskLocal static var current: ApprovalWait?

    /// How long a span lasts before it counts as a wait for the person.
    static let grace: Duration = .seconds(1)

    /// The progress notification's message.
    static let progressMessage = "waiting for approval: the person has to approve Offstage in the password manager"

    private struct Span {
        var duration: Duration
        var end: ApprovalWaitReport.End
    }

    private struct State {
        /// Spans running now.
        var open = 0
        /// When the current stretch of open spans began.
        var since: ContinuousClock.Instant?
        /// Counts the stretches, so a grace timer knows whether its own still runs.
        var stretch = 0
        var timer: Task<Void, Never>?
        /// The ended stretches' total.
        var waited: Duration = .zero
        var marked = false
        var spans: [Span] = []
        var finished = false
    }

    private let state = Mutex(State())
    private let onChange: (@Sendable (Bool) -> Void)?
    private let progress: (@Sendable (_ progress: Double, _ total: Double?, _ message: String?) async -> Void)?
    private let grace: Duration

    init(onChange: (@Sendable (Bool) -> Void)? = ApprovalWait.boundMarks(),
         progress: (@Sendable (_ progress: Double, _ total: Double?, _ message: String?) async -> Void)? = ToolProgress.report,
         grace: Duration = ApprovalWait.grace) {
        self.onChange = onChange
        self.progress = progress
        self.grace = grace
    }

    /// The call's marks as one: the password-manager flag goes up before the human wait begins and down after it ends, so a
    /// reader that sees the wait always sees its kind (ofs-ml8.30). Nil when the call binds neither.
    static func boundMarks() -> (@Sendable (Bool) -> Void)? {
        let mark = HumanWait.mark
        let passwordManager = HumanWait.markPasswordManager
        guard mark != nil || passwordManager != nil else { return nil }
        return { waiting in
            if waiting {
                passwordManager?(true)
                mark?(true)
            } else {
                mark?(false)
                passwordManager?(false)
            }
        }
    }

    /// Runs `body` (the call's work) with this record as the task's approval observer and current record, and ends any
    /// wait still marked when it returns.
    func run<Value: Sendable>(_ body: () async -> Value) async -> Value {
        let observer = ApprovalWaitReport.Observer(began: { [self] in began() })
        let value = await ApprovalWaitReport.$observer.withValue(observer) {
            await Self.$current.withValue(self) { await body() }
        }
        finish()
        return value
    }

    // MARK: What the reply says

    /// The spans that count: those that lasted the grace, and every one that timed out.
    private static func counted(_ state: State, grace: Duration) -> [Span] {
        state.spans.filter { $0.duration >= grace || $0.end == .timedOut }
    }

    /// Whether a counted wait ran out of time, so an `approval_required` error says "approval timed out".
    var timedOut: Bool {
        state.withLock { state in Self.counted(state, grace: grace).contains { $0.end == .timedOut } }
    }

    /// The reply's line about the wait; nil when no span counted. "approved" when a counted wait's call was answered.
    var line: String? {
        let (spans, waited) = state.withLock { state in
            (Self.counted(state, grace: grace), state.waited + (state.since.map { $0.duration(to: .now) } ?? .zero))
        }
        guard !spans.isEmpty else { return nil }
        let seconds = max(1, Int((Double(waited.components.seconds) + Double(waited.components.attoseconds) / 1e18).rounded()))
        let approved = spans.contains { $0.end == .answered }
        let missed = spans.contains { $0.end != .answered }
        let wait = "approval: waited \(seconds) s for the person to approve Offstage in the password manager"
        if approved && missed { return "\(wait); approved for one account, not for another" }
        if approved { return "\(wait); approved" }
        if spans.contains(where: { $0.end == .timedOut }) {
            return "approval: waiting for the person to approve Offstage in the password manager; \(seconds) s passed without it"
        }
        return "\(wait); not approved"
    }

    // MARK: Spans

    /// A span began: the first of a stretch starts its grace timer. Returns the span's end.
    private func began() -> @Sendable (ApprovalWaitReport.End) -> Void {
        let start = ContinuousClock.now
        state.withLock { state in
            state.open += 1
            guard state.open == 1, !state.finished else { return }
            state.since = start
            state.stretch += 1
            let stretch = state.stretch
            let grace = self.grace
            state.timer = Task { [self] in
                try? await Task.sleep(for: grace)
                guard !Task.isCancelled else { return }
                await markIfStill(stretch)
            }
        }
        return { [self] end in ended(end, duration: start.duration(to: .now)) }
    }

    /// The grace passed: marks the call as waiting for the person if the same stretch still runs and the call goes on.
    private func markIfStill(_ stretch: Int) async {
        let waited: Duration? = state.withLock { state in
            guard !state.finished, state.open > 0, state.stretch == stretch, !state.marked else { return nil }
            state.marked = true
            onChange?(true)
            return state.waited + (state.since.map { $0.duration(to: .now) } ?? .zero)
        }
        guard let waited else { return }
        await progress?(Double(waited.components.seconds), nil, Self.progressMessage)
    }

    private func ended(_ end: ApprovalWaitReport.End, duration: Duration) {
        state.withLock { state in
            state.spans.append(Span(duration: duration, end: end))
            state.open = max(0, state.open - 1)
            guard state.open == 0 else { return }
            closeStretch(&state)
        }
    }

    /// The call returned: nothing marks it from now on, and a mark still set is cleared.
    private func finish() {
        state.withLock { state in
            state.finished = true
            closeStretch(&state)
        }
    }

    /// Ends the current stretch: its time is added, its timer canceled, and a mark cleared. Called with the lock held.
    private func closeStretch(_ state: inout State) {
        if let since = state.since {
            state.waited += since.duration(to: .now)
            state.since = nil
        }
        state.timer?.cancel()
        state.timer = nil
        if state.marked {
            state.marked = false
            onChange?(false)
        }
    }
}
