import Foundation
import HostShell
import MCPHost
import MCPTools
import RelayWire

/// The app's side of the notifications of the states that wait on the person (ofs-ml8.5, ofs-h85): which waits there
/// are, as the shell's notifier follows them, and what `status --json` and the dev hooks report. The shell imports no
/// tool layer, so every crossing goes through here.
///
/// The waits are every question a call waits on the person for (`PersonApprovals`: a login's first fill in sign_in and
/// fill_totp, a passkey's creation, a passkey's sign-in, and any later kind) and every call waiting for the person to take
/// the page over (`request_human`, counted by the activity as a handoff), and every session with a call waiting on the
/// password manager's own approval (sign_in, fill_totp; `callsWaitingForPasswordManager`, ofs-ml8.30). As for the icon's needs-you state, a detached
/// session's waits do not count: no agent is there for the answer, and its menu row shows no question. A question's wait
/// carries what its notification names (ofs-ab4): the login's title and the site (`ApprovalRequest.itemTitle`, `site`),
/// the top-level site for a question a frame embedded in another site asked (`topSite`: its notification offers no
/// answer), and its id in the menu, which an answer chosen in the notification answers.
enum NotificationWiring {
    /// The notification identifier of a pending approval: its id is unique for the life of the process, and leftovers of
    /// an earlier run are withdrawn at launch.
    static func approvalID(_ pending: PendingApproval) -> String { "offstage.approval.\(pending.id)" }

    /// The notification identifier of a session's handoff.
    static func handoffID(_ claudeSessionID: String) -> String { "offstage.handoff.\(claudeSessionID)" }

    /// The notification identifier of a session's wait on the password manager's approval (ofs-ml8.30).
    static func passwordManagerID(_ claudeSessionID: String) -> String { "offstage.password-manager.\(claudeSessionID)" }

    /// The waits on the person now: each attached session's pending approvals, oldest first, then each attached session
    /// with a call waiting for a handoff that the person has not taken over yet (once they have the page, nothing waits on
    /// them to take it, so its notification is withdrawn). `title` is the session's name as its menu row shows it;
    /// `isRevealed` whether the person is looking at it; `isTakenOver` whether the session's handoff is taken over.
    static func waits(sessions: [HostSessionSummary], pending: [PendingApproval], title: (HostSessionSummary) -> String,
                      isRevealed: (String) -> Bool, isTakenOver: (String) -> Bool = { _ in false }) -> [PersonWait] {
        let attached = Dictionary(sessions.filter { !$0.isDetached }.map { ($0.claudeSessionID, $0) }, uniquingKeysWith: { first, _ in first })
        var waits: [PersonWait] = []
        for approval in pending.sorted(by: { $0.id < $1.id }) {
            guard let session = attached[approval.request.session] else { continue }
            waits.append(PersonWait(id: approvalID(approval), claudeSessionID: session.claudeSessionID, sessionTitle: title(session),
                                    kind: kind(of: approval.request), isSessionRevealed: isRevealed(session.claudeSessionID),
                                    itemTitle: approval.request.itemTitle, site: approval.request.site,
                                    topSite: approval.request.topSite, approvalID: approval.id,
                                    destinationHost: approval.request.destinationHost))
        }
        for session in sessions where !session.isDetached && session.callsWaitingForHandoff > 0 && !isTakenOver(session.claudeSessionID) {
            waits.append(PersonWait(id: handoffID(session.claudeSessionID), claudeSessionID: session.claudeSessionID,
                                    sessionTitle: title(session), kind: .handoff, isSessionRevealed: isRevealed(session.claudeSessionID)))
        }
        // A sign_in or fill_totp call waiting on 1Password's own approval (ofs-ml8.30): one wait per session however many
        // calls wait; the person answers in the password manager, so it has no answers.
        for session in sessions where !session.isDetached && session.callsWaitingForPasswordManager > 0 {
            waits.append(PersonWait(id: passwordManagerID(session.claudeSessionID), claudeSessionID: session.claudeSessionID,
                                    sessionTitle: title(session), kind: .passwordManagerApproval,
                                    isSessionRevealed: isRevealed(session.claudeSessionID)))
        }
        return waits
    }

    /// What a question waits for, from its subject's kind (`LoginApproval.subject`, `PasskeyPersonApproval.subject`,
    /// `LocalNavigationPersonApproval.subject`).
    static func kind(of request: ApprovalRequest) -> PersonWait.Kind {
        switch request.kind {
        case "login": .loginApproval
        case "passkey-create": .passkeyCreation
        case "passkey-sign-in": .passkeySignIn
        case LocalNavigationPersonApproval.kind: .localNavigation
        default: .approval
        }
    }

    /// The notifier as `status --json` and `--dev-notifications` report it.
    static func status(of snapshot: PersonWaitNotifier.Snapshot, changed: Bool? = nil) -> NotificationsStatus {
        NotificationsStatus(
            authorization: snapshot.authorization.rawValue, authorizationRequested: snapshot.authorizationRequested,
            posting: snapshot.posting.rawValue,
            waits: snapshot.waits.map {
                let notification = $0.wait.notification
                // An offer's body says where the old folder was; status names no path, so it reports what waits instead.
                let body = $0.wait.kind == .loginOffer ? $0.wait.kind.reason : notification.body
                return NotificationWaitStatus(id: notification.id, session: notification.claudeSessionID, kind: $0.wait.kind.rawValue,
                                              title: notification.title, body: body, state: $0.state.rawValue,
                                              actions: $0.wait.category?.actions.map(\.title))
            },
            began: snapshot.began, posted: snapshot.posted, withdrawn: snapshot.withdrawn, withheldForTests: snapshot.withheldForTests,
            clicks: snapshot.clicks, lastClick: snapshot.lastClick.map(clickStatus), answers: snapshot.answers,
            lastAnswer: snapshot.lastAnswer.map { answerStatus($0) }, changed: changed)
    }

    static func clickStatus(_ click: PersonWaitNotifier.Click) -> NotificationClickStatus {
        NotificationClickStatus(id: click.id, session: click.claudeSessionID, response: click.opening.response, rehearsal: click.rehearsal,
                                personSpan: click.opening.personSpan, firstRowSession: click.opening.firstRowSession,
                                action: click.response == .click ? nil : click.response.name,
                                highlight: click.opening.highlightName, highlightRoute: click.opening.highlightRoute?.rawValue,
                                highlightResult: click.opening.highlightResult?.rawValue)
    }

    /// An answer chosen in a notification's Options as `status` and the dev hook report it. `answered` overrides the
    /// notifier's for the dev hook, which answers through its own approval path when asked.
    static func answerStatus(_ answer: PersonWaitNotifier.Answer, answered: Bool? = nil) -> NotificationAnswerStatus {
        NotificationAnswerStatus(id: answer.id, session: answer.claudeSessionID, choice: answer.choice.rawValue, approval: answer.approvalID,
                                 offered: answer.isOffered, rehearsal: answer.rehearsal, personSpan: answer.personSpan,
                                 answered: answered ?? answer.answered, reason: answer.reason)
    }
}
