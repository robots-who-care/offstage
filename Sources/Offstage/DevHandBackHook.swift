import Foundation
import MCPTools

/// `offstage-mcp --dev-handback`'s half in the app (ofs-ml8.6): ends a session's pending `request_human` handoff as the
/// person's Hand Back or Couldn't Do It in the session's window would, through the same `HumanHandoffs` calls (logged as the
/// dev hook's), or only reads the session's handoff and history rows. The e2e handoff cases need it: no agent path opens the
/// session's window, and the e2e runs never put one on screen. Dev builds only (`AppHostCommands`' guard).
struct DevHandBackHook: Sendable {
    let handoffs: HumanHandoffs
    /// Runs on the main actor once a handoff ended: takes the session's window down if it is open, as the window's
    /// buttons do, and refreshes the menu.
    let afterEnd: @Sendable (_ claudeSessionID: String) -> Void

    /// `argument` is `<handed-back|couldnt|status>:<claude session id>`.
    func answer(_ argument: String) -> DevHandBackAnswer? {
        let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2, !parts[1].isEmpty, ["handed-back", "couldnt", "status"].contains(parts[0]) else { return nil }
        let session = parts[1]
        var ended: Bool?
        var result: String?
        switch parts[0] {
        case "handed-back":
            ended = handoffs.handBack(session, from: "the dev hook")
            result = HandoffResult.handedBack.rawValue
        case "couldnt":
            ended = handoffs.couldntDoIt(session, from: "the dev hook")
            result = HandoffResult.couldntDoIt.rawValue
        default:
            break
        }
        if ended == true { afterEnd(session) }
        return DevHandBackAnswer(ended: ended, result: ended == true ? result : nil,
                                 pending: handoffs.pending(in: session).map(DevHandBackAnswer.Pending.init),
                                 history: handoffs.history(of: session).map(DevHandBackAnswer.Row.init))
    }
}

/// `offstage-mcp --dev-handback`'s answer: whether a handoff ended and how, the session's handoff still pending, and its
/// history rows.
struct DevHandBackAnswer: Codable, Equatable, Sendable {
    /// Whether a pending handoff was ended; absent for `status`.
    var ended: Bool?
    /// The result it ended with (`HandoffResult`'s raw value); absent when none ended.
    var result: String?
    var pending: Pending?
    var history: [Row]

    struct Pending: Codable, Equatable, Sendable {
        var id: Int
        /// The agent's reason as the person sees it.
        var reason: String
        var takenOver: Bool
        /// Seconds until the deadline; absent once the person took over, when it no longer applies.
        var secondsLeft: Int?

        enum CodingKeys: String, CodingKey {
            case id, reason
            case takenOver = "taken_over"
            case secondsLeft = "seconds_left"
        }

        init(_ pending: PendingHandoff) {
            id = pending.id
            reason = pending.reason
            takenOver = pending.isTakenOver
            secondsLeft = pending.isTakenOver ? nil : max(0, Int(pending.deadline.timeIntervalSinceNow.rounded()))
        }
    }

    struct Row: Codable, Equatable, Sendable {
        var event: String
        var handoff: Int?
        var seconds: Double?
        var refusedActions: Int?

        enum CodingKeys: String, CodingKey {
            case event, handoff, seconds
            case refusedActions = "refused_actions"
        }

        init(_ record: HandoffRecord) {
            event = record.event.rawValue
            handoff = record.handoff
            seconds = record.seconds.map { ($0 * 10).rounded() / 10 }
            refusedActions = record.refusedActions
        }
    }
}

/// What `DevHandBackHook.afterEnd` does in the app, set once the reveal exists (the hook is made before it): take the
/// session's window down and refresh the menu.
@MainActor
final class DevHandBackTarget {
    var afterEnd: ((_ claudeSessionID: String) -> Void)?

    /// The hook's `afterEnd`: on the main actor, whatever `afterEnd` is by then.
    nonisolated var hook: @Sendable (_ claudeSessionID: String) -> Void {
        { [self] claudeSessionID in DispatchQueue.main.async { MainActor.assumeIsolated { self.afterEnd?(claudeSessionID) } } }
    }
}
