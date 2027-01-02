import MCPTools
import OffstageEngine

/// What the tools ask of the registry: which tab does this call act on.
extension SessionRegistry: TabResolving {
    public func resolveTab(for caller: CallerIdentity, requested: String?) async throws -> TabTarget {
        if let requested { return try await namedTab(requested, for: caller) }
        do {
            let session = try await engineSession(for: caller)
            return TabTarget(session: session, tab: try await currentOrFirstTab(for: caller))
        } catch .tabRequired(let agentTabs) {
            throw TabRequiredRefusal(agentTabCount: agentTabs, tabs: await refusalEntries(for: caller))
        } catch {
            throw error.engineError
        }
    }

    /// The tab a call names, which must be the caller's. `recoveringCrashes` as for `engineSession(for:recoveringCrashes:)`.
    func namedTab(_ requested: String, for caller: CallerIdentity,
                  recoveringCrashes: Bool = true) async throws(EngineError) -> TabTarget {
        do {
            let session = try await engineSession(for: caller, recoveringCrashes: recoveringCrashes)
            return TabTarget(session: session, tab: try await requestedTab(requested, for: caller))
        } catch {
            throw error.engineError
        }
    }

    /// The caller's tab named `requested`. A name the registry does not know may be a popup whose event
    /// has not arrived, so the engine is asked.
    private func requestedTab(_ requested: String, for caller: CallerIdentity) async throws(SessionRegistryError) -> TabID {
        if let match = try openTabs(of: caller).first(where: { $0.rawValue == requested }) { return match }
        try await syncTabs(for: caller)
        guard let match = try openTabs(of: caller).first(where: { $0.rawValue == requested }) else {
            throw .engine(.unknownTab(TabID(requested)))
        }
        return match
    }

    /// The session's current tab, opened on first use. While more than one open tab was opened by the
    /// agent there is none to take (ofs-5uz.28): subagents share the session, so the current tab may be
    /// another agent's. The count and the current tab are read with no suspension between them, so a
    /// `tabs new` racing this call lands wholly before or after it.
    private func currentOrFirstTab(for caller: CallerIdentity) async throws(SessionRegistryError) -> TabID {
        let claudeSessionID = try requireSessionID(of: caller)
        if let record = ledger.record(for: claudeSessionID), record.requiresNamedTab {
            throw .tabRequired(agentTabs: record.agentTabCount)
        }
        if let current = try currentTab(of: caller) { return current }
        return try await openFirstTab(for: caller)
    }

    /// The tabs a refusal lists: as `tabs list` gives them, or as the registry last saw them when the
    /// engine cannot be asked.
    private func refusalEntries(for caller: CallerIdentity) async -> [TabEntry] {
        if let entries = try? await tabEntries(for: caller) { return entries }
        guard let claudeSessionID = caller.claudeSessionID, let record = ledger.record(for: claudeSessionID) else { return [] }
        let current = try? currentTab(of: caller)
        return record.tabs.map { Self.entry(for: $0, live: nil, current: current) }
    }

    /// The session's current tab, if it has any tab.
    func currentTab(of caller: CallerIdentity) throws(SessionRegistryError) -> TabID? {
        let claudeSessionID = try requireSessionID(of: caller)
        guard let record = ledger.record(for: claudeSessionID) else { return nil }
        if let current = record.currentTab, record.tabs.contains(where: { $0.tab == current }) { return current }
        return record.tabs.last?.tab
    }

    /// Records tabs the engine opened (popups) that the event task has not delivered yet.
    func syncTabs(for caller: CallerIdentity) async throws(SessionRegistryError) {
        let claudeSessionID = try requireSessionID(of: caller)
        guard let session = ledger.record(for: claudeSessionID)?.engineSessionID else { return }
        let summaries: [TabSummary]
        do { summaries = try await engine.tabs(in: session) } catch { throw .engine(error) }
        ledger.addMissingTabs(summaries, for: claudeSessionID)
    }
}

