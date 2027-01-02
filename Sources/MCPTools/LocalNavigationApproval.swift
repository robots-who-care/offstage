import Credentials
import Foundation
import OffstageEngine

/// The person's question about a public page's navigation to a local address that the local network fence refused
/// (ofs-e3o): `LocalNavigationAsking` answered through the person approvals (`PersonApproving`, the app's
/// `PersonApprovals`), so the question is the status menu's card and a notification like a login's first fill, and the
/// session window's sidebar while the person has it open.
///
/// - **The question** names the page's site (its registrable domain, as Offstage works it out from the public suffix list;
///   an address or a name the list does not know is shown whole) and the local host, never the address's path or query.
///   The answers are Allow Once, Allow for This Session (that host, in this Claude session) and Deny.
/// - **One question per tab and host**: the subject is the tab's and the host's, so two tabs asking for one host are two
///   questions, each naming its own page's site. Allow for This Session also remembers the host alone
///   (`PersonApproving.allowForSession`), which every tab of the session then reads (`allowsForSession`).
/// - **A pause refuses** before anything else: no question is asked while every session is paused, and a host allowed for
///   the session does not pass meanwhile. The request comes from a page, not from a tool call, so no call is marked as
///   waiting for the person; the pending question itself makes the session's row and the icon say needs you.
/// - **Withdrawn** by canceling the asking task: the approvals take the question off the menu when no call waits on it.
public struct LocalNavigationPersonApproval: LocalNavigationAsking {
    /// The kind of the subjects these questions use, which is all a log line names.
    public static let kind = "local-navigation"
    /// The longest site and host a question shows, in characters.
    static let hostLimit = 80

    let approver: any PersonApproving
    let session: @Sendable () -> String?
    let isPaused: @Sendable () -> Bool
    let suffixes: PublicSuffixList

    /// - Parameters:
    ///   - approver: The app's person approvals.
    ///   - session: The Claude session the browser belongs to, read when a page asks; nil asks nobody.
    ///   - isPaused: Whether the person paused every session; true asks nobody and allows no remembered host.
    public init(approver: any PersonApproving, session: @escaping @Sendable () -> String?, isPaused: @escaping @Sendable () -> Bool,
                suffixes: PublicSuffixList = .bundled) {
        self.approver = approver
        self.session = session
        self.isPaused = isPaused
        self.suffixes = suffixes
    }

    public func canAsk() -> Bool {
        !isPaused() && session() != nil
    }

    public func allowsForSession(_ host: String) -> Bool {
        guard !isPaused(), let session = session() else { return false }
        return approver.isAllowed(Self.hostSubject(host), in: session)
    }

    public func ask(_ question: LocalNavigationQuestion) async -> LocalNavigationDecision {
        if isPaused() { return .paused }
        guard let session = session() else { return .ended }
        switch await approver.ask(request(for: question, session: session)) {
        case .allowed(.allowForSession?), .allowed(nil):
            approver.allowForSession(Self.hostSubject(question.host), in: session)
            return .allowForSession
        case .allowed(.allowOnce?): return .allowOnce
        case .allowed(.deny?), .denied: return .deny
        case .timedOut: return .timedOut
        case .paused: return .paused
        case .sessionEnded, .canceled: return .ended
        }
    }

    /// What Allow for This Session covers: the host, in every tab of the session.
    static func hostSubject(_ host: String) -> String {
        kind + ":" + host
    }

    /// One question's subject: the tab's and the host's, so each tab asks on its own.
    static func subject(for question: LocalNavigationQuestion) -> String {
        kind + ":" + question.tab.rawValue + "/" + question.host
    }

    /// The site the question names for the page: its registrable domain, or its whole host when it has none (an address, a
    /// name the public suffix list does not know); nil when the page has no host.
    func site(of pageHost: String?) -> String? {
        guard let host = pageHost?.trimmingCharacters(in: .whitespaces).lowercased(), !host.isEmpty else { return nil }
        return suffixes.registrableDomain(of: host) ?? host
    }

    /// The question the person reads. The menu, the sidebar and the notification show it in the person's language from
    /// `site` and `destinationHost`; `prompt` and `detail` are the English words the dev hook and a log read.
    public func request(for question: LocalNavigationQuestion, session: String) -> ApprovalRequest {
        let site = site(of: question.pageHost).map { ApprovalText.shown($0, limit: Self.hostLimit) }
        let host = ApprovalText.shown(question.host, limit: Self.hostLimit)
        let prompt = site.map { "Let \($0) open \(host) on your local network?" } ?? "Let a page open \(host) on your local network?"
        let detail = "Offstage stopped a page from opening a device on your local network, such as a router or printer. Allow it "
            + "only if you expect this site to."
        return ApprovalRequest(session: session, subject: Self.subject(for: question), prompt: prompt, detail: detail,
                               choices: [.allowOnce, .allowForSession, .deny], site: site, destinationHost: host)
    }
}
