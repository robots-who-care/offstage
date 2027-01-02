import Foundation
import RelayWire
import Synchronization

/// Which Claude Code sessions have helpers attached to this app, and which have gone away.
///
/// A helper going away is a detach, never the end of a session: the session record stays, so a
/// new helper with the same Claude session id (after `/mcp` Reconnect, or after the helper
/// survived an app crash and reconnected) attaches to it again. Ending a session is a separate
/// act (`/clear`, the person's End Session, or expiry) that `SessionRegistry` carries out; the `close` tool ends only the
/// session's browser and keeps its record.
///
/// This is the one store of session state. `SessionRegistry` adds the engine-facing behavior
/// (creating sessions and tabs through `BrowserEngine`) and writes what it learns back here, so the
/// menubar and `status --json` read one snapshot. The record type is in `SessionRecord.swift` and
/// the registry-facing operations in `AttachmentLedger+Registry.swift`.
final class AttachmentLedger: Sendable {
    /// The ledger's answer to a hello.
    struct Attachment: Sendable {
        var kind: AttachKind
        var connectionID: Int
        /// The profile chosen for the hello (ofs-5mq.1), anonymous helpers included.
        var profile: ProfileChoice
        /// Set when the session attached again with another profile while it had a browser: the registry must close it.
        var profileSwitch: ProfileSwitch? = nil
    }

    /// The processes behind one helper connection.
    struct ConnectionProcess: Sendable {
        var helperPID: Int
        /// The helper's parent: the Claude Code process.
        var parentPID: Int
    }

    struct State {
        var sessions: [String: SessionRecord] = [:]
        /// Which session each live connection belongs to; anonymous helpers have none.
        var sessionByConnection: [Int: String] = [:]
        var nextConnectionID = 1
        var liveConnections: Set<Int> = []
        /// What each live connection's hello said about its process, for matching hook events.
        var processByConnection: [Int: ConnectionProcess] = [:]
        /// Connections a `SessionStart` hook has been matched to, so a missing hook can be told apart.
        var hookedConnections: Set<Int> = []
        /// The profile chosen for each live connection's hello, so an anonymous helper keeps its choice and a hook
        /// that moves a helper to a new session gives that session the helper's profile.
        var profileByConnection: [Int: ProfileChoice] = [:]
        var refusals = 0
        /// Claude sessions the person ended from the menu (ofs-ml8.9) and that have not attached again: a call from one
        /// is told so (`SessionRegistry.admit`). Cleared by the session's next hello. Ids only, memory only.
        var endedByPerson: Set<String> = []
        /// Sessions a detach left with no connection, not yet told to `detachHandler` (`reportDetaches`).
        var newlyDetached: [String] = []
    }

    let state = Mutex(State())
    /// Fired after a helper attaches or detaches and after a session moves or ends, with no lock held (ofs-ml8.1).
    let changes = ActivityChangeSignal()
    /// Told each session a detach left with no connection, after the lock is released (`reportDetaches`): the registry
    /// rewrites the record on disk of a session with a keep asked for, so the keep survives a relaunch. One handler.
    private let detachHandler = Mutex<(@Sendable (String) -> Void)?>(nil)
    let now: @Sendable () -> Date
    /// How long a detached session is kept unless someone extends it (the General pane
    /// of Settings, ofs-ml8.19). Read at each detach, so a changed setting applies to the sessions that detach after it.
    let detachedRetention: @Sendable () -> TimeInterval
    /// Chooses each hello's profile (ofs-5mq.1). The product's reads the profile map in the state folder.
    let profiles: any SessionProfileResolving
    /// Finds the offers to carry a moved folder's saved logins over (ofs-bkw), asked at every attach; nil makes none.
    let carryOver: SavedLoginsCarryOver?

    static let defaultDetachedRetention: TimeInterval = 24 * 60 * 60

    /// `profiles` defaults to the full precedence with no profile map, so tests never read the person's state folder.
    init(
        profiles: any SessionProfileResolving = ProfileSelector(),
        detachedRetention: @escaping @Sendable () -> TimeInterval = { AttachmentLedger.defaultDetachedRetention },
        carryOver: SavedLoginsCarryOver? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.profiles = profiles
        self.carryOver = carryOver
        self.detachedRetention = detachedRetention
        self.now = now
    }

