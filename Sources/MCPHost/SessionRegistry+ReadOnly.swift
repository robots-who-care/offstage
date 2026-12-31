import Foundation
import MCPTools
import OffstageEngine

extension AttachmentLedger {
    /// A session's read-only switch (ofs-5uz.32), as the ledger keeps it for the menu, status and the tools.
    struct ReadOnlyRecord: Codable, Equatable, Sendable {
        var since: Date
        var source: ReadOnlySource
        /// The engine's layers; nil until the session's browser has them.
        var layers: ReadOnlyLayers?

        var status: ReadOnlyStatus { ReadOnlyStatus(since: since, turnedOnBy: source, layers: layers) }
    }

    /// Turns read-only on for the session unless it is on; returns whether it was on already, or nil for an unknown session.
    func turnOnReadOnly(for claudeSessionID: String, source: ReadOnlySource, at now: Date) -> Bool? {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID] else { return nil }
            guard record.readOnly == nil else { return true }
            record.readOnly = ReadOnlyRecord(since: now, source: source)
            state.sessions[claudeSessionID] = record
            return false
        }
    }

    /// Records the layers the engine put in place, while read-only is still on.
    func setReadOnlyLayers(_ layers: ReadOnlyLayers, for claudeSessionID: String) {
        state.withLock { state in
            guard state.sessions[claudeSessionID]?.readOnly != nil else { return }
            state.sessions[claudeSessionID]?.readOnly?.layers = layers
        }
    }

    /// The line the session's next reply carries when a new profile's default turns read-only on again.
    static let readOnlyReappliedNotice = "read-only: The session's new profile starts read-only, so read-only is on again for this "
        + "session, whether or not it was turned off before."

    /// Turns read-only off; returns whether it was on.
    func turnOffReadOnly(for claudeSessionID: String) -> Bool {
        state.withLock { state in
            guard state.sessions[claudeSessionID]?.readOnly != nil else { return false }
            state.sessions[claudeSessionID]?.readOnly = nil
            return true
        }
    }

    /// Applies the profile's read-only default once: on when `startsReadOnly` and the switch is off. Returns whether it
    /// turned read-only on.
    @discardableResult
    func applyReadOnlyDefault(for claudeSessionID: String, startsReadOnly: (ResolvedProfile) -> Bool, at now: Date) -> Bool {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID], !record.readOnlyDefaultApplied,
                  let profile = record.profileChoice?.resolution.profile else { return false }
            record.readOnlyDefaultApplied = true
            var turnedOn = false
            if record.readOnly == nil, startsReadOnly(profile) {
                record.readOnly = ReadOnlyRecord(since: now, source: .profile)
                turnedOn = true
                if record.readOnlyDefaultReapplies { record.notices.append(AttachmentLedger.readOnlyReappliedNotice) }
            }
            record.readOnlyDefaultReapplies = false
            state.sessions[claudeSessionID] = record
            return turnedOn
        }
    }
}

/// The read-only switch at the host (ofs-5uz.32). An agent turns it on through `navigate`'s `read_only`
/// (`ReadOnlySwitching`); a profile can start its sessions with it on (`ProfilePolicy.startsReadOnly`); only the person
/// turns it off, through `turnOffReadOnly(ofClaudeSession:)`, which only the app's menu calls and no tool reaches.
///
/// The ledger record is the switch: it outlives the session's browser, so a browser created later (after an unload or
/// a profile change) gets the engine's layers before its first tab (`applyReadOnly(toNewBrowser:)`). The tools that read-only
/// refuses (evaluate, sign_in, fill_totp) ask `readOnlyStatus`, and the engine refuses them too.
extension SessionRegistry: ReadOnlySwitching {
    public func turnOnReadOnly(for caller: CallerIdentity) async throws(EngineError) -> ReadOnlyTurnOn {
        let claudeSessionID: String
        do { claudeSessionID = try requireSessionID(of: caller) } catch { throw error.engineError }
        guard let control = engine as? any SessionReadOnlyControl else {
            throw .capabilityUnavailable("this browser engine has no read-only switch")
        }
        applyReadOnlyDefault(claudeSessionID)
        guard let wasOn = ledger.turnOnReadOnly(for: claudeSessionID, source: .agent, at: ledger.now()) else {
            throw SessionRegistryError.unknownSession(claudeSessionID).engineError
        }
        if !wasOn { sessionNamed() }
        guard let session = ledger.record(for: claudeSessionID)?.engineSessionID else { return ReadOnlyTurnOn(wasAlreadyOn: wasOn) }
        let change = try await control.turnOnReadOnly(in: session)
        ledger.setReadOnlyLayers(change.layers, for: claudeSessionID)
        return ReadOnlyTurnOn(wasAlreadyOn: wasOn || change.wasAlreadyOn, change: change)
    }

