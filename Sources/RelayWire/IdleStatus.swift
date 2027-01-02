import Foundation

/// A session's idle clock (ofs-3jg.4) and its last tier 1 (ofs-3jg.5), as `status --json` reports it under the session's
/// `idle` key.
public struct SessionIdleStatus: Codable, Equatable, Sendable {
    /// What the clock is doing.
    public enum State: String, Codable, Equatable, Sendable {
        /// No call of the session has ended yet, so no idle period has begun.
        case notStarted = "not_started"
        /// The session is idle: `nextTier` comes at `dueAt` unless a call or the person comes first.
        case running
        /// Something holds the clock (`pausedBecause`); a new idle period begins when it ends.
        case paused
        /// Every tier was reached in this idle period.
        case done
    }

    /// Why the clock does not run.
    public enum Pause: String, Codable, Equatable, Sendable, CaseIterable {
        /// A tool call of the session is in flight.
        case call
        /// The person has the session open in its window.
        case revealed
        /// A `request_human` handoff of the session is open.
        case handoff
        /// A question of the session waits for the person's answer.
        case question
    }

    /// A tier reached in the current idle period.
    public struct Reached: Codable, Equatable, Sendable {
        public var tier: Int
        public var at: Date

        public init(tier: Int, at: Date) {
            self.tier = tier
            self.at = at
        }
    }

    /// The timeouts the session's clock uses, in seconds from the start of an idle period.
    public struct Timeouts: Codable, Equatable, Sendable {
        public var tier1Seconds: Double
        public var tier2Seconds: Double
        public var tier3Seconds: Double
        /// `standard` (the product's values) or `dev` (the dev hook `offstage-mcp --dev-idle` set them for this session).
        public var source: String

        public init(tier1Seconds: Double, tier2Seconds: Double, tier3Seconds: Double, source: String) {
            self.tier1Seconds = tier1Seconds
            self.tier2Seconds = tier2Seconds
            self.tier3Seconds = tier3Seconds
            self.source = source
        }

        private enum CodingKeys: String, CodingKey {
            case source
            case tier1Seconds = "tier1_s"
            case tier2Seconds = "tier2_s"
            case tier3Seconds = "tier3_s"
        }
    }

    /// The session's last tier 1: when it ran, how long the session had been idle, and what each page's switch back to hidden
    /// did (the hosting switch's report, its reason starting with the idle cause).
    public struct TierOne: Codable, Equatable, Sendable {
        public var at: Date
        public var idleSeconds: Double
        public var tabs: [SessionStatus.AutomaticSwitch]
        /// Why the switch did not run, in Offstage's words (the person had the session open, a call began); nil when it ran.
        public var problem: String?

        public init(at: Date, idleSeconds: Double, tabs: [SessionStatus.AutomaticSwitch], problem: String? = nil) {
            self.at = at
            self.idleSeconds = idleSeconds
            self.tabs = tabs
            self.problem = problem
        }

        private enum CodingKeys: String, CodingKey {
            case at, tabs, problem
            case idleSeconds = "idle_seconds"
        }
    }

    public var state: State
    /// When the current idle period began: the end of the session's last call or of the person's last interaction with it.
    /// Nil while the clock does not run.
    public var idleSince: Date?
    /// Why the clock does not run; nil unless `state` is `paused`.
    public var pausedBecause: [Pause]?
    /// The next tier and when it comes; nil unless `state` is `running`.
    public var nextTier: Int?
    public var dueAt: Date?
    /// The tiers reached in the current idle period, in order; nil when none was.
    public var reached: [Reached]?
    public var timeouts: Timeouts
    /// The last tier 1 the session went through, kept after a new idle period begins; nil before the first.
    public var lastTier1: TierOne?
    /// True while idle tier 2 has released the session's views and no call has restored them (ofs-3jg.8); nil otherwise.
    public var unloaded: Bool?
    /// The last tier 2 and the last restore (`IdleUnloadStatus.swift`), kept after a new idle period begins; nil before the
    /// first.
    public var lastTier2: TierTwo?
    public var lastRestore: Restore?
    /// True while idle tier 3, Unload Now or a relaunch has released the session's store and no call has made a new browser
    /// (ofs-3jg.10, ofs-3jg.19); nil otherwise. The last such pass (`IdleStoreStatus.swift`), kept after a restore.
    public var storeReleased: Bool?
    public var lastTier3: TierThree?

    public init(state: State, idleSince: Date? = nil, pausedBecause: [Pause]? = nil, nextTier: Int? = nil, dueAt: Date? = nil,
                reached: [Reached]? = nil, timeouts: Timeouts, lastTier1: TierOne? = nil, unloaded: Bool? = nil,
                lastTier2: TierTwo? = nil, lastRestore: Restore? = nil, storeReleased: Bool? = nil, lastTier3: TierThree? = nil) {
        self.state = state
        self.idleSince = idleSince
        self.pausedBecause = pausedBecause
        self.nextTier = nextTier
        self.dueAt = dueAt
        self.reached = reached
        self.timeouts = timeouts
        self.lastTier1 = lastTier1
        self.unloaded = unloaded
        self.lastTier2 = lastTier2
        self.lastRestore = lastRestore
        self.storeReleased = storeReleased
        self.lastTier3 = lastTier3
    }

    private enum CodingKeys: String, CodingKey {
        case state, reached, timeouts, unloaded
        case idleSince = "idle_since"
        case pausedBecause = "paused_because"
        case nextTier = "next_tier"
        case dueAt = "due_at"
        case lastTier1 = "last_tier1"
        case lastTier2 = "last_tier2"
        case lastRestore = "last_restore"
        case storeReleased = "store_released"
        case lastTier3 = "last_tier3"
    }
}