    /// Records a hello and returns how to describe it. The profile is chosen here, before the
    /// first call, so the menu and `status --json` show it at once (the file system is read
    /// outside the lock). A folder profile that looks like a moved folder's gets its offer here too (ofs-bkw), so the
    /// menu shows it with the session.
    func attach(_ received: HelperHello) -> Attachment {
        let hello = received.checkingSessionID().hello  // the connection checks and logs; this keeps every caller safe
        let request = ProfileRequest(hello)
        let choice = ProfileChoice(request: request, resolution: profiles.resolve(request))
        if let profile = choice.resolution.profile { carryOver?.detect(for: profile, request: request) }
        let attachment = state.withLock { state in
            let connectionID = state.nextConnectionID
            state.nextConnectionID += 1
            state.liveConnections.insert(connectionID)
            state.processByConnection[connectionID] = ConnectionProcess(
                helperPID: hello.helperProcessID, parentPID: hello.parentProcessID)
            state.profileByConnection[connectionID] = choice
            guard let sessionID = hello.claudeSessionID else {
                return Attachment(kind: .anonymous, connectionID: connectionID, profile: choice)
            }
            state.endedByPerson.remove(sessionID)
            let known = state.sessions[sessionID]
            var record = known ?? SessionRecord(
                claudeSessionID: sessionID, projectDirectory: hello.claudeProjectDirectory,
                currentDirectory: hello.currentDirectory, state: .attached, attachCount: 0, detachCount: 0,
                lastHelperPID: hello.helperProcessID, firstAttachedAt: now(), lastDetachedAt: nil, calls: [:],
                profile: nil, isPersistent: false, engineSessionID: nil, tabs: [], keepUntil: nil)
            record.state = .attached
            record.attachCount += 1
            record.projectDirectory = hello.claudeProjectDirectory
            record.currentDirectory = hello.currentDirectory
            record.lastHelperPID = hello.helperProcessID
            let switched = record.adopt(choice)
            state.sessions[sessionID] = record
            state.sessionByConnection[connectionID] = sessionID
            return Attachment(kind: known != nil || hello.isReconnect ? .reattach : .new, connectionID: connectionID,
                              profile: choice, profileSwitch: switched)
        }
        changes.fire()
        return attachment
    }

    /// Records that a connection ended. The session stays, marked detached, unless a newer
    /// connection of the same session is already attached.
    func detach(connectionID: Int) {
        state.withLock { state in
            state.liveConnections.remove(connectionID)
            state.processByConnection[connectionID] = nil
            state.profileByConnection[connectionID] = nil
            state.hookedConnections.remove(connectionID)
            guard let sessionID = state.sessionByConnection.removeValue(forKey: connectionID) else { return }
            recordDetach(of: sessionID, in: &state)
        }
        changes.fire()
        reportDetaches()
    }

    /// Sets (or with nil clears) the handler told each session that went detached. Replaces any earlier one.
    func setDetachHandler(_ handler: (@Sendable (String) -> Void)?) {
        detachHandler.withLock { $0 = handler }
    }

    /// Tells the detach handler each session that went detached since the last report, with no lock held: call it after
    /// `withLock` returns.
    func reportDetaches() {
        let detached = state.withLock { state in
            defer { state.newlyDetached = [] }
            return state.newlyDetached
        }
        guard !detached.isEmpty, let handler = detachHandler.withLock({ $0 }) else { return }
        detached.forEach(handler)
    }

    /// Counts one detach of `sessionID` and, when no connection is left on it, marks it detached
    /// and starts its retention clock with the keep time in force now.
    func recordDetach(of sessionID: String, in state: inout State) {
        guard var record = state.sessions[sessionID] else { return }
        record.detachCount += 1
        if !state.sessionByConnection.values.contains(sessionID) {
            state.newlyDetached.append(sessionID)
            record.state = .detached
            let detachedAt = now()
            record.lastDetachedAt = detachedAt
            // An extension the person asked for survives a later detach. The settings store's lock is a leaf: it is never
            // held while taking this one.
            record.keepUntil = max(record.extendedUntil ?? .distantPast, detachedAt.addingTimeInterval(detachedRetention()))
        }
        state.sessions[sessionID] = record
    }

    /// Counts one call of `tool` against the connection's session, under the hosting `mode` it started in. `asStep`
    /// marks a step a steps call ran (ofs-5uz.10): counted as its tool's call, and among the session's step calls too.
    func recordCall(tool: String, mode: String = SessionRegistry.noBrowserMode, connectionID: Int, asStep: Bool = false) {
        state.withLock { state in
            guard let sessionID = state.sessionByConnection[connectionID] else { return }
            state.sessions[sessionID]?.calls[tool, default: 0] += 1
            state.sessions[sessionID]?.callsByMode[tool, default: [:]][mode, default: 0] += 1
            if asStep { state.sessions[sessionID]?.callsInSteps[tool, default: 0] += 1 }
        }
    }

    func recordRefusal() {
        state.withLock { $0.refusals += 1 }
    }

    /// The sessions, ordered by when they first attached.
    func snapshot() -> (sessions: [SessionRecord], refusals: Int, liveConnections: Int) {
        state.withLock { state in
            (state.sessions.values.sorted { $0.firstAttachedAt < $1.firstAttachedAt },
             state.refusals,
             state.liveConnections.count)
        }
    }
}
