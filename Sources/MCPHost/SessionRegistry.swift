import Foundation
import MCPTools
import OffstageEngine

/// Why a registry call failed.
public enum SessionRegistryError: Error, Equatable, CustomStringConvertible, Sendable {
    /// The helper had no `CLAUDE_CODE_SESSION_ID`, so there is no session to map it to.
    case anonymousCaller
    /// The Claude session never attached, or has been ended.
    case unknownSession(String)
    /// Offstage refused to choose the session's profile (ofs-5mq.1); the problem says why and who fixes it.
    case profileRefused(ProfileProblem)
    /// A call named no tab while the session has this many open tabs the agent opened, more than one
    /// (ofs-5uz.28). `resolveTab` turns it into a `TabRequiredRefusal` that lists the tabs.
    case tabRequired(agentTabs: Int)
    case engine(EngineError)

    public var description: String {
        switch self {
        case .anonymousCaller: "the caller has no Claude session id"
        case .unknownSession(let id): "no Offstage session for Claude session \(id)"
        case .profileRefused(let problem): problem.message
        case .tabRequired(let agentTabs): "\(agentTabs) agent tabs are open, so the call must name its tab"
        case .engine(let error): String(describing: error)
        }
    }
}

/// Maps `CLAUDE_CODE_SESSION_ID` to a browser session: profile, data store, tabs and timers.
///
/// - A helper disconnecting is a detach (`AttachmentLedger`); the same id reattaches to the same
///   engine session and the same tab ids, and a new id gets a fresh one.
/// - The profile is chosen when the helper attaches (`AttachmentLedger.attach`, through the
///   ledger's `ProfileSelector`) and recorded then; the browser is created on that profile. A
///   reattach with another profile closes a browser on the old one (`retireBrowser`).
/// - The engine session is created on the first call that needs it, not at hello, so a connection
///   that only lists tools never builds a browser. Its storage is the profile's (`ProfileStorage`): with the app's
///   store map, the profile's one persistent store, which the engine keeps open for every session on it (ofs-5mq.2).
/// - Everything goes through `BrowserEngine`; nothing here touches WebKit or the disk. A session that
///   ends for good has its spill folder deleted through the `SpillPruning` seam (`end`, and
///   `connectionEnded` for a connection's own folder), so the files are removed by the tool layer's
///   store, not here.
/// - State lives in the ledger only. The actor holds just the plumbing: in-flight creations and
///   the tasks that copy engine events into the ledger.
public actor SessionRegistry {
    nonisolated let ledger: AttachmentLedger
    let engine: any BrowserEngine
    let storage: ProfileStorage
    /// What each profile allows (ofs-5uz.7): read on every call that a profile can switch off.
    let policies: any ProfilePolicyProviding
    /// Deletes the spill folder of a session that ended for good, and of a connection that ended; nil keeps every
    /// folder (tests that check no files).
    let spill: (any SpillPruning)?
    private let now: @Sendable () -> Date
    /// Called after a session gets a new name, so the menubar can show it at once instead of at
    /// its next once-a-second refresh. Runs on the registry's actor; it must only schedule work.
    let sessionNamed: @Sendable () -> Void
    /// Called with the Claude session id whenever `end` forgets a session (`/clear`, End Session, expiry, the dev hook), before
    /// its browser is unloaded: the app's approvals end the session's waiting questions and forget its allows (ofs-ml8.8).
    /// The `close` tool keeps the session, so it does not call it. Runs on the registry's actor; it must not wait.
    let sessionEnded: @Sendable (String) -> Void
    /// Each session's idle clock and its tiers (ofs-3jg.4, ofs-3jg.5; `SessionRegistry+Idle.swift`); nil runs none. The app's
    /// launch starts it (`startIdleClock`).
    public nonisolated let idle: SessionIdleClock?
    /// Idle tier 2 across the app (ofs-3jg.8, `SessionRegistry+IdleUnload.swift`): the loaded-session cap, the restore times
    /// and the session records on disk.
    public nonisolated let idleUnloads = IdleUnloadBook()
    /// Each session's calls running now but `close`, counted by the host (`MCPHostService` hands it to the connection
    /// servers): `closeSession` refuses while any runs.
    nonisolated let runningCalls = SessionCallCounter()
    /// Idle tier 2's releases and restores in flight, per Claude session: a call waits for them (`restoreReleasedTabs`).
    var idleReleases: [String: Task<Bool, Never>] = [:]
    var idleRestores: [String: Task<Void, Never>] = [:]
    /// The WebContent crash recovery in flight, per Claude session (ofs-3jg.13, `SessionRegistry+Crash.swift`): callers that
    /// arrive together share it.
    var crashRecoveries: [String: Task<Void, Never>] = [:]

    var creations: [String: Task<SessionID, any Error>] = [:]
    var eventTasks: [String: Task<Void, Never>] = [:]
    var firstTabOpenings: [String: Task<TabID, any Error>] = [:]
    /// Claude sessions whose browser gets a persistent store with this identifier instead of the
    /// profile's storage. Only the dev hook behind `offstage-mcp --dev-store` sets it, so an
    /// end-to-end test can check what survives a quit (ofs-1t4.22); memory only, so a relaunch
    /// forgets it.
    var devStores: [String: UUID] = [:]
    /// Claude sessions whose browser routes input by a dev pin (ofs-5uz.3): one route, and interaction SPI treated as
    /// missing. Only the dev hook behind `offstage-mcp --dev-input-route` sets it, so an end-to-end run can pin the route
    /// it measures; applied when the browser is created, or at once if it exists. Memory only.
    private var devInputPins: [String: InputRoutePin] = [:]

    /// How long a detached session is kept when nobody says otherwise: 24 h.
    public static let defaultDetachedRetention: TimeInterval = AttachmentLedger.defaultDetachedRetention

    /// A registry over `engine`. `profiles` chooses each session's profile when its helper attaches (the app passes a
    /// `ProfileSelector` with the state folder's `profiles.json`; the default has no map). `storage` gives each profile's
    /// browsers their store (the app passes one with the state folder's `profile-stores.json`, so logins persist per
    /// profile; the default keeps every browser non-persistent, as tests need). `sessionNamed` is
    /// called whenever a session gets a new name (see the property). `policies` says what each profile allows, read on
    /// every call; every profile allows everything by default. `detachedRetention` is how long a detached session is
    /// kept, read at each detach (24 h by default; the app reads the Settings window's keep time, ofs-ml8.19). `spill`
    /// deletes a session's spill folder when it ends for good (`end`) and a connection's when it ends
    /// (`connectionEnded`); without one, nothing is deleted. `sessionEnded` is told each session `end` forgets.
    /// `carryOver` finds the offers to carry a moved folder's saved logins over (ofs-bkw); without one there are none.
    /// `idle` is each session's idle clock (ofs-3jg.4); without one no session reaches an idle tier.
    public init(engine: any BrowserEngine, policies: any ProfilePolicyProviding = StandardProfilePolicies(),
                profiles: any SessionProfileResolving = ProfileSelector(),
                storage: ProfileStorage = ProfileStorage(),
                detachedRetention: @escaping @Sendable () -> TimeInterval = { SessionRegistry.defaultDetachedRetention },
                spill: (any SpillPruning)? = nil,
                carryOver: SavedLoginsCarryOver? = nil,
                sessionNamed: @escaping @Sendable () -> Void = {},
                sessionEnded: @escaping @Sendable (String) -> Void = { _ in },
                idle: SessionIdleClock? = nil) {
        self.init(engine: engine,
                  ledger: AttachmentLedger(profiles: profiles, detachedRetention: detachedRetention, carryOver: carryOver),
                  storage: storage, policies: policies, spill: spill, sessionNamed: sessionNamed, sessionEnded: sessionEnded,
                  idle: idle)
    }

    init(
        engine: any BrowserEngine,
        ledger: AttachmentLedger,
        storage: ProfileStorage = ProfileStorage(),
        policies: any ProfilePolicyProviding = StandardProfilePolicies(),
        spill: (any SpillPruning)? = nil,
        sessionNamed: @escaping @Sendable () -> Void = {},
        sessionEnded: @escaping @Sendable (String) -> Void = { _ in },
        idle: SessionIdleClock? = nil
    ) {
        self.idle = idle
        self.engine = engine
        self.ledger = ledger
        self.storage = storage
        self.policies = policies
        self.spill = spill
        self.now = ledger.now
        self.sessionNamed = sessionNamed
        self.sessionEnded = sessionEnded
        // A session with a keep asked for has its record on disk rewritten when it detaches (`SessionRegistry+Keep.swift`).
        ledger.setDetachHandler { [weak self] claudeSessionID in self?.sessionDetached(claudeSessionID) }
    }

    /// The sessions as the menubar and `status --json` read them. Never waits on the engine.
    nonisolated func snapshot() -> (sessions: [AttachmentLedger.SessionRecord], refusals: Int, liveConnections: Int) {
        ledger.snapshot()
    }

    // MARK: Sessions and tabs

    /// The engine session of the caller's Claude session, created on first use. With `recoveringCrashes` false (a call that
    /// only closes a tab) crashed tabs are not reloaded first; a recovery already running is still waited for.
    public func engineSession(for caller: CallerIdentity,
                              recoveringCrashes: Bool = true) async throws(SessionRegistryError) -> SessionID {
        let claudeSessionID = try requireSessionID(of: caller)
        if let existing = ledger.record(for: claudeSessionID)?.engineSessionID, !needsIdleRestore(claudeSessionID) {
            // A page process that ended on its own (ofs-3jg.13): its tabs reload before the call uses them.
            await recoverCrashedTabs(ofClaudeSession: claudeSessionID, startingOne: recoveringCrashes)
            return existing
        }
        // Idle tier 2 released its views (ofs-3jg.8), or tier 3 its store too (ofs-3jg.10; a relaunch leaves it so, ofs-3jg.19):
        // they open again before the call uses them, in a new browser after tier 3 (ofs-3jg.11).
        if needsIdleRestore(claudeSessionID) {
            // After tier 3 the restore makes the browser, so the profile's checks come first.
            if ledger.record(for: claudeSessionID)?.engineSessionID == nil { _ = try chosenProfile(of: caller, claudeSessionID: claudeSessionID) }
            await restoreReleasedTabs(ofClaudeSession: claudeSessionID)
            if let current = ledger.record(for: claudeSessionID)?.engineSessionID {
                await recoverCrashedTabs(ofClaudeSession: claudeSessionID, startingOne: recoveringCrashes)
                return current
            }
        }
        var profile = try chosenProfile(of: caller, claudeSessionID: claudeSessionID)
        if creations[claudeSessionID] == nil {
            // One more session is about to load pages: the loaded-session cap may release an idle one first.
            await makeRoom(forLoading: claudeSessionID)
            if let existing = ledger.record(for: claudeSessionID)?.engineSessionID { return existing }
            profile = try chosenProfile(of: caller, claudeSessionID: claudeSessionID)
        }
        let creation = creations[claudeSessionID] ?? startCreation(on: profile, claudeSessionID: claudeSessionID)
        do {
            return try await creation.value
        } catch let error as EngineError {
            throw .engine(error)
        } catch {
            throw .engine(.invalidRequest(String(describing: error)))
        }
    }

    /// Opens a blank tab in the caller's session and records it.
    public func openTab(for caller: CallerIdentity) async throws(SessionRegistryError) -> TabID {
        let session = try await engineSession(for: caller)
        let tab: TabID
        do { tab = try await engine.openTab(in: session) } catch { throw .engine(error) }
        let claudeSessionID = try requireSessionID(of: caller)
        guard ledger.record(for: claudeSessionID) != nil else { throw .unknownSession(claudeSessionID) }
        guard ledger.addTab(tab, in: session, for: claudeSessionID) else {
            throw .engine(.invalidRequest("this session's browser was closed while the tab opened (its profile changed); call again"))
        }
        await catchUp(on: tab, in: session, claudeSessionID: claudeSessionID)
        return tab
    }

    /// The caller's open tabs, oldest first.
    func openTabs(of caller: CallerIdentity) throws(SessionRegistryError) -> [TabID] {
        let claudeSessionID = try requireSessionID(of: caller)
        return ledger.record(for: claudeSessionID)?.tabs.map(\.tab) ?? []
    }

    /// Opens the session's first tab. Callers racing on a session with no tab share one opening,
    /// so subagents starting together do not each open a blank tab.
    func openFirstTab(for caller: CallerIdentity) async throws(SessionRegistryError) -> TabID {
        let claudeSessionID = try requireSessionID(of: caller)
        let opening = firstTabOpenings[claudeSessionID] ?? Task {
            defer { firstTabOpenings[claudeSessionID] = nil }
            return try await openTab(for: caller)
        }
        firstTabOpenings[claudeSessionID] = opening
        do {
            return try await opening.value
        } catch let error as SessionRegistryError {
            throw error
        } catch {
            throw .engine(.invalidRequest(String(describing: error)))
        }
    }

    /// Fills in what the tab already shows. Events the engine sent before the ledger knew the tab
    /// were dropped (the early-event gap), so the registry asks for the state once instead.
    private func catchUp(on tab: TabID, in session: SessionID, claudeSessionID: String) async {
        guard let summary = try? await engine.tabs(in: session).first(where: { $0.tab == tab }) else { return }
        ledger.fillBlanks(of: summary, for: claudeSessionID)
    }

    /// Closes one tab and forgets it.
    public func closeTab(_ tab: TabID, for caller: CallerIdentity) async throws(SessionRegistryError) {
        let claudeSessionID = try requireSessionID(of: caller)
        guard ledger.record(for: claudeSessionID)?.tabs.contains(where: { $0.tab == tab }) == true else {
            throw .engine(.unknownTab(tab))
        }
        do { try await engine.closeTab(tab) } catch { throw .engine(error) }
        if let session = ledger.record(for: claudeSessionID)?.engineSessionID {
            ledger.apply(.tabClosed(tab), in: session)
        }
    }

    // MARK: Profile policy (ofs-5uz.7)

    /// The caller's profile and its policy: the profile recorded when its helper attached, which its browser is (or
    /// will be) created on (ofs-5mq.1).
    func profilePolicy(of caller: CallerIdentity) throws(SessionRegistryError) -> ResolvedProfilePolicy {
        let claudeSessionID = try requireSessionID(of: caller)
        let profile = try chosenProfile(of: caller, claudeSessionID: claudeSessionID)
        return ResolvedProfilePolicy(profile: profile.name, policy: policies.policy(for: profile))
    }

    /// The profile recorded for the session, or why there is none.
    func chosenProfile(of caller: CallerIdentity, claudeSessionID: String) throws(SessionRegistryError) -> ResolvedProfile {
        if let problem = ledger.profileProblem(of: caller) { throw .profileRefused(problem) }
        guard let profile = ledger.record(for: claudeSessionID)?.profileChoice?.resolution.profile else {
            throw .unknownSession(claudeSessionID)
        }
        return profile
    }

    /// Closes a browser whose session attached again with another profile (`AttachmentLedger.ProfileSwitch`). The
    /// record has already dropped it, so the next call opens a new browser on the new profile; this session never uses
    /// the old profile's store again. Only this session's browser is unloaded: the engine keeps the old profile's store
    /// open for its other sessions and later ones (ofs-5mq.2).
    func retireBrowser(_ closed: AttachmentLedger.ProfileSwitch) async {
        await engine.endSession(closed.engineSession)
    }

    // MARK: Lifetime

    /// Moves the session's keep-until later, for the agent (on the user's request) or the menubar.
    @discardableResult
    public func extendKeep(until date: Date, for caller: CallerIdentity) throws(SessionRegistryError) -> Date {
        let claudeSessionID = try requireSessionID(of: caller)
        guard let kept = ledger.extendKeep(until: date, for: claudeSessionID) else {
            throw .unknownSession(claudeSessionID)
        }
        return kept
    }

    /// Ends one session: ends its engine session (`BrowserEngine.endSession`), forgets it and deletes its spill folder. A
    /// later hello with the same id starts fresh (this is what `/clear` and the person's End Session use; the `close` tool
    /// ends only the browser and keeps the record, `closeSession`). The profile's store
    /// stays open in the engine, so the profile's other sessions, and the next one, keep its logins (ofs-5mq.2); a session
    /// that kept no saved logins (ofs-5mq.3) leaves nothing: the engine removes its non-persistent store's data and lets it go.
    ///
    /// Every path that forgets a session record comes through here (expiry, `endKnownSession`,
    /// `endByPerson`), so this is where a session's spilled files go: once the record is gone no
    /// later reply can name them. The folder is deleted after the unload, which cuts short any call
    /// still running in the session's pages, and before this returns, so a reply to the call that
    /// ended the session goes out only once the files are gone; a reply written after that leaves a
    /// folder for the launch's age-out. A detach never comes here, so a detached session's files
    /// stay until it expires.
    public func end(claudeSessionID: String) async {
        creations[claudeSessionID]?.cancel()
        creations[claudeSessionID] = nil
        devStores[claudeSessionID] = nil
        devInputPins[claudeSessionID] = nil
        eventTasks.removeValue(forKey: claudeSessionID)?.cancel()
        let removed = ledger.remove(claudeSessionID)
        // After the record goes, so a call that ends later finds the session gone and starts no clock for it.
        idle?.forget(claudeSessionID)
        // Its record on disk goes too (ofs-3jg.8): nothing will restore it.
        idleUnloads.records?.remove(claudeSessionID)
        guard let record = removed else { return }
        sessionEnded(claudeSessionID)
        if let session = record.engineSessionID { await engine.endSession(session) }
        removeSpillFolder(forKey: claudeSessionID)
    }

    /// A helper's connection ended (`HelperConnection`'s detach): deletes the spill folder of that connection's own key,
    /// `connection-<n>`, which only a helper without a Claude session id writes to. Connection numbers are never reused
    /// while the app runs, so no later reply can name that folder. A session's own folder is untouched: a detached
    /// session keeps its files until it expires.
    public func connectionEnded(_ connectionID: Int) {
        removeSpillFolder(forKey: ResponseContract.spillKey(claudeSessionID: nil, connectionID: connectionID))
    }

    /// The keys of every spill folder a session or connection the registry knows may still write to or name: every
    /// session record's id, attached or detached, and `connection-<n>` for every live connection. The launch's age-out
    /// keeps these folders even when empty.
    public nonisolated func activeSpillKeys() -> Set<String> {
        ledger.spillKeys()
    }

    private func removeSpillFolder(forKey key: String) {
        guard let spill, !key.isEmpty else { return }
        spill.removeSessionFolder(forKey: key, activeKeys: ledger.spillKeys())
    }

    /// What one pass over the detached sessions did (counts only, for the log).
    public struct ExpirySweep: Equatable, Sendable {
        /// The sessions ended, by Claude session id.
        public var ended: [String]
        /// Expired sessions left alone because the person has them open in a window.
        public var skippedShown: Int
        /// Detached sessions still kept after the pass.
        public var kept: Int
    }

    /// Ends every detached session whose keep-until has passed and returns their ids. The registry starts no timer of its
    /// own; the app calls `sweepExpiredSessions` every minute.
    @discardableResult
    public func endExpiredSessions() async -> [String] {
        await sweepExpiredSessions().ended
    }

    /// Ends each detached session whose keep time has passed, through `end` (so its browser is unloaded and its spill folder
    /// pruned), except a session `isShown` says the person has open in a window: that one is left until it is hidden, and
    /// the next pass ends it. A session that reattached since the list was made is left alone. The session records of
    /// sessions the app does not know are pruned too, once past their retention (`pruneUnknownSessionRecords`).
    public func sweepExpiredSessions(isShown: @Sendable (String) -> Bool = { _ in false }) async -> ExpirySweep {
        var ended: [String] = []
        var skipped = 0
        for claudeSessionID in ledger.expiredSessionIDs(at: now()) {
            if isShown(claudeSessionID) {
                skipped += 1
                continue
            }
            guard ledger.expiredSessionIDs(at: now()).contains(claudeSessionID) else { continue }
            await end(claudeSessionID: claudeSessionID)
            ended.append(claudeSessionID)
        }
        let pruned = pruneUnknownSessionRecords()
        if pruned > 0 {
            idle?.log("idle: pruned \(pruned) session record(s) of sessions from before this launch, past their keep time or a day old")
        }
        return ExpirySweep(ended: ended, skippedShown: skipped, kept: ledger.snapshot().sessions.filter { $0.state == .detached }.count)
    }

    /// The keep time changed: every detached session takes the new one from its detach time, then the expired ones end
    /// (`sweepExpiredSessions`). Returns the sweep and how many sessions' end dates changed.
    public func keepTimeChanged(isShown: @Sendable (String) -> Bool = { _ in false }) async -> (sweep: ExpirySweep, changed: Int) {
        let changed = ledger.reapplyRetention()
        return (await sweepExpiredSessions(isShown: isShown), changed)
    }

    // MARK: Dev hooks

    /// Gives the Claude session's browser, when it is created, a persistent store with identifier
    /// `profile`. The dev hook behind `offstage-mcp --dev-store`; the product's sessions get their
    /// storage from the profile. The session must be attached and have no browser yet.
    public func useDevStore(_ profile: UUID, forClaudeSession claudeSessionID: String) throws(SessionRegistryError) {
        guard let record = ledger.record(for: claudeSessionID) else { throw .unknownSession(claudeSessionID) }
        guard record.engineSessionID == nil, creations[claudeSessionID] == nil else {
            throw .engine(.invalidRequest("session \(claudeSessionID) already has a browser session"))
        }
        devStores[claudeSessionID] = profile
    }

    /// Pins the Claude session's input route (`InputRoutePin`: one route or automatic, interaction SPI treated as missing,
    /// and dev input faults, ofs-57v.10) for its browser: at once when it has one, else when it is created. The dev hook
    /// behind `offstage-mcp --dev-input-route` (ofs-5uz.3); the product's sessions route automatically. Returns whether
    /// the pin is in effect now (false: it waits for the browser). A default pin clears it.
    @discardableResult
    public func pinDevInputRoute(_ pin: InputRoutePin, forClaudeSession claudeSessionID: String) async throws(SessionRegistryError) -> Bool {
        guard let record = ledger.record(for: claudeSessionID) else { throw .unknownSession(claudeSessionID) }
        guard let control = engine as? any SessionInputRouteControl else {
            throw .engine(.invalidRequest("the engine does not route input per session"))
        }
        devInputPins[claudeSessionID] = pin.isDefault ? nil : pin
        guard let session = record.engineSessionID else { return false }
        do {
            _ = try await control.pinInputRoute(pin.route, treatingAsMissing: pin.missing, faults: pin.faults, for: session)
        } catch {
            throw .engine(error)
        }
        return true
    }

    /// The dev pin of a Claude session's input route, or nil (ofs-5uz.3).
    public func devInputPin(ofClaudeSession claudeSessionID: String) -> InputRoutePin? {
        devInputPins[claudeSessionID]
    }

    /// Ends a session the ledger knows, as `/clear` and End Session do: a hard unload, then the
    /// record is forgotten. The dev hook behind `offstage-mcp --dev-end-session`.
    public func endKnownSession(_ claudeSessionID: String) async throws(SessionRegistryError) {
        guard ledger.record(for: claudeSessionID) != nil else { throw .unknownSession(claudeSessionID) }
        await end(claudeSessionID: claudeSessionID)
    }

    /// Ends a session as the person's End Session in the menu does (ofs-ml8.9): as `/clear` does, a hard
    /// unload and the record forgotten, a non-persistent store's data removed, and the session's next call is refused
    /// with `endedByPersonMessage` until it attaches again. Returns false when no session has the id. The profile's
    /// persistent store is left as it is, as for every end.
    @discardableResult
    public func endByPerson(claudeSessionID: String) async -> Bool {
        guard ledger.record(for: claudeSessionID) != nil else { return false }
        ledger.markEndedByPerson(claudeSessionID)
        await end(claudeSessionID: claudeSessionID)
        return true
    }

    /// Ends a session the ledger knows as `endKnownSession` does, then removes its profile's entry from the store map,
    /// so the profile's next browser gets a new, empty store. Returns the identifier the entry had, or nil when it had
    /// none. The store stays on disk, and open in the engine, until the app quits; the caller deletes it then. The record
    /// of Offstage's stores marks it released, so a launch's sweep may move it once it has been untouched for a day
    /// (ofs-5mq.3), should the caller not delete it. The dev hook behind `offstage-mcp --dev-forget-profile-store`, for an
    /// end-to-end run that made a profile's store on purpose and must leave nothing behind (ofs-5mq.2).
    public func forgetProfileStore(ofClaudeSession claudeSessionID: String) async throws(SessionRegistryError) -> UUID? {
        guard let record = ledger.record(for: claudeSessionID) else { throw .unknownSession(claudeSessionID) }
        guard let profile = record.profileChoice?.resolution.profile else {
            if let problem = record.profileChoice?.resolution.problem { throw .profileRefused(problem) }
            throw .unknownSession(claudeSessionID)
        }
        await end(claudeSessionID: claudeSessionID)
        let key = profile.identity.storeKey
        guard let stores = storage.stores, let saved = stores.existingStoreID(for: key) else { return nil }
        do {
            try stores.update([key: nil])
        } catch {
            throw .engine(.invalidRequest(String(describing: error)))
        }
        storage.noteReleased(saved)
        return saved
    }

    // MARK: Creation

    func requireSessionID(of caller: CallerIdentity) throws(SessionRegistryError) -> String {
        guard let id = caller.claudeSessionID else { throw .anonymousCaller }
        guard ledger.record(for: id) != nil else { throw .unknownSession(id) }
        return id
    }

    /// Waits for the browser being created for the session, if one is; it has its store by then.
    func awaitCreation(of claudeSessionID: String) async {
        _ = try? await creations[claudeSessionID]?.value
    }

    /// Why a browser created now for the session keeps no saved logins (ofs-5mq.3), or nil: the agent's request first,
    /// then the profile's setting, read now (and the settings' problem, while they cannot be read).
    private func savedLoginsOptOut(of record: AttachmentLedger.SessionRecord?, on profile: ResolvedProfile) -> ProfileStorage.OptOut? {
        if record?.savedLoginsOff == .agent { return .agent }
        let policy = policies.policy(for: profile)
        if let unreadable = policy.unreadableSettings { return .settingsUnreadable(problem: unreadable.problem, place: unreadable.place) }
        return policy.keepsSavedLogins ? nil : .profile
    }

    func startCreation(on profile: ResolvedProfile, claudeSessionID: String) -> Task<SessionID, any Error> {
        let record = ledger.record(for: claudeSessionID)
        let optOut = savedLoginsOptOut(of: record, on: profile)
        let options: SessionOptions
        if optOut == nil, let devStore = devStores[claudeSessionID] {
            options = SessionOptions(storage: .persistent(profile: devStore))
            storage.noteOpening(devStore, purpose: .dev)
        } else {
            let choice = storage.choice(for: profile, request: record?.profileChoice?.request, optOut: optOut)
            options = choice.options
            ledger.noteSavedLoginsOff(choice.savedLoginsOff, for: claudeSessionID)
            if case .persistent(let store) = options.storage { storage.noteOpening(store, purpose: .profile) }
            if let notice = choice.notice { ledger.addNotice(notice, for: claudeSessionID) }
        }
        let task = Task {
            try await createAndRecord(options, profile: profile, claudeSessionID: claudeSessionID)
        }
        creations[claudeSessionID] = task
        return task
    }

    /// Creates the engine session, records it in the ledger and starts copying its events there,
    /// all before any waiting caller gets the id, so a second call never creates another.
    private func createAndRecord(
        _ options: SessionOptions, profile: ResolvedProfile, claudeSessionID: String
    ) async throws(EngineError) -> SessionID {
        defer { creations[claudeSessionID] = nil }
        let session = try await engine.createSession(options)
        let isPersistent = options.storage != .ephemeral
        guard !Task.isCancelled,
              ledger.setEngineSession(session, profile: profile, isPersistent: isPersistent, for: claudeSessionID)
        else {
            await engine.endSession(session)
            throw .invalidRequest("session \(claudeSessionID) ended, or its profile changed, while its browser session was being created")
        }
        if let pin = devInputPins[claudeSessionID], let control = engine as? any SessionInputRouteControl {
            _ = try await control.pinInputRoute(pin.route, treatingAsMissing: pin.missing, faults: pin.faults, for: session)
        }
        // Read-only (ofs-5uz.32) goes on before any tab opens, so every view starts with its layers.
        try await applyReadOnly(toNewBrowser: session, claudeSessionID: claudeSessionID)
        await watchEvents(of: session, claudeSessionID: claudeSessionID)
        return session
    }

    private func watchEvents(of session: SessionID, claudeSessionID: String) async {
        guard let events = try? await engine.events(for: session) else { return }
        let ledger = ledger
        eventTasks[claudeSessionID] = Task {
            for await event in events { ledger.apply(event, in: session) }
        }
    }
}
