import MCPTools
import OffstageEngine

/// What the tools ask of the registry: which tab does this call act on.
extension SessionRegistry: TabResolving {
    public func resolveTab(for caller: CallerIdentity, requested: String?) async throws(EngineError) -> TabTarget {
        do {
            let session = try await engineSession(for: caller)
            let tab = try await requestedOrCurrentTab(for: caller, requested: requested)
            return TabTarget(session: session, tab: tab)
        } catch {
            throw error.engineError
        }
    }

    /// The tab named by the call, or the session's current tab, opened on first use. A name the
    /// registry does not know may be a popup whose event has not arrived, so the engine is asked.
    private func requestedOrCurrentTab(for caller: CallerIdentity, requested: String?) async throws(SessionRegistryError) -> TabID {
        if let requested {
            if let match = try openTabs(of: caller).first(where: { $0.rawValue == requested }) { return match }
            try await syncTabs(for: caller)
            guard let match = try openTabs(of: caller).first(where: { $0.rawValue == requested }) else {
                throw .engine(.unknownTab(TabID(requested)))
            }
            return match
        }
        if let current = try currentTab(of: caller) { return current }
        return try await openFirstTab(for: caller)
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
    public func listTabs(for caller: CallerIdentity) async throws(EngineError) -> [TabEntry] {
        do {
            return try await tabEntries(for: caller)
        } catch {
            throw error.engineError
        }
    }

    private func tabEntries(for caller: CallerIdentity) async throws(SessionRegistryError) -> [TabEntry] {
        let claudeSessionID = try requireSessionID(of: caller)
        guard let session = ledger.record(for: claudeSessionID)?.engineSessionID else { return [] }
        let summaries: [TabSummary]
        do { summaries = try await engine.tabs(in: session) } catch { throw .engine(error) }
        ledger.addMissingTabs(summaries, for: claudeSessionID)
        guard let record = ledger.record(for: claudeSessionID) else { return [] }
        let current = try currentTab(of: caller)
        return record.tabs.map { tab in
            let live = summaries.first { $0.tab == tab.tab }
            return TabEntry(id: tab.tab.rawValue, url: (live?.url ?? tab.url)?.absoluteString, title: live?.title ?? tab.title,
                            openedBy: tab.openedBy?.rawValue, isCurrent: tab.tab == current)
        }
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
        let target = try await resolveTab(for: caller, requested: tab)
        guard let claudeSessionID = caller.claudeSessionID, ledger.setCurrentTab(target.tab, for: claudeSessionID) else {
            throw .unknownTab(target.tab)
        }
        return target
    }

    public func closeTab(_ tab: String, for caller: CallerIdentity) async throws(EngineError) {
        let target = try await resolveTab(for: caller, requested: tab)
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
        }
    }
}
