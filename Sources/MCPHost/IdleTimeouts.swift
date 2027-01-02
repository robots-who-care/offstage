import Foundation

/// The idle-unload tiers (ofs-3jg.4; docs/architecture.md, "Idle timer and tier 1"), in the order a session reaches them.
///
/// - Tier 1: every page of the session that is live, or whose view was live, goes back to hidden hosting, so its process can
///   suspend (ofs-3jg.5).
/// - Tier 2: the session's views are released, its tabs recorded for a restore (ofs-3jg.8).
/// - Tier 3: the session's store is released (ofs-3jg.10; a named hook that only logs).
public enum IdleTier: Int, Sendable, Equatable, Comparable, CaseIterable, Codable {
    case one = 1
    case two = 2
    case three = 3

    public static func < (lhs: IdleTier, rhs: IdleTier) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// How long a session must be idle before it reaches each tier, counted from the start of its idle period: the end of its
/// last tool call, or of the person's last interaction with it. The one place the values come from.
public struct IdleTimeouts: Sendable, Equatable {
    public var tierOne: Duration
    public var tierTwo: Duration
    public var tierThree: Duration

    /// The product's values: tier 1 at 60 s, tier 2 at 30 min, tier 3 at 8 h. Tier 1 is the pages' return to hidden hosting;
    /// 60 s keeps a page the agent is still working through live between its calls, and a suspended page wakes in well under
    /// a second. Tier 3 at 8 h keeps session-only logins through a working day.
    public static let standard = IdleTimeouts(tierOne: .seconds(60), tierTwo: .seconds(30 * 60), tierThree: .seconds(8 * 60 * 60))

    public init(tierOne: Duration, tierTwo: Duration, tierThree: Duration) {
        self.tierOne = tierOne
        self.tierTwo = tierTwo
        self.tierThree = tierThree
    }

    /// The delay before `tier`.
    public func delay(of tier: IdleTier) -> Duration {
        switch tier {
        case .one: tierOne
        case .two: tierTwo
        case .three: tierThree
        }
    }

    /// Whether every delay is positive and each tier comes no earlier than the one before it.
    public var isOrdered: Bool { tierOne > .zero && tierOne <= tierTwo && tierTwo <= tierThree }

    /// At most this many sessions keep their pages loaded (ofs-3jg.2): when one more loads (its first browser, or a restore
    /// from tier 2), the least recently used idle session goes to tier 2 first (`SessionRegistry+IdleUnload.swift`).
    public static let loadedSessionCap = 10

    /// `duration` in seconds.
    public static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}

/// What the dev hook `offstage-mcp --dev-idle` asks of one session's idle clock (ofs-3jg.4): shorter (or longer) timeouts for
/// that session alone, the product's values back, or only its state. A setting is kept in memory only, and goes with the
/// session.
public enum IdleDevRequest: Sendable, Equatable {
    /// These timeouts for the session; the clock starts a new idle period from now unless it is paused.
    case set(IdleTimeouts)
    /// The product's timeouts again (`IdleTimeouts.standard`), also from now.
    case standard
    /// Only the session's idle state.
    case status
    /// The app's loaded-session cap (ofs-3jg.8): this many sessions at most keep their pages loaded, for the whole app (not
    /// the session) until `cap=default` or a quit; nil puts `IdleTimeouts.loadedSessionCap` back. Answers the session's idle
    /// state like the others.
    case cap(Int?)
    /// Takes the session to idle tier 3 at once, as the menu's Unload Now does (ofs-3jg.10); answers its idle state after.
    case unloadNow

    /// The most sessions a dev cap may allow.
    static let largestCap = 100

    /// The most a dev setting may ask for, per tier: a day.
    static let longest: Double = 24 * 60 * 60

    /// Parses `status`, `default`, `unload`, `cap=<sessions>` (1 to 100) or `cap=default`, or one to three delays in seconds separated
    /// by commas (tier 1, then tier 2, then tier 3; decimals allowed). A tier left out keeps its product value. Nil when a
    /// value is not a positive number of at most a day or the tiers would come out of order.
    public init?(_ text: String) {
        switch text {
        case "status": self = .status
        case "default": self = .standard
        case "unload": self = .unloadNow
        case "cap=default": self = .cap(nil)
        case _ where text.hasPrefix("cap="):
            guard let sessions = Int(text.dropFirst("cap=".count)), (1...Self.largestCap).contains(sessions) else { return nil }
            self = .cap(sessions)
        default:
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            guard (1...3).contains(parts.count) else { return nil }
            var delays: [Duration] = []
            for part in parts {
                guard let seconds = Double(part), seconds.isFinite, seconds > 0, seconds <= Self.longest else { return nil }
                delays.append(.milliseconds(Int64((seconds * 1000).rounded())))
            }
            let standard = IdleTimeouts.standard
            let timeouts = IdleTimeouts(tierOne: delays[0], tierTwo: delays.count > 1 ? delays[1] : standard.tierTwo,
                                        tierThree: delays.count > 2 ? delays[2] : standard.tierThree)
            guard timeouts.isOrdered else { return nil }
            self = .set(timeouts)
        }
    }
}
