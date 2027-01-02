import Foundation
import Synchronization

/// What the person can answer to an approval, as the status menu offers it under the session's row.
public enum ApprovalChoice: String, Sendable, Equatable, CaseIterable {
    /// Allow this one request; the next request for the same subject asks again.
    case allowOnce = "allow_once"
    /// Allow this request and every later one for the same subject in the same Claude session, until the session ends.
    case allowForSession = "allow_for_session"
    /// Refuse: the waiting call fails and nothing is done.
    case deny

    /// Whether the answer lets the call go on.
    public var allows: Bool { self != .deny }
}

/// One thing an agent's call asks the person to approve.
///
/// The text is what the person reads in the status menu: it names the site and the item, and never holds a secret or a
/// username. Requests of one Claude session for one `subject` are one question: a second call that asks while the first
/// waits joins it, and an allow for the session answers both and every later one.
public struct ApprovalRequest: Sendable, Equatable {
    /// The Claude session the call belongs to. An allow for the session covers this session only: not the project folder
    /// and not another session.
    public var session: String
    /// What an allow for the session covers, such as `login:<item id>`.
    public var subject: String
    /// The question, one line.
    public var prompt: String
    /// The line beneath the question: what the agent will do with the answer.
    public var detail: String?
    /// The answers offered, in the menu's order.
    public var choices: [ApprovalChoice]
    /// What the question's system notification names (ofs-ab4): the login's title for a first fill, nil otherwise. Never a
    /// username, a password, a code or page text.
    public var itemTitle: String?
    /// For a question about a page's refused navigation to a local address (ofs-e3o), the local host it asked to open (the
    /// host only); its menu card and notification name it with `site`, the page's site. Nil otherwise.
    public var destinationHost: String?
    /// The site the question is about, for its system notification: the frame's host for a first fill (no scheme, port,
    /// path or query), the relying party ID for a passkey, the page's registrable domain for a refused local navigation;
    /// nil when the question names none.
    public var site: String?
    /// For a question asked by a frame embedded in another site (a passkey request from a cross-origin frame), the host of
    /// the top-level page, for its system notification; nil otherwise. The notification names it and offers no answer, so
    /// the person answers in the menu, where the question's frame line says where the request comes from.
    public var topSite: String?
    /// For a question asked by a frame embedded in another site, where it comes from ("It comes from a frame of <frame>
    /// inside <top>."), which the menu shows on its own line above the answers and in every answer's VoiceOver label;
    /// nil otherwise.
    public var frameLine: String?

    public init(session: String, subject: String, prompt: String, detail: String? = nil,
                choices: [ApprovalChoice] = [.allowForSession, .deny], itemTitle: String? = nil, site: String? = nil,
                topSite: String? = nil, frameLine: String? = nil, destinationHost: String? = nil) {
        self.destinationHost = destinationHost
        self.session = session
        self.subject = subject
        self.prompt = prompt
        self.detail = detail
        self.choices = choices
        self.itemTitle = itemTitle
        self.site = site
        self.topSite = topSite
        self.frameLine = frameLine
    }

