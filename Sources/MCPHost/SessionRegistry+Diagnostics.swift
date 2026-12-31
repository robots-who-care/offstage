import OffstageEngine

extension SessionRegistry {
    /// The mode label for calls made while the session has no browser yet.
    static let noBrowserMode = "none"

    /// The Claude session whose browser is `engineSession`, or nil when no session the registry knows has it (it ended,
    /// or its profile changed and the browser was retired). Never waits on the engine. The app's passkey approvals ask it
    /// when a page asks (ofs-0y0.19), so the question goes under the right session's row.
    public nonisolated func claudeSession(ofEngineSession engineSession: SessionID) -> String? {
        ledger.snapshot().sessions.first { $0.engineSessionID == engineSession }?.claudeSessionID
    }

    /// The hosting mode of a Claude session's browser, as the label the call ledger files its calls
    /// under: `hidden` or `live`, or `none` when the session has no engine session yet or the
    /// engine does not host per session. Never creates a browser.
    func hostingModeLabel(ofClaudeSession claudeSessionID: String?) async -> String {
        guard let claudeSessionID,
              let record = ledger.snapshot().sessions.first(where: { $0.claudeSessionID == claudeSessionID }),
              let session = record.engineSessionID,
              let hosting = engine as? any SessionHostingControl,
              let mode = try? await hosting.hostingMode(of: session) else { return Self.noBrowserMode }
        return mode.rawValue
    }

    /// Switches a Claude session's browser to `mode` (the hosting switch, ofs-3jg.3) and returns what each tab's switch
    /// did. Live makes the session's current tab live (any other live tab leaves the session window first, in place), and each tab opened
    /// later becomes the live one. Hidden returns every tab to hidden, and later tabs open hidden. This is the dev hook behind
    /// `offstage-mcp --dev-hosting`: nothing in the product goes live on its own yet. Never creates a browser, so the
    /// session must already have one.
    @discardableResult
    public func setHostingMode(_ mode: HostingMode, ofClaudeSession claudeSessionID: String) async throws(SessionRegistryError) -> [HostingSwitchReport] {
        guard let record = ledger.record(for: claudeSessionID), let session = record.engineSessionID else {
            throw .unknownSession(claudeSessionID)
        }
        guard let hosting = engine as? any SessionHostingControl else {
            throw .engine(.invalidRequest("the engine does not host per session"))
        }
        let current = record.currentTab.flatMap { tab in record.tabs.contains { $0.tab == tab } ? tab : nil } ?? record.tabs.last?.tab
        do {
            return try await hosting.switchHosting(mode, ofSession: session, liveTab: mode == .live ? current : nil)
        } catch {
            throw .engine(error)
        }
    }

    /// The engine's diagnostics for one engine session, or nil when the engine reports none.
    func diagnostics(ofEngineSession session: SessionID) async throws(EngineError) -> EngineSessionDiagnostics? {
        guard let engine = engine as? any SessionDiagnosing else { return nil }
        return try await engine.diagnostics(of: session)
    }
}
