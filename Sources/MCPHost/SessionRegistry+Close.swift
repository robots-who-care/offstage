import Foundation
import MCPTools
import OffstageEngine

/// The `close` tool's end of the registry (ofs-3jg.12): the session's pages are released and its processes end, the session
/// itself stays attached on its profile.
extension SessionRegistry: SessionClosing {
    /// Ends the caller's browser only, where `end(claudeSessionID:)` ends the whole session: the engine session ends (a hard
    /// unload, so the WebContent processes exit; the profile's persistent store stays open, so its logins stay), the
    /// session's tabs and engine id leave its record, its spill folder is pruned and its tier 2 record on disk goes. The
    /// record itself stays, so the same Claude session's next `navigate` creates a new browser session on the same profile,
    /// and `sessionEnded` is not called: what the person approved for the session (first fills, allows) and its read-only
    /// switch are the Claude session's, not the browser's. Its idle clock keeps running: with no browser its tiers have
    /// nothing to act on, and the end of close's own call starts a new idle period.
    ///
    /// Refused, with nothing changed, while another call of the session runs (`runningCalls`). A release or restore idle
    /// tier 2 is running for the session ends first; after that nothing is waited on until the browser is dropped, so the
    /// check and the drop are one step on the registry's actor.
    public func closeSession(for caller: CallerIdentity) async throws(EngineError) -> SessionCloseOutcome {
        let claudeSessionID: String
        do { claudeSessionID = try requireSessionID(of: caller) } catch { throw error.engineError }
        // A running call holds close off whatever idle is doing, so it is refused without waiting on idle.
        if let refused = closeRefusal(claudeSessionID) { return refused }
        // A release would otherwise write a record for a browser that is gone, and a restore would reopen pages only for
        // them to be ended (its time counted in the restore percentiles).
        while true {
            if let releasing = idleReleases[claudeSessionID] {
                _ = await releasing.value
            } else if let restoring = idleRestores[claudeSessionID] {
                await restoring.value
            } else {
                break
            }
        }
        // No suspension from here to the reset: a call counted now is not cut short, one that begins later finds no browser.
        if let refused = closeRefusal(claudeSessionID) { return refused }
        creations[claudeSessionID]?.cancel()
        creations[claudeSessionID] = nil
        firstTabOpenings[claudeSessionID]?.cancel()
        firstTabOpenings[claudeSessionID] = nil
        eventTasks.removeValue(forKey: claudeSessionID)?.cancel()
        guard let before = ledger.resetBrowser(of: claudeSessionID) else {
            throw SessionRegistryError.unknownSession(claudeSessionID).engineError
        }
        idleUnloads.records?.remove(claudeSessionID)
        // Pruned before the unload is waited on, so a file a later call of the session spills meanwhile stays. The session
        // stays known, so its own key is left out of the active keys the pruner honors.
        if let spill {
            let key = ResponseContract.spillKey(claudeSessionID: claudeSessionID, connectionID: caller.connectionID)
            spill.removeSessionFolder(forKey: key, activeKeys: ledger.spillKeys().subtracting([key]))
        }
        if let session = before.engineSessionID { await engine.endSession(session) }
        let open = Set(before.tabs.map(\.tab))
        let unloaded = before.idleUnload?.released.count(where: { open.contains($0.tab) }) ?? 0
        return .closed(SessionCloseResult(tabs: before.tabs.count, idleUnloadedTabs: unloaded, keptLogins: before.isPersistent,
                                          hadBrowser: before.engineSessionID != nil))
    }

    /// `close`'s refusal while other calls of the session run, or nil.
    private nonisolated func closeRefusal(_ claudeSessionID: String) -> SessionCloseOutcome? {
        let running = runningCalls.running(in: claudeSessionID)
        return running > 0 ? .refused(runningCalls: running) : nil
    }
}
