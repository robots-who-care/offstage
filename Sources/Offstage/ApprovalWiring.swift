import Foundation
import HostShell
import MCPHost
import MCPTools
import RelayWire

/// The app's side of the person approvals (ofs-ml8.8): the tool layer's pending approvals as the status menu shows them,
/// the person's answers back, and the needs-you count for the icon. The shell imports no tool layer, so every crossing
/// goes through here.
///
/// - A pending approval is shown under its session's row: the question, then Allow for This Session and Deny. The row's
///   badge says needs you and the icon shows needs you (with its orange dot), as for any call waiting for the person.
/// - An answer from the menu (or from the reopen fallback window's copy of it) goes to `PersonApprovals.answer`; one that
///   comes after the question ended (answered, timed out, paused, session ended) changes nothing.
/// - A detached session's questions are not shown and do not count: no agent is there for the answer.
enum ApprovalWiring {
    /// The menu's row for a pending approval: its text, its frame line, and when its calls give up (the card's "answer
    /// by", and the order of the questions).
    /// A question about a page's refused navigation to a local address (ofs-e3o) is worded by the shell, in the person's
    /// language, from its site and host.
    static func row(_ pending: PendingApproval) -> SessionApprovalRow {
        if let host = pending.request.destinationHost {
            return SessionApprovalRow.localNavigation(id: pending.id, site: pending.request.site, host: host,
                                                      choices: pending.request.choices.map(menuChoice), deadline: pending.deadline)
        }
        return SessionApprovalRow(id: pending.id, prompt: pending.request.prompt, detail: pending.request.detail,
                                  choices: pending.request.choices.map(menuChoice), frameLine: pending.request.frameLine,
                                  deadline: pending.deadline, address: QuestionWiring.address(of: pending.request))
    }

    /// Each session's rows, by Claude session id, oldest first.
    static func rowsBySession(_ pending: [PendingApproval]) -> [String: [SessionApprovalRow]] {
        Dictionary(grouping: pending.sorted { $0.id < $1.id }, by: \.request.session).mapValues { $0.map(row) }
    }

    static func menuChoice(_ choice: ApprovalChoice) -> SessionApprovalRow.Choice {
        switch choice {
        case .allowOnce: .allowOnce
        case .allowForSession: .allowForSession
        case .deny: .deny
        }
    }

    static func approvalChoice(_ choice: SessionApprovalRow.Choice) -> ApprovalChoice {
        switch choice {
        case .allowOnce: .allowOnce
        case .allowForSession: .allowForSession
        case .deny: .deny
        }
    }

    /// The sessions that need the person: an attached session with a call waiting for the human or a pending approval,
    /// counted once.
    static func sessionsNeedingYou(_ activity: HostActivity, pending: [PendingApproval]) -> Int {
        let attached = Set(activity.sessions.filter { !$0.isDetached }.map(\.claudeSessionID))
        let waiting = Set(activity.sessions.filter { $0.callsWaitingForHuman > 0 }.map(\.claudeSessionID))
        let asking = Set(pending.map(\.request.session)).intersection(attached)
        return waiting.union(asking).count
    }

    /// The approvals as `status --json` reports them in a menu row (`MenuSessionStatus.approvals`), nil when there are none.
    /// `detail` keeps the frame line after the detail, as it always read; `frame_line` has it alone. `choices` are the
    /// answers' titles in the person's language; `choice_ids` the same answers as `ApprovalChoice`'s raw values, which a
    /// script compares whatever the language.
    static func status(of approvals: [SessionApprovalRow]) -> [MenuApprovalStatus]? {
        guard !approvals.isEmpty else { return nil }
        return approvals.map {
            MenuApprovalStatus(prompt: $0.prompt, detail: $0.fullDetail, choices: $0.choices.map(\.title),
                               choiceIDs: $0.choices.map { approvalChoice($0).rawValue }, frameLine: $0.frameLine)
        }
    }

    /// The dev hook's view of a pending approval (`dev-approval`): its id, text and answers, nothing of the subject.
    static func devStatus(_ pending: PendingApproval) -> DevApprovalStatus {
        DevApprovalStatus(id: pending.id, prompt: pending.request.prompt, detail: pending.request.fullDetail,
                          choices: pending.request.choices.map(\.rawValue))
    }
}

/// One pending approval as `offstage-mcp --dev-approval` answers it.
struct DevApprovalStatus: Codable, Equatable, Sendable {
    var id: Int
    var prompt: String
    var detail: String?
    var choices: [String]
}

/// `offstage-mcp --dev-approval`'s answer: what the hook answered (for `allow` and `deny`), the session's questions still
/// pending, and how many logins the session allows.
struct DevApprovalAnswer: Codable, Equatable, Sendable {
    /// Whether a question was answered; absent for `list`.
    var answered: Bool?
    /// The answer given, as `ApprovalChoice`'s raw value; absent when nothing was answered.
    var choice: String?
    var pending: [DevApprovalStatus]
    /// How many subjects the session allows for the session.
    var allowed: Int
}