    public func readOnlyStatus(for caller: CallerIdentity) async -> ReadOnlyStatus? {
        guard let claudeSessionID = caller.claudeSessionID, ledger.record(for: claudeSessionID) != nil else { return nil }
        applyReadOnlyDefault(claudeSessionID)
        return ledger.record(for: claudeSessionID)?.readOnly?.status
    }

    /// Turns read-only off for a Claude session: the person's control in the session's menu row, and nothing else. The
    /// layers come off the session's views; its pages are not loaded again. The session's next reply says so once.
    /// Returns whether it was on.
    @discardableResult
    public func turnOffReadOnly(ofClaudeSession claudeSessionID: String) async throws(SessionRegistryError) -> Bool {
        guard let record = ledger.record(for: claudeSessionID) else { throw .unknownSession(claudeSessionID) }
        guard record.readOnly != nil else { return false }
        // The engine's layers come off first: if it throws, the ledger still says on, matching the layers, and the
        // person can try again.
        if let session = record.engineSessionID, let control = engine as? any SessionReadOnlyControl {
            do { try await control.turnOffReadOnly(in: session) } catch { throw .engine(error) }
        }
        guard ledger.turnOffReadOnly(for: claudeSessionID) else { return false }
        ledger.addNotice(Self.readOnlyOffNotice, for: claudeSessionID)
        sessionNamed()
        return true
    }

    /// The line the session's next reply carries once read-only is off.
    static let readOnlyOffNotice = "read-only: The person turned read-only off for this session: pages may write again. A page "
        + "loaded while it was on keeps its limits until it loads again; sign_in, fill_totp and evaluate work again."

    /// Whether a Claude session is read-only now, for the menu.
    nonisolated func isReadOnly(claudeSessionID: String) -> Bool {
        ledger.record(for: claudeSessionID)?.readOnly != nil
    }

    /// The profile's read-only default, once per session (`AttachmentLedger.applyReadOnlyDefault`). While the stored
    /// settings cannot be read, the policy says to start read-only (`ProfilePolicy.startsReadOnly`).
    nonisolated func applyReadOnlyDefault(_ claudeSessionID: String) {
        let policies = policies
        if ledger.applyReadOnlyDefault(for: claudeSessionID, startsReadOnly: { policies.policy(for: $0).startsReadOnly }, at: ledger.now()) {
            sessionNamed()
        }
    }

    /// Puts read-only on a browser just created for the session, before any tab, when the session is read-only (or its
    /// profile starts it so). Throws when the engine cannot: no browser is handed out without the switch it should have.
    func applyReadOnly(toNewBrowser session: SessionID, claudeSessionID: String) async throws(EngineError) {
        applyReadOnlyDefault(claudeSessionID)
        guard ledger.record(for: claudeSessionID)?.readOnly != nil else { return }
        guard let control = engine as? any SessionReadOnlyControl else {
            try? await engine.unload(session, depth: .releasePages)
            throw .capabilityUnavailable("this session is read-only, and this browser engine has no read-only switch")
        }
        let change = try await control.turnOnReadOnly(in: session)
        ledger.setReadOnlyLayers(change.layers, for: claudeSessionID)
    }
}