extension SessionRegistry: TabManaging {
    public func profilePeers(for caller: CallerIdentity) async -> [ProfilePeer] {
        guard let claudeSessionID = caller.claudeSessionID else { return [] }
        return ledger.profilePeers(of: claudeSessionID)
    }

    public func listTabs(for caller: CallerIdentity) async throws(EngineError) -> [TabEntry] {
        do {
            return try await tabEntries(for: caller)
        } catch {
            throw error.engineError
        }
    }

    private func tabEntries(for caller: CallerIdentity) async throws(SessionRegistryError) -> [TabEntry] {
        let claudeSessionID = try requireSessionID(of: caller)
        // Idle tier 2 released its views (ofs-3jg.8): they open again first, so the list is the engine's (ofs-3jg.11).
        if needsIdleRestore(claudeSessionID) { await restoreReleasedTabs(ofClaudeSession: claudeSessionID) }
        await recoverCrashedTabs(ofClaudeSession: claudeSessionID)
        guard let session = ledger.record(for: claudeSessionID)?.engineSessionID else { return [] }
        let summaries: [TabSummary]
        do { summaries = try await engine.tabs(in: session) } catch { throw .engine(error) }
        ledger.addMissingTabs(summaries, for: claudeSessionID)
        guard let record = ledger.record(for: claudeSessionID) else { return [] }
        let current = try currentTab(of: caller)
        return record.tabs.map { tab in Self.entry(for: tab, live: summaries.first { $0.tab == tab.tab }, current: current) }
    }

    /// One recorded tab as the tools list it, with the engine's live URL and title where it gave them.
    private static func entry(for tab: AttachmentLedger.TabRecord, live: TabSummary?, current: TabID?) -> TabEntry {
        TabEntry(id: tab.tab.rawValue, url: (live?.url ?? tab.url)?.absoluteString, title: live?.title ?? tab.title,
                 openedBy: tab.openedBy?.rawValue, isCurrent: tab.tab == current)
    }

    public func openNewTab(for caller: CallerIdentity) async throws(EngineError) -> TabTarget {
        do {
            let session = try await engineSession(for: caller)
            return TabTarget(session: session, tab: try await openTab(for: caller))
        } catch {
            throw error.engineError
        }
    }

    public func selectTab(_ tab: String, for caller: CallerIdentity) async throws(EngineError) -> TabTarget {
        let target = try await namedTab(tab, for: caller)
        guard let claudeSessionID = caller.claudeSessionID, ledger.setCurrentTab(target.tab, for: claudeSessionID) else {
            throw .unknownTab(target.tab)
        }
        return target
    }

    public func closeTab(_ tab: String, for caller: CallerIdentity) async throws(EngineError) {
        // A crashed tab is not reloaded only to be closed (ofs-3jg.13); a recovery already running is waited for, so it does
        // not report a tab this call closed under it.
        let target = try await namedTab(tab, for: caller, recoveringCrashes: false)
        do { try await closeTab(target.tab, for: caller) } catch { throw error.engineError }
    }
}

/// What the evaluate tool asks before it runs (ofs-5uz.7): does the caller's profile allow it.
extension SessionRegistry: ProfilePolicyResolving {
    public func profilePolicy(for caller: CallerIdentity) async throws(EngineError) -> ResolvedProfilePolicy {
        do {
            return try profilePolicy(of: caller)
        } catch {
            throw error.engineError
        }
    }
}

extension SessionRegistryError {
    /// The error as the tools report it.
    var engineError: EngineError {
        switch self {
        case .engine(let error): error
        case .anonymousCaller: .invalidRequest("this connection has no Claude session, so it has no browser session")
        case .unknownSession(let id): .invalidRequest("Claude session \(id) is not attached to Offstage")
        case .profileRefused(let problem): .invalidRequest(problem.message)
        case .tabRequired(let agentTabs):
            .invalidRequest("\(agentTabs) tabs that agents opened are open in this session, so a call must name its tab")
        }
    }
}