    /// The detail with the frame line after it, as one string: what `status --json` and the dev hook report.
    public var fullDetail: String? {
        let parts = [detail, frameLine].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The subject's kind, the part before its colon (`login` of `login:<item id>`), which names no item or site.
    public var kind: String { PersonApprovals.kind(of: subject) }
}

/// A request waiting for the person's answer.
public struct PendingApproval: Sendable, Equatable, Identifiable {
    /// Unique for the life of the process; the menu's answer names it.
    public let id: Int
    public let request: ApprovalRequest
    public let askedAt: Date
    /// When the waiting calls give up.
    public let deadline: Date
}

/// How an approval ended for one waiting call.
public enum ApprovalOutcome: Sendable, Equatable {
    /// Allowed: by the person's answer now, or by an allow for the session given earlier (`nil`, nobody was asked).
    case allowed(ApprovalChoice?)
    /// The person chose Deny.
    case denied
    /// Nobody answered within the time limit.
    case timedOut(Duration)
    /// The person paused every session, which ends every question waiting.
    case paused
    /// The Claude session ended while the call waited.
    case sessionEnded
    /// The call itself was canceled while it waited.
    case canceled
}

/// Asks the person to approve an agent's request and waits for the answer. `PersonApprovals` is the app's; tests use a
/// stand-in.
public protocol PersonApproving: Sendable {
    /// Whether the session already allows the subject (an allow for the session given earlier), without asking anyone.
    func isAllowed(_ subject: String, in session: String) -> Bool
    /// Asks the person, unless the session already allows the subject, and waits for the answer, the time limit, a pause,
    /// the session's end or the call's cancellation.
    func ask(_ request: ApprovalRequest) async -> ApprovalOutcome
    /// Remembers an allow for the session for `subject` without asking, as if the person had chosen Allow for This Session
    /// for it: a question's answer that covers more than its own subject (a local host allowed from one tab's question
    /// covers the session's other tabs, ofs-e3o). Forgotten when the session ends.
    func allowForSession(_ subject: String, in session: String)
}

extension PersonApproving {
    public func allowForSession(_ subject: String, in session: String) {}
}

/// Lets a tool call say that it waits for the person (ofs-ml8.8): the connection that runs the call binds `mark`, and its
/// activity counts the call as waiting for the human while it is set, so the session's menu row says needs you, the
/// icon shows it, and the Mac may idle-sleep meanwhile. Unbound (tests, a call outside a connection) it does nothing.
public enum HumanWait {
    @TaskLocal public static var mark: (@Sendable (_ waiting: Bool) -> Void)?

    /// Lets a call say that the wait it marked through `mark` is one on the password manager's own approval (1Password's
    /// panel; ofs-ml8.30), which the person answers there and which posts its own notification. Set before `mark(true)`
    /// and cleared after `mark(false)`.
    @TaskLocal public static var markPasswordManager: (@Sendable (_ waiting: Bool) -> Void)?

    /// Runs `body` with the current call marked as waiting for the person, and working again afterward.
    static func during<Result: Sendable>(_ body: () async -> Result) async -> Result {
        let mark = Self.mark
        mark?(true)
        defer { mark?(false) }
        return await body()
    }
}

/// The app's person approvals (ofs-ml8.8): the questions agents' calls are waiting on, the person's answers from the status
/// menu, and each Claude session's allows.
///
/// - **Ask.** `ask` returns at once when the session already allows the subject. Otherwise the request becomes pending
///   (the menu shows it under the session's row with its answers) and the call waits. A second request of the same session
///   for the same subject joins the first, so one question is shown, whatever the number of calls behind it.
/// - **Answer.** `answer` ends a pending request for every call waiting on it. Allow for This Session is remembered for that
///   session and subject: later requests do not ask. Allow Once and Deny are not remembered, so the next request asks again.
/// - **Ends without an answer.** At the time limit (`timeLimit`, 2 minutes by default) each waiting call gets `timedOut`;
///   `pauseBegan()` ends every pending request with `paused` (while paused, the icon shows the pause over needs you, so a
///   question would go unseen); `endSession` ends the session's requests with `sessionEnded` and forgets its allows; a
///   canceled call stops waiting, and a request nobody waits on any more is taken off the menu.
/// - **Memory only.** Nothing is stored: a relaunch of the app asks again.
///
/// `onChange` (set once by the app) is called after every change of the pending requests, on whatever thread made it,
/// with no lock held; it must only schedule work.
public final class PersonApprovals: PersonApproving, Sendable {
    /// How long a call waits for the person by default.
    public static let defaultTimeLimit: Duration = .seconds(120)

    /// How long a call waits for the person before it gives up.
    public let timeLimit: Duration

    private struct Waiter: Sendable {
        var id: Int
        var continuation: CheckedContinuation<ApprovalOutcome, Never>
    }

    private struct Entry: Sendable {
        var pending: PendingApproval
        var waiters: [Waiter]
        var timer: Task<Void, Never>?
    }

    private struct State: Sendable {
        var nextID = 0
        var nextWaiter = 0
        /// Pending requests by id.
        var entries: [Int: Entry] = [:]
        /// Each session's subjects allowed for the session.
        var allowed: [String: Set<String>] = [:]
        /// Waiters numbered but not yet registered, and those of them canceled meanwhile. A cancel that comes after its
        /// waiter was resumed finds it in neither, and changes nothing.
        var unregistered: Set<Int> = []
        var canceledEarly: Set<Int> = []
        var onChange: (@Sendable () -> Void)?
    }

