/// One helper process an engine runs for a session.
public struct EngineProcess: Sendable, Equatable, Codable {
    public enum Role: String, Sendable, Codable { case webContent = "web-content", networking, gpu }
    public enum State: String, Sendable, Codable { case foreground, background, suspended, unknown }

    public var pid: Int
    public var role: Role
    public var state: State
    /// User plus system CPU time since the process started.
    public var cpuSeconds: Double
    public var footprintBytes: UInt64
    /// How long the engine kept the process suspended; nil for roles that are never suspended.
    public var suspendedSeconds: Double?
    /// The process macOS holds responsible for this one; nil when that cannot be asked.
    public var responsiblePID: Int?

    public init(
        pid: Int, role: Role, state: State, cpuSeconds: Double, footprintBytes: UInt64,
        suspendedSeconds: Double?, responsiblePID: Int?
    ) {
        self.pid = pid
        self.role = role
        self.state = state
        self.cpuSeconds = cpuSeconds
        self.footprintBytes = footprintBytes
        self.suspendedSeconds = suspendedSeconds
        self.responsiblePID = responsiblePID
    }
}

/// Seconds spent in each hosting state. See `TimeInState` in RelayWire for what each means.
public struct HostingTimes: Sendable, Equatable, Codable {
    public var hidden: Double
    public var live: Double
    public var unloaded: Double

    public init(hidden: Double = 0, live: Double = 0, unloaded: Double = 0) {
        self.hidden = hidden
        self.live = live
        self.unloaded = unloaded
    }
}

/// What an engine reports about one session for `status --json`.
public struct EngineSessionDiagnostics: Sendable, Equatable, Codable {
    public var hosting: HostingMode
    public var tabCount: Int
    public var times: HostingTimes
    /// The WebContent processes that serve the session's tabs, one per pid.
    public var processes: [EngineProcess]
    /// Nil when the engine has no audio control.
    public var silence: SilenceDiagnostics?
    /// Hosting switches the engine made on its own, newest last: the abandoned-call fallback (ofs-zrb) replacing a hidden
    /// page's view, or saying why it did not, a screenshot's live detour (ofs-5uz.11), two reports each: to live, and
    /// back to hidden, and going live on demand (ofs-57v.15): the switch to live, its reason naming the trigger and the
    /// cause, and the return to hidden in place when the tab loaded a page on another host. Nil or empty when there were
    /// none.
    public var automaticSwitches: [HostingSwitchReport]?

    public init(hosting: HostingMode, tabCount: Int, times: HostingTimes, processes: [EngineProcess], silence: SilenceDiagnostics?,
                automaticSwitches: [HostingSwitchReport]? = nil) {
        self.hosting = hosting
        self.tabCount = tabCount
        self.times = times
        self.processes = processes
        self.silence = silence
        self.automaticSwitches = automaticSwitches
    }
}

/// Per-session diagnostics, its own protocol so engines that run no processes are unaffected.
public protocol SessionDiagnosing: BrowserEngine {
    /// The session's hosting, time in each state, processes and silence state.
    func diagnostics(of session: SessionID) async throws(EngineError) -> EngineSessionDiagnostics
}
