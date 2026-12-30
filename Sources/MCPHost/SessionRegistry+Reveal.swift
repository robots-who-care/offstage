import OffstageEngine

/// Where a person's reveal goes (ofs-ml8.3; docs/architecture.md, "Reveal and hide"): the engine session of a Claude
/// session and the tab its agent works in. Only the app's reveal reads it, for the person's choice in the status menu;
/// no tool and no host command reveals anything.
public struct RevealTarget: Sendable, Equatable {
    public var engineSession: SessionID
    public var tab: TabID

    public init(engineSession: SessionID, tab: TabID) {
        self.engineSession = engineSession
        self.tab = tab
    }
}

extension SessionRegistry {
    /// The Claude session's engine session and current tab (the tab its agent last chose or opened, else its newest, as the
    /// hosting switch picks), or nil when it has no browser or no tab. Reads the ledger only, never the engine.
    public nonisolated func revealTarget(ofClaudeSession claudeSessionID: String) -> RevealTarget? {
        guard let record = ledger.record(for: claudeSessionID), let session = record.engineSessionID else { return nil }
        let current = record.currentTab.flatMap { tab in record.tabs.contains { $0.tab == tab } ? tab : nil } ?? record.tabs.last?.tab
        return current.map { RevealTarget(engineSession: session, tab: $0) }
    }
}