    /// What a change leaves to do once the lock is released: resume waiting calls, tell the app.
    private struct Effects: Sendable {
        var resumes: [(CheckedContinuation<ApprovalOutcome, Never>, ApprovalOutcome)] = []
        var changed = false
        var onChange: (@Sendable () -> Void)?

        func run() {
            for (continuation, outcome) in resumes { continuation.resume(returning: outcome) }
            if changed { onChange?() }
        }
    }

    private let state = Mutex(State())
    private let isPaused: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void

    /// - Parameters:
    ///   - timeLimit: How long a call waits for the person.
    ///   - isPaused: Whether every session is paused now; a request that arrives while paused ends at once with `paused`.
    ///   - now: The wall-clock date of a request and its deadline.
    ///   - log: One line per event, in words that name no session, site, item or value.
    public init(timeLimit: Duration = PersonApprovals.defaultTimeLimit, isPaused: @escaping @Sendable () -> Bool = { false },
                now: @escaping @Sendable () -> Date = { Date() }, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.timeLimit = timeLimit
        self.isPaused = isPaused
        self.now = now
        self.log = log
    }

    /// Sets what is called after every change of the pending requests.
    public func setChangeHandler(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.onChange = handler }
    }

    // MARK: Reading

    public func isAllowed(_ subject: String, in session: String) -> Bool {
        state.withLock { $0.allowed[session]?.contains(subject) ?? false }
    }

    /// Every pending request, oldest first.
    public func pending() -> [PendingApproval] {
        state.withLock { $0.entries.values.map(\.pending) }.sorted { $0.id < $1.id }
    }

    /// The session's pending requests, oldest first.
    public func pending(in session: String) -> [PendingApproval] {
        pending().filter { $0.request.session == session }
    }

    /// How many subjects the session allows for the session.
    public func allowedCount(in session: String) -> Int {
        state.withLock { $0.allowed[session]?.count ?? 0 }
    }

    public func allowForSession(_ subject: String, in session: String) {
        state.withLock { _ = $0.allowed[session, default: []].insert(subject) }
    }

    // MARK: Asking

