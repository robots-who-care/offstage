import Foundation

/// What a copy of the app that launchd did not start hands to launchd's copy before it exits (ofs-y16).
///
/// Only one Offstage process runs at a time, and it is the one launchd starts for the launch agent: the only process that
/// may listen on the Mach service, so the only one helpers reach. A copy a person started (Finder, `open`, Spotlight, an
/// `offstage://` link) asks launchd's copy to do what it was launched for, then exits before it shows anything. The
/// request carries no more than Launch Services would have sent the running app: a reopen, or the links' addresses,
/// which launchd's copy reads as strictly as links it gets from Launch Services. So a hand-over can do nothing a link or
/// a reopen cannot, and nothing in it lifts a pause.
public struct HandOverRequest: Codable, Equatable, Sendable {
    /// What the person's launch was for.
    public enum Action: String, Codable, Sendable, CaseIterable {
        /// A launch from Finder, Spotlight, the Dock or `open`: answered as a reopen (the status menu, the fallback window,
        /// or the first run if it was never shown).
        case reopen
        /// A launch Launch Services made to open `offstage://` links: each runs as a link sent to the running app.
        case links
        /// Nothing to do there: a launch that asked to stay unseen, or a copy that steps aside once the person is done
        /// with it.
        case none
    }

    public var action: Action
    /// The links' addresses as Launch Services gave them, in order; empty unless `action` is `links`.
    public var links: [String]
    /// The process that sent the links to the copy handing over, as `name (pid N)`, for the log only.
    public var linkSender: String?
    /// The process handing over.
    public var processID: Int
    /// When the request was sent, as `ProcessInfo.systemUptime` (the same clock in every process on the Mac), and how
    /// many seconds the sender waits for the answer. Past that the sender has given up and runs itself, so launchd's
    /// copy refuses a request that reaches it that late rather than act on a launch the sender already answered.
    public var sentAt: Double
    public var answerWithin: Double

    /// The most links one hand-over carries; Launch Services sends a launch's links in one event, normally one.
    public static let maximumLinks = 16
    /// The longest link address carried; a reveal link is under 300 characters.
    public static let maximumLinkLength = 2048
    /// The longest sender text carried.
    public static let maximumSenderLength = 200

    public init(action: Action, links: [String] = [], linkSender: String? = nil, processID: Int, sentAt: Double = 0,
                answerWithin: Double = 0) {
        self.action = action
        self.links = links
        self.linkSender = linkSender
        self.processID = processID
        self.sentAt = sentAt
        self.answerWithin = answerWithin
    }

    /// True when, at `now` on the same clock as `sentAt`, the sender is still waiting for the answer, with `margin`
    /// seconds left for the answer to reach it.
    public func isStillAwaited(now: Double, margin: Double) -> Bool {
        now >= sentAt && now - sentAt <= answerWithin - margin
    }

    /// Why launchd's copy will not act on this request, or nil when it is within bounds. The reason repeats nothing from
    /// the request.
    public var problem: String? {
        switch action {
        case .links:
            if links.isEmpty { return "a links hand-over carries no link" }
            if links.count > Self.maximumLinks { return "more than \(Self.maximumLinks) links" }
            if links.contains(where: { $0.utf8.count > Self.maximumLinkLength }) {
                return "a link is longer than \(Self.maximumLinkLength) bytes"
            }
        case .reopen, .none:
            if !links.isEmpty { return "a \(action.rawValue) hand-over carries links" }
        }
        if let linkSender, linkSender.utf8.count > Self.maximumSenderLength {
            return "the sender is longer than \(Self.maximumSenderLength) bytes"
        }
        return nil
    }

    private enum CodingKeys: String, CodingKey {
        case action
        case links
        case linkSender = "link_sender"
        case processID = "pid"
        case sentAt = "sent_at"
        case answerWithin = "answer_within"
    }
}

/// launchd's copy's answer to a hand-over. `accepted` means it has taken the request and will act on it once its own
/// launch has finished; the copy handing over may exit.
public struct HandOverAcknowledgment: Codable, Equatable, Sendable {
    public var accepted: Bool
    /// The process of launchd's copy, which the copy handing over gives activation to.
    public var appProcessID: Int
    /// Why the request was refused; nil when accepted.
    public var reason: String?

    public init(accepted: Bool, appProcessID: Int, reason: String? = nil) {
        self.accepted = accepted
        self.appProcessID = appProcessID
        self.reason = reason
    }

    private enum CodingKeys: String, CodingKey {
        case accepted
        case appProcessID = "app_pid"
        case reason
    }
}
