import Credentials
import Foundation

/// The person's approval of agent-owned passkeys (ofs-0y0.19): `PasskeyApproving` answered through the person approvals
/// (`PersonApproving`, the app's `PersonApprovals`), so a passkey question shows under the session's row in Offstage's
/// menu bar menu like a login's first fill.
///
/// - **Creating** a passkey always asks: Allow Once or Deny. Nothing is remembered.
/// - **Signing in** asks at the first use per site (relying party ID) in each Claude session: Allow Once, Allow for This
///   Session (later sign-ins to that site in that session go on without asking, until the session ends) or Deny.
/// - The question names the site and the action, and for a frame embedded in another site, the frame's origin and the
///   top-level origin; never an account, a credential ID or any key material. Such a frame's system notification names
///   the top-level site too and offers no answer, only Show in Menu: the person answers where that line shows.
/// - Anything but an allow refuses: a denial, the time limit, a pause, the session's end, or a request that names no
///   Claude session (a browser the registry no longer knows). The page then gets `NotAllowedError`.
/// - **A pause refuses every request** before anything else, even a sign-in that Allow for This Session covers. The
///   request comes from a page, not from a tool call, so the tool calls' pause gate never sees it, and an earlier allow
///   would otherwise answer it without asking (`PersonApproving.ask` returns at once for an allowed subject).
///
/// The request comes from a page, not from a tool call, so no call is marked as waiting for the person; the pending
/// question itself makes the session's row and the icon say needs you.
public struct PasskeyPersonApproval: PasskeyApproving {
    /// The longest relying party ID and origin a question shows, in characters.
    static let siteLimit = 80

    let approver: any PersonApproving
    let session: @Sendable () async -> String?
    let isPaused: @Sendable () -> Bool
    let log: @Sendable (String) -> Void

    /// - Parameters:
    ///   - approver: The app's person approvals.
    ///   - session: The Claude session the browser asking belongs to, read when a page asks; nil refuses.
    ///   - isPaused: Whether the person paused every session, read when a page asks; true refuses.
    ///   - log: One line when a request is refused before the person is asked, naming no site.
    public init(approver: any PersonApproving, session: @escaping @Sendable () async -> String?,
                isPaused: @escaping @Sendable () -> Bool, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.approver = approver
        self.session = session
        self.isPaused = isPaused
        self.log = log
    }

    public func approve(_ request: PasskeyApprovalRequest) async -> Bool {
        await decide(request) == .allowed
    }

    public func decide(_ request: PasskeyApprovalRequest) async -> PasskeyApprovalDecision {
        if isPaused() {
            log("approval: a passkey request came while every session is paused, so it was refused")
            return .paused
        }
        guard let session = await session() else {
            log("approval: a passkey request came from a browser that belongs to no Claude session, so it was refused")
            return .noSession
        }
        switch await approver.ask(Self.question(for: request, session: session)) {
        case .allowed: return .allowed
        case .denied: return .denied
        case .timedOut: return .timedOut
        case .paused: return .paused
        case .sessionEnded, .canceled: return .canceled
        }
    }

    /// What an allow for the session covers: signing in to one site. Creation has a subject of its own, never remembered,
    /// since it offers no allow for the session.
    static func subject(for request: PasskeyApprovalRequest) -> String {
        switch request.action {
        case .create: "passkey-create:" + request.relyingPartyID
        case .signIn: "passkey-sign-in:" + request.relyingPartyID
        }
    }

    /// The question the person reads in the menu. A frame embedded in another site is named in the question's frame line,
    /// which the menu shows on its own line above the answers.
    public static func question(for request: PasskeyApprovalRequest, session: String) -> ApprovalRequest {
        let site = ApprovalText.shown(request.relyingPartyID, limit: siteLimit)
        let detail: String
        var frameLine: String?
        let prompt: String
        let choices: [ApprovalChoice]
        switch request.action {
        case .create:
            prompt = "Create a passkey for \(site)?"
            detail = "A page asks Offstage to make the agent a passkey for this site. It stays on this Mac; the agent never sees its key."
            choices = [.allowOnce, .deny]
        case .signIn:
            prompt = "Sign in to \(site) with the agent's passkey?"
            detail = "A page asks to use the agent's passkey for this site. The agent never sees its key."
            choices = [.allowOnce, .allowForSession, .deny]
        }
        if request.caller.isCrossOrigin {
            let frame = ApprovalText.shown(PasskeyCaller.serialized(request.caller.origin), limit: siteLimit)
            let top = ApprovalText.shown(PasskeyCaller.serialized(request.caller.topOrigin), limit: siteLimit)
            frameLine = "It comes from a frame of \(frame) inside \(top)."
        }
        // A cross-origin frame's question carries the top page's host to its notification, which names it and offers no
        // answer: the person answers in the menu, where the frame line says where the request comes from.
        return ApprovalRequest(session: session, subject: subject(for: request), prompt: prompt, detail: detail, choices: choices,
                               site: request.relyingPartyID, topSite: request.caller.isCrossOrigin ? request.caller.topOrigin.host : nil,
                               frameLine: frameLine)
    }
}
