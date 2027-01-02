import Foundation
import RelayWire

/// Moving a live helper to a new Claude session when a `SessionStart` hook reports one.
extension AttachmentLedger {
    /// The Claude session a live connection currently belongs to.
    func sessionID(ofConnection connectionID: Int) -> String? {
        state.withLock { $0.sessionByConnection[connectionID] }
    }

    /// Joins a hook event to the live helper started by the same Claude process and moves it to
    /// the event's session. The old session is detached, not ended; the new one is created (or
    /// reattached, on resume) and gets its browser session on first use.
    ///
    /// The nearest ancestor that is some helper's parent wins, so a Claude started from inside
    /// another Claude's shell moves only its own helper.
    func applySessionStart(_ event: SessionStartEvent) -> SessionEventAcknowledgment {
        applySessionStartClosingBrowsers(event).acknowledgment
    }

    /// `applySessionStart`, plus the browsers to close: a resumed session that had a browser on another profile than
    /// the moving helper's (ofs-5mq.1).
    func applySessionStartClosingBrowsers(_ event: SessionStartEvent)
        -> (acknowledgment: SessionEventAcknowledgment, switches: [ProfileSwitch]) {
        guard ClaudeSessionID.isAcceptable(event.sessionID) else {
            return (SessionEventAcknowledgment(outcome: .unmatched, previousSessionID: nil, sessionID: ""), [])
        }
        let result: (acknowledgment: SessionEventAcknowledgment, switches: [ProfileSwitch]) = state.withLock { state in
            let connections = matchingConnections(for: event.ancestorPIDs, in: state)
            guard let first = connections.first else {
                return (SessionEventAcknowledgment(outcome: .unmatched, previousSessionID: nil, sessionID: event.sessionID), [])
            }
            let previous = state.sessionByConnection[first]
            state.hookedConnections.formUnion(connections)
            var moved = false
            var switches: [ProfileSwitch] = []
            for connection in connections where state.sessionByConnection[connection] != event.sessionID {
                if let switched = move(connection, to: event, in: &state) { switches.append(switched) }
                moved = true
            }
            return (SessionEventAcknowledgment(
                outcome: moved ? .rebound : .unchanged, previousSessionID: previous, sessionID: event.sessionID), switches)
        }
        if result.acknowledgment.outcome == .rebound { changes.fire() }
        reportDetaches()
        return result
    }

    /// Whether a helper that has been up long enough should have had a hook event and has not.
    /// False for ended connections and for helpers without a session id (nothing to rebind).
    func isMissingHook(connectionID: Int) -> Bool {
        state.withLock { state in
            state.liveConnections.contains(connectionID)
                && state.sessionByConnection[connectionID] != nil
                && !state.hookedConnections.contains(connectionID)
        }
    }

    private func matchingConnections(for ancestors: [Int], in state: State) -> [Int] {
        for pid in ancestors {
            let matches = state.processByConnection.filter { state.liveConnections.contains($0.key) && $0.value.parentPID == pid }
            if !matches.isEmpty { return matches.keys.sorted() }
        }
        return []
    }

    /// Moves the connection to the event's session, which takes the helper's profile (the hello's choice).
    private func move(_ connection: Int, to event: SessionStartEvent, in state: inout State) -> ProfileSwitch? {
        let previous = state.sessionByConnection[connection]
        if let previous { state.sessionByConnection[connection] = nil; recordDetach(of: previous, in: &state) }
        let inherited = previous.flatMap { state.sessions[$0] }
        var record = state.sessions[event.sessionID] ?? SessionRecord(
            claudeSessionID: event.sessionID, projectDirectory: inherited?.projectDirectory,
            currentDirectory: event.currentDirectory ?? inherited?.currentDirectory ?? "/", state: .attached,
            attachCount: 0, detachCount: 0, lastHelperPID: 0, firstAttachedAt: now(), lastDetachedAt: nil,
            calls: [:], profile: nil, isPersistent: false, engineSessionID: nil, tabs: [], keepUntil: nil)
        record.state = .attached
        record.attachCount += 1
        record.lastHelperPID = state.processByConnection[connection]?.helperPID ?? record.lastHelperPID
        let switched = state.profileByConnection[connection].flatMap { record.adopt($0) }
        state.sessions[event.sessionID] = record
        state.sessionByConnection[connection] = event.sessionID
        return switched
    }
}