    public func ask(_ request: ApprovalRequest) async -> ApprovalOutcome {
        if isAllowed(request.subject, in: request.session) { return .allowed(nil) }
        if isPaused() { return .paused }
        if Task.isCancelled { return .canceled }
        let waiter = state.withLock { state in
            state.nextWaiter += 1
            state.unregistered.insert(state.nextWaiter)
            return state.nextWaiter
        }
        return await HumanWait.during {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    register(request, waiter: Waiter(id: waiter, continuation: continuation))
                }
            } onCancel: {
                cancel(waiter: waiter)
            }
        }
    }

    private func register(_ request: ApprovalRequest, waiter: Waiter) {
        let effects: Effects = state.withLock { state in
            var effects = Effects(onChange: state.onChange)
            state.unregistered.remove(waiter.id)
            if state.canceledEarly.remove(waiter.id) != nil {
                effects.resumes.append((waiter.continuation, .canceled))
                return effects
            }
            // An allow for the session, or a pause, may have come while this call was on its way. The pause is read under
            // the lock: a pause that begins after this sets its flag before `pauseBegan` takes the lock, so it finds the
            // entry made here.
            if state.allowed[request.session]?.contains(request.subject) == true {
                effects.resumes.append((waiter.continuation, .allowed(nil)))
                return effects
            }
            if isPaused() {
                effects.resumes.append((waiter.continuation, .paused))
                return effects
            }
            if let id = state.entries.first(where: { $0.value.pending.request.session == request.session
                && $0.value.pending.request.subject == request.subject })?.key {
                state.entries[id]?.waiters.append(waiter)
                return effects
            }
            state.nextID += 1
            let id = state.nextID
            let asked = now()
            let pending = PendingApproval(id: id, request: request, askedAt: asked,
                                          deadline: asked.addingTimeInterval(Self.seconds(timeLimit)))
            let limit = timeLimit
            let timer = Task { [weak self] in
                try? await Task.sleep(for: limit)
                guard !Task.isCancelled else { return }
                self?.expire(id)
            }
            state.entries[id] = Entry(pending: pending, waiters: [waiter], timer: timer)
            effects.changed = true
            return effects
        }
        if effects.changed { log("approval: asked the person (\(Self.kind(of: request.subject)))") }
        effects.run()
    }

    private func cancel(waiter: Int) {
        let effects: Effects = state.withLock { state in
            var effects = Effects(onChange: state.onChange)
            guard let found = state.entries.first(where: { $0.value.waiters.contains { $0.id == waiter } }) else {
                if state.unregistered.contains(waiter) { state.canceledEarly.insert(waiter) }
                return effects
            }
            let (id, entry) = (found.key, found.value)
            var remaining = entry.waiters
            if let index = remaining.firstIndex(where: { $0.id == waiter }) {
                effects.resumes.append((remaining.remove(at: index).continuation, .canceled))
            }
            if remaining.isEmpty {
                entry.timer?.cancel()
                state.entries[id] = nil
                effects.changed = true
            } else {
                state.entries[id]?.waiters = remaining
            }
            return effects
        }
        if effects.changed { log("approval: the waiting call was canceled, so the question was taken off the menu") }
        effects.run()
    }

    // MARK: Answers and endings

    /// The person's answer to the pending request `id`, from the status menu, a notification's Options (ofs-ab4) or the dev
    /// hook, which `origin` names in the log line ("the status menu", "a notification"). Every call waiting on it
    /// goes on (`allowed`) or fails (`denied`); Allow for This Session is remembered for the session and subject. Returns
    /// false, changing nothing, when no such request is pending (answered, timed out or ended meanwhile) or the request does
    /// not offer `choice`.
    @discardableResult
    public func answer(_ id: Int, with choice: ApprovalChoice, from origin: String = "the status menu") -> Bool {
        let effects: Effects? = state.withLock { state in
            guard let entry = state.entries[id], entry.pending.request.choices.contains(choice) else { return nil }
            var effects = Effects(changed: true, onChange: state.onChange)
            state.entries[id] = nil
            entry.timer?.cancel()
            if choice == .allowForSession {
                state.allowed[entry.pending.request.session, default: []].insert(entry.pending.request.subject)
            }
            let outcome: ApprovalOutcome = choice.allows ? .allowed(choice) : .denied
            effects.resumes = entry.waiters.map { ($0.continuation, outcome) }
            return effects
        }
        guard let effects else { return false }
        log("approval: answered \(choice.rawValue) from \(origin)")
        effects.run()
        return true
    }

    /// The time limit of request `id` ran out.
    private func expire(_ id: Int) {
        let effects: Effects? = state.withLock { state in
            guard let entry = state.entries.removeValue(forKey: id) else { return nil }
            var effects = Effects(changed: true, onChange: state.onChange)
            effects.resumes = entry.waiters.map { ($0.continuation, .timedOut(timeLimit)) }
            return effects
        }
        guard let effects else { return }
        log("approval: nobody answered within \(Int(Self.seconds(timeLimit))) s")
        effects.run()
    }

    /// The person paused every session: every pending request ends with `paused`, nothing remembered.
    public func pauseBegan() {
        let effects: Effects = state.withLock { state in
            var effects = Effects(onChange: state.onChange)
            for entry in state.entries.values {
                entry.timer?.cancel()
                effects.resumes += entry.waiters.map { ($0.continuation, .paused) }
            }
            effects.changed = !state.entries.isEmpty
            state.entries = [:]
            return effects
        }
        if effects.changed { log("approval: the pause ended every question waiting for the person") }
        effects.run()
    }

    /// The Claude session ended: its pending requests end with `sessionEnded`, and its allows are forgotten, so a session
    /// that comes back under the same id asks again.
    public func endSession(_ session: String) {
        let effects: Effects = state.withLock { state in
            var effects = Effects(onChange: state.onChange)
            state.allowed[session] = nil
            for (id, entry) in state.entries where entry.pending.request.session == session {
                entry.timer?.cancel()
                effects.resumes += entry.waiters.map { ($0.continuation, .sessionEnded) }
                state.entries[id] = nil
                effects.changed = true
            }
            return effects
        }
        if effects.changed { log("approval: a session ended while its question waited for the person") }
        effects.run()
    }

    // MARK: Helpers

    /// The subject's kind for the log (`login` of `login:<item id>`), never the rest.
    static func kind(of subject: String) -> String {
        String(subject.prefix { $0 != ":" })
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        TimeInterval(duration.components.seconds) + TimeInterval(duration.components.attoseconds) / 1e18
    }
}
