import Foundation

extension SessionIdleStatus {
    /// The session's last idle tier 3 (ofs-3jg.10), Unload Now, or restore from its record after a relaunch (ofs-3jg.19): when,
    /// why, and what became of its pages, its store and the network process.
    public struct TierThree: Codable, Equatable, Sendable {
        public var at: Date
        /// `idle` (the clock reached tier 3), `unload_now` (the person's Unload Now, or the dev hook) or `relaunch`.
        public var cause: String
        public var idleSeconds: Double
        /// Whether the store was released; false when a tab stayed loaded or a call began (`problem` says which).
        public var storeReleased: Bool
        /// The tabs this pass released first, as tier 2 releases them, by id.
        public var releasedNow: [String]
        public var kept: [TierTwo.Kept]
        /// True when another session on the same profile keeps the store open.
        public var storeShared: Bool?
        /// `ended`, `kept_for_other_sessions` or `left_to_webkit` (`NetworkProcessOutcome`); nil when the store stayed.
        public var networkProcess: String?
        public var elapsedMilliseconds: Double
        public var problem: String?

        public init(at: Date, cause: String, idleSeconds: Double, storeReleased: Bool, releasedNow: [String] = [],
                    kept: [TierTwo.Kept] = [], storeShared: Bool? = nil, networkProcess: String? = nil,
                    elapsedMilliseconds: Double = 0, problem: String? = nil) {
            self.at = at
            self.cause = cause
            self.idleSeconds = idleSeconds
            self.storeReleased = storeReleased
            self.releasedNow = releasedNow
            self.kept = kept
            self.storeShared = storeShared
            self.networkProcess = networkProcess
            self.elapsedMilliseconds = elapsedMilliseconds
            self.problem = problem
        }

        private enum CodingKeys: String, CodingKey {
            case at, cause, kept, problem
            case idleSeconds = "idle_seconds"
            case storeReleased = "store_released"
            case releasedNow = "released_now"
            case storeShared = "store_shared"
            case networkProcess = "network_process"
            case elapsedMilliseconds = "elapsed_ms"
        }
    }
}
