/// What the menubar icon shows (docs/decisions.md, "Menubar icon: the stage spotlight").
public enum StatusIconState: String, CaseIterable, Sendable, Codable {
    /// No session exists: dimmed outline.
    case noSessions = "no_sessions"
    /// Sessions exist and wait offstage: outline.
    case waiting
    /// An agent is acting: filled.
    case acting
    /// A session needs the human (a handoff, a 1Password approval): filled, orange.
    case needsYou = "needs_you"
    /// The user paused every agent, or something is wrong: outline with a slash.
    case pausedOrError = "paused_or_error"
}

extension StatusIconState {
    /// What VoiceOver says for the status button in this state (ofs-ml8.17): the app, then the
    /// state. Sentence case, and never page content or a session name.
    public var accessibilityDescription: String {
        switch self {
        case .noSessions: "Offstage, no sessions"
        case .waiting: "Offstage, sessions are waiting"
        case .acting: "Offstage, an agent is acting"
        case .needsYou: "Offstage, a session needs you"
        case .pausedOrError: "Offstage, paused or needs attention"
        }
    }
}

/// What the registry and the host know right now, for choosing the icon.
public struct StatusIconInputs: Sendable, Equatable {
    /// Sessions that exist, attached or kept after detaching.
    public var sessionCount: Int
    /// Tool calls running now.
    public var callsInFlight: Int
    /// Sessions waiting for the user; nothing raises one until handoff exists (M3).
    public var sessionsNeedingYou: Int
    /// True while the user's pause-all switch is on (ofs-ml8.13).
    public var isPausedByUser: Bool
    /// Pids of helpers that attached to a session and are no longer running.
    public var deadHelperPIDs: [Int]

    public init(
        sessionCount: Int = 0, callsInFlight: Int = 0, sessionsNeedingYou: Int = 0, isPausedByUser: Bool = false,
        deadHelperPIDs: [Int] = []
    ) {
        self.sessionCount = sessionCount
        self.callsInFlight = callsInFlight
        self.sessionsNeedingYou = sessionsNeedingYou
        self.isPausedByUser = isPausedByUser
        self.deadHelperPIDs = deadHelperPIDs
    }
}

/// The icon state and, for the slashed one, why.
public struct StatusIconAssessment: Sendable, Equatable {
    public let state: StatusIconState
    /// Why the icon is slashed: `paused by you`, a missing capability, a dead helper. Empty otherwise.
    public let reasons: [String]

    /// Chooses the state. Paused or an error outranks everything, because the user must see that
    /// Offstage cannot act; then a session needing the user, then an agent acting, then waiting.
    ///
    /// - Parameter problems: Standing errors: an unavailable capability (which includes the input
    ///   gate failing and a missing popup menu gate, ofs-b29).
    public static func assess(_ inputs: StatusIconInputs, problems: [String]) -> StatusIconAssessment {
        var reasons = problems
        if inputs.isPausedByUser { reasons.insert("paused by you", at: 0) }
        reasons += inputs.deadHelperPIDs.map { "helper \($0) is no longer running" }
        guard reasons.isEmpty else { return StatusIconAssessment(state: .pausedOrError, reasons: reasons) }
        if inputs.sessionsNeedingYou > 0 { return StatusIconAssessment(state: .needsYou, reasons: []) }
        if inputs.callsInFlight > 0 { return StatusIconAssessment(state: .acting, reasons: []) }
        return StatusIconAssessment(state: inputs.sessionCount > 0 ? .waiting : .noSessions, reasons: [])
    }
}
