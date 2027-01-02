import Foundation

/// What the menubar needs from the registry: the sessions and what each is doing, whether an
/// agent is acting, and whether a helper has died under a live session.
public struct HostActivity: Sendable, Equatable {
    public var sessionCount: Int
    public var callsInFlight: Int
    /// Pids of helpers that last attached to a session and are no longer running.
    public var deadHelperPIDs: [Int]
    /// Every session, attached ones first, in the order they first attached.
    public var sessions: [HostSessionSummary]

    public init(
        sessionCount: Int, callsInFlight: Int, deadHelperPIDs: [Int], sessions: [HostSessionSummary] = []
    ) {
        self.sessionCount = sessionCount
        self.callsInFlight = callsInFlight
        self.deadHelperPIDs = deadHelperPIDs
        self.sessions = sessions
    }

    /// Sessions with at least one call blocked on the human.
    public var sessionsWaitingForHuman: Int { sessions.filter { $0.callsWaitingForHuman > 0 }.count }
}

/// One session as the menubar lists it: plain facts, no wording. `HostShell` turns them into rows.
public struct HostSessionSummary: Sendable, Equatable {
    public var claudeSessionID: String
    /// The name the agent gave the session, nil while it has none.
    public var sessionName: String?
    /// The last path component of the project directory, or of the working directory without one.
    public var projectFolder: String
    /// The session's profile (ofs-5mq.1), or `noProfile` when Offstage refused to choose one.
    public var profile: String
    /// The newest tab's title, or its host when the page has no title; nil with no tab.
    public var tabTitle: String?
    public var isDetached: Bool
    /// When a detached session ends unless extended.
    public var keepUntil: Date?
    public var callsWorking: Int
    public var callsWaitingForHuman: Int
    /// The calls among `callsWaitingForHuman` that are handoffs (`request_human`), each a wait on the person that posts a
    /// notification (ofs-ml8.5); a call waiting on a question is counted by the question instead.
    public var callsWaitingForHandoff: Int
    /// The calls among `callsWaitingForHuman` that wait on the password manager's approval (1Password's panel), each a wait
    /// on the person that posts its own notification (ofs-ml8.30).
    public var callsWaitingForPasswordManager: Int
    /// Whether the session is read-only (ofs-5uz.32).
    public var isReadOnly: Bool
    /// The session's profile identity (`ProfileIdentity.storeKey`), which the profile's settings are keyed by; nil when
    /// Offstage refused to choose a profile (ofs-ml8.9).
    public var profileStoreKey: String?
    /// The pending offer to carry a moved folder's saved logins over to the session's profile (ofs-bkw); nil when there is
    /// none. The same offer is on every session of the profile.
    public var savedLoginsOffer: SavedLoginsOffer?

    /// What the menu shows for a session whose profile Offstage refused to choose (`status --json` says why).
    public static let noProfile = "no profile"

    public init(
        claudeSessionID: String, sessionName: String? = nil, projectFolder: String, profile: String, tabTitle: String? = nil,
        isDetached: Bool = false, keepUntil: Date? = nil, callsWorking: Int = 0, callsWaitingForHuman: Int = 0,
        isReadOnly: Bool = false, profileStoreKey: String? = nil, callsWaitingForHandoff: Int = 0,
        savedLoginsOffer: SavedLoginsOffer? = nil, callsWaitingForPasswordManager: Int = 0
    ) {
        self.callsWaitingForPasswordManager = callsWaitingForPasswordManager
        self.savedLoginsOffer = savedLoginsOffer
        self.callsWaitingForHandoff = callsWaitingForHandoff
        self.profileStoreKey = profileStoreKey
        self.isReadOnly = isReadOnly
        self.claudeSessionID = claudeSessionID
        self.sessionName = sessionName
        self.projectFolder = projectFolder
        self.profile = profile
        self.tabTitle = tabTitle
        self.isDetached = isDetached
        self.keepUntil = keepUntil
        self.callsWorking = callsWorking
        self.callsWaitingForHuman = callsWaitingForHuman
    }
}

extension MCPHostService {
    /// The registry's current activity. Reads the ledger and the call counters, never waits on the engine.
    public func activity() -> HostActivity {
        let snapshot = ledger.snapshot()
        let deadHelpers = snapshot.sessions
            .filter { $0.state == .attached && !StatusReporter.processIsAlive($0.lastHelperPID) }
            .map(\.lastHelperPID)
        return HostActivity(
            sessionCount: snapshot.sessions.count, callsInFlight: callActivity.callsInFlight, deadHelperPIDs: deadHelpers,
            sessions: Self.summaries(of: snapshot.sessions, calls: callActivity.callsBySession(),
                                     offers: ledger.carryOver?.offers() ?? [:]))
    }

    /// The menubar's view of the ledger's records: attached sessions first, each group in the
    /// order the sessions first attached (the records arrive in that order).
    static func summaries(
        of records: [AttachmentLedger.SessionRecord], calls: [String: ToolCallActivity.SessionCalls],
        offers: [String: SavedLoginsOffer] = [:]
    ) -> [HostSessionSummary] {
        let summaries = records.map { record in
            let sessionCalls = calls[record.claudeSessionID] ?? ToolCallActivity.SessionCalls()
            let storeKey = record.profileChoice?.resolution.profile?.identity.storeKey
            return HostSessionSummary(
                claudeSessionID: record.claudeSessionID, sessionName: record.sessionName, projectFolder: projectFolder(of: record),
                profile: record.profile ?? HostSessionSummary.noProfile, tabTitle: tabTitle(of: record),
                isDetached: record.state == .detached, keepUntil: record.state == .detached ? record.keepUntil : nil,
                callsWorking: sessionCalls.working, callsWaitingForHuman: sessionCalls.waitingForHuman,
                isReadOnly: record.readOnly != nil, profileStoreKey: storeKey,
                callsWaitingForHandoff: sessionCalls.waitingForHandoff, savedLoginsOffer: storeKey.flatMap { offers[$0] },
                callsWaitingForPasswordManager: sessionCalls.waitingForPasswordManager)
        }
        return summaries.filter { !$0.isDetached } + summaries.filter(\.isDetached)
    }

    private static func projectFolder(of record: AttachmentLedger.SessionRecord) -> String {
        let directory = record.projectDirectory ?? record.currentDirectory
        let name = URL(fileURLWithPath: directory).lastPathComponent
        return name.isEmpty ? directory : name
    }

    private static func tabTitle(of record: AttachmentLedger.SessionRecord) -> String? {
        guard let tab = record.tabs.last else { return nil }
        if let title = tab.title, !title.isEmpty { return title }
        return tab.url?.host ?? tab.url?.absoluteString
    }
}
