import Foundation

/// Idle tier 2 and its restore across the app (ofs-3jg.8, ofs-3jg.11), as `status --json` reports it under `idle_unload`: the
/// loaded-session cap, how many sessions have pages loaded or released, the restore times over the app's run, and the cap's
/// last choice.
public struct IdleUnloadStatus: Codable, Equatable, Sendable {
    /// Restore times over the app's run, in milliseconds.
    public struct RestoreTimes: Codable, Equatable, Sendable {
        public var count: Int
        public var p50Milliseconds: Double
        public var p95Milliseconds: Double
        public var lastMilliseconds: Double

        public init(count: Int, p50Milliseconds: Double, p95Milliseconds: Double, lastMilliseconds: Double) {
            self.count = count
            self.p50Milliseconds = p50Milliseconds
            self.p95Milliseconds = p95Milliseconds
            self.lastMilliseconds = lastMilliseconds
        }

        private enum CodingKeys: String, CodingKey {
            case count
            case p50Milliseconds = "p50_ms"
            case p95Milliseconds = "p95_ms"
            case lastMilliseconds = "last_ms"
        }
    }

    /// The cap's last choice: a session loaded while the cap was reached, and which session went to tier 2 for it.
    public struct CapRelease: Codable, Equatable, Sendable {
        public var at: Date
        /// The Claude session whose views were released, or nil when no session was idle (the app went over the cap).
        public var released: String?
        /// The Claude session that was loading.
        public var loading: String
        public var reason: String

        public init(at: Date, released: String?, loading: String, reason: String) {
            self.at = at
            self.released = released
            self.loading = loading
            self.reason = reason
        }
    }

    public var loadedSessionCap: Int
    /// `standard`, or `dev` when `offstage-mcp --dev-idle cap=<n>` set it.
    public var capSource: String
    /// Sessions with pages loaded, as the cap counts them.
    public var loadedSessions: Int
    /// Sessions whose views idle tier 2 released and no call has restored yet.
    public var unloadedSessions: Int
    public var restores: RestoreTimes?
    public var lastCapRelease: CapRelease?
    /// Why the session records could not be written to the state folder; nil while they can.
    public var recordsProblem: String?
    /// Sessions whose store idle tier 3, Unload Now or a relaunch released, and no call has opened again (ofs-3jg.10); nil
    /// when none.
    public var storeReleasedSessions: Int?
    /// Sessions this launch brought back from their records on disk (ofs-3jg.19); nil when none.
    public var sessionsRestoredAtLaunch: Int?
    /// Page processes that ended on their own (a crash, or memory pressure) over the app's run (ofs-3jg.13); nil when none.
    /// Offstage's own endings (idle unload, a close) are not counted.
    public var webContentCrashes: Int?

    public init(loadedSessionCap: Int, capSource: String, loadedSessions: Int, unloadedSessions: Int,
                restores: RestoreTimes? = nil, lastCapRelease: CapRelease? = nil, recordsProblem: String? = nil,
                storeReleasedSessions: Int? = nil, sessionsRestoredAtLaunch: Int? = nil, webContentCrashes: Int? = nil) {
        self.loadedSessionCap = loadedSessionCap
        self.capSource = capSource
        self.loadedSessions = loadedSessions
        self.unloadedSessions = unloadedSessions
        self.restores = restores
        self.lastCapRelease = lastCapRelease
        self.recordsProblem = recordsProblem
        self.storeReleasedSessions = storeReleasedSessions
        self.sessionsRestoredAtLaunch = sessionsRestoredAtLaunch
        self.webContentCrashes = webContentCrashes
    }

    private enum CodingKeys: String, CodingKey {
        case restores
        case loadedSessionCap = "loaded_session_cap"
        case capSource = "cap_source"
        case loadedSessions = "loaded_sessions"
        case unloadedSessions = "unloaded_sessions"
        case lastCapRelease = "last_cap_release"
        case recordsProblem = "records_problem"
        case storeReleasedSessions = "store_released_sessions"
        case sessionsRestoredAtLaunch = "sessions_restored_at_launch"
        case webContentCrashes = "webcontent_crashes"
    }
}

extension SessionIdleStatus {
    /// The session's last idle tier 2 (ofs-3jg.8): when, why, the tabs it recorded and released, and the ones it left loaded.
    public struct TierTwo: Codable, Equatable, Sendable {
        public struct Kept: Codable, Equatable, Sendable {
            public var tab: String
            public var reason: String

            public init(tab: String, reason: String) {
                self.tab = tab
                self.reason = reason
            }
        }

        public var at: Date
        /// `idle` (the clock reached tier 2), `loaded_session_cap` (another session loaded while the cap was reached), or
        /// `tier3` or `unload_now` (idle tier 3 or the person's Unload Now released pages still loaded, ofs-3jg.10).
        public var cause: String
        public var idleSeconds: Double
        /// The tabs recorded and released, by id: while the session is unloaded, every tab its unload holds released, those of
        /// an earlier pass in it too.
        public var released: [String]
        public var kept: [Kept]
        public var elapsedMilliseconds: Double
        /// Why nothing was released, in Offstage's words; nil when the release ran.
        public var problem: String?

        public init(at: Date, cause: String, idleSeconds: Double, released: [String], kept: [Kept], elapsedMilliseconds: Double,
                    problem: String? = nil) {
            self.at = at
            self.cause = cause
            self.idleSeconds = idleSeconds
            self.released = released
            self.kept = kept
            self.elapsedMilliseconds = elapsedMilliseconds
            self.problem = problem
        }

        private enum CodingKeys: String, CodingKey {
            case at, cause, released, kept, problem
            case idleSeconds = "idle_seconds"
            case elapsedMilliseconds = "elapsed_ms"
        }
    }

    /// The session's last restore of its released tabs (ofs-3jg.11).
    public struct Restore: Codable, Equatable, Sendable {
        public struct Tab: Codable, Equatable, Sendable {
            public var tab: String
            /// `history`, `address`, `blank` or `failed` (`RestoredTab.Outcome`).
            public var outcome: String
            public var problem: String?

            public init(tab: String, outcome: String, problem: String? = nil) {
                self.tab = tab
                self.outcome = outcome
                self.problem = problem
            }
        }

        public var at: Date
        public var elapsedMilliseconds: Double
        public var tabs: [Tab]
        public var problem: String?

        public init(at: Date, elapsedMilliseconds: Double, tabs: [Tab], problem: String? = nil) {
            self.at = at
            self.elapsedMilliseconds = elapsedMilliseconds
            self.tabs = tabs
            self.problem = problem
        }

        private enum CodingKeys: String, CodingKey {
            case at, tabs, problem
            case elapsedMilliseconds = "elapsed_ms"
        }
    }
}
