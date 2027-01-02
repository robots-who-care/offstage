import OffstageEngine

// WebContent crash recovery (ofs-3jg.13; docs/architecture.md, "WebContent crash recovery"): the registry's half. A call that
// touches the session's tabs (`engineSession(for:)`, `tabs list`) first asks the engine to reload the tabs whose page process
// ended on its own, then runs; the reply starts with Offstage's note of what ended and what did not come back. `tabs close`
// starts no reload (it would load a page only to close it) and only waits for one already running.

extension SessionRegistry {
    /// Reloads the session's crashed tabs, if any, before a call uses them, and queues the note for the session's next reply.
    /// Callers that arrive together share one recovery (`crashRecoveries`): a call that arrives while another's recovery
    /// runs waits for it and goes on with the tabs reloaded, and the note is queued once. (In the engine, page calls on the
    /// tabs being reloaded wait as well, whatever path they came by.) With `startingOne` false a recovery already running is
    /// waited for and none is started. Failures are not the call's: a tab that did not load says so in the note.
    func recoverCrashedTabs(ofClaudeSession claudeSessionID: String, startingOne: Bool = true) async {
        if let running = crashRecoveries[claudeSessionID] {
            await running.value
            return
        }
        guard startingOne, engine is any SessionCrashRecovering,
              let session = ledger.record(for: claudeSessionID)?.engineSessionID else { return }
        let recovery = Task {
            defer { self.crashRecoveries[claudeSessionID] = nil }
            await self.runCrashRecovery(of: claudeSessionID, in: session)
        }
        crashRecoveries[claudeSessionID] = recovery
        await recovery.value
    }

    private func runCrashRecovery(of claudeSessionID: String, in session: SessionID) async {
        guard let recovering = engine as? any SessionCrashRecovering,
              let recovery = try? await recovering.recoverCrashedTabs(in: session), !recovery.tabs.isEmpty else { return }
        ledger.addLeadingNotice(Self.crashNote(recovery.tabs), in: session, for: claudeSessionID)
        let failed = recovery.tabs.filter { $0.outcome == .failed }.count
        idle?.log("crash: browser \(session.rawValue): reloaded \(recovery.tabs.count - failed) of \(recovery.tabs.count) crashed tab(s) "
                  + "in \(Int(recovery.elapsedMilliseconds.rounded())) ms")
    }

    /// Offstage's note for the first reply after a crash: what ended, what was reloaded and what was lost. Its own words only:
    /// tab ids, never an address, title or page text.
    static func crashNote(_ tabs: [RecoveredTab]) -> String {
        let ids = tabs.map { "\($0.tab.rawValue)" }.joined(separator: ", ")
        var note = "The process of \(tabs.count == 1 ? "this session's tab \(ids)" : "this session's tabs \(ids)") ended (a crash, or the "
            + "system reclaiming its memory), and Offstage reloaded \(tabs.count == 1 ? "it" : "them") for this call: same tab id, same "
            + "address, same logins, with back and forward history. In-page state did not come back: script state, a single-page "
            + "app's in-memory route, text typed into form fields, and edits the page had not saved; read the page again before "
            + "relying on what it showed earlier."
        for tab in tabs {
            switch tab.outcome {
            case .history, .blank:
                if let problem = tab.problem { note += " Tab \(tab.tab.rawValue): \(problem)." }
            case .address:
                note += " Tab \(tab.tab.rawValue) reopened at its address without its back and forward history."
            case .failed:
                note += " Tab \(tab.tab.rawValue) is open but its page did not load: \(tab.problem ?? "no reason given")."
            }
        }
        return note
    }
}
