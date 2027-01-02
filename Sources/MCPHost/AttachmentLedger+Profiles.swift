import Foundation
import MCPTools

/// The profile side of the ledger (ofs-5mq.1): every attach records the chosen profile (`attach`), and every call asks
/// whether the caller's session may run at all and which notices its reply carries.
extension AttachmentLedger {
    /// Why the caller's session has no profile, or nil when it has one. A session refused because of the profile map
    /// is checked again first (the person may have fixed the file since), so the call after the fix goes through; a
    /// refused flag or variable gives the same answer until the helper attaches again with another value.
    func profileProblem(of caller: CallerIdentity) -> ProfileProblem? {
        if let id = caller.claudeSessionID, let choice = record(for: id)?.profileChoice {
            guard case .refused = choice.resolution else { return nil }
            let fresh = recheck(choice)
            if fresh != choice {
                state.withLock { state in
                    guard state.sessions[id]?.profileChoice == choice else { return }
                    _ = state.sessions[id]?.adopt(fresh)
                }
            }
            return fresh.resolution.problem
        }
        guard let choice = state.withLock({ $0.profileByConnection[caller.connectionID] }) else { return nil }
        guard case .refused = choice.resolution else { return nil }
        let fresh = recheck(choice)
        if fresh != choice {
            state.withLock { state in
                if state.profileByConnection[caller.connectionID] == choice { state.profileByConnection[caller.connectionID] = fresh }
            }
        }
        return fresh.resolution.problem
    }

    /// The profile chosen for a connection's hello.
    func profileChoice(ofConnection connectionID: Int) -> ProfileChoice? {
        state.withLock { $0.profileByConnection[connectionID] }
    }

    /// Queues one of Offstage's own lines for the session's next reply (a browser that cannot keep its profile's saved
    /// logins, ofs-5mq.2). Nothing happens when the session is gone.
    func addNotice(_ notice: String, for claudeSessionID: String) {
        state.withLock { $0.sessions[claudeSessionID]?.notices.append(notice) }
    }

    /// Takes the session's pending notices, so each is said once, and adds the sharing notice (ofs-5mq.17) when the
    /// other sessions on its profile are not the ones it was last told about: the first reply after it attaches to a
    /// profile in use, and the next one after a session joins, leaves or is ended (by `/clear`, the menu, or the
    /// detached-session timer, which removes its record; the `close` tool keeps the record, so it changes nothing here).
    /// Worked out here, from the records as they are now, so no way of joining or leaving can miss it; a session alone,
    /// never told of anyone, gets nothing.
    func takeNotices(for claudeSessionID: String) -> [String] {
        state.withLock { state in
            guard var record = state.sessions[claudeSessionID] else { return [] }
            var notices = record.notices
            record.notices = []
            let peers = Self.peers(of: record, in: state.sessions)
            if peers.map(\.id) != (record.announcedPeers ?? []), let profile = record.profileChoice?.resolution.profile {
                notices.append(ProfilePeer.notice(profile: profile.name, peers: peers))
                record.announcedPeers = peers.map(\.id)
            }
            state.sessions[claudeSessionID] = record
            return notices
        }
    }

    /// The other sessions on the session's profile, oldest first, for `tabs list` and the sharing notice.
    func profilePeers(of claudeSessionID: String) -> [ProfilePeer] {
        state.withLock { state in
            state.sessions[claudeSessionID].map { Self.peers(of: $0, in: state.sessions) } ?? []
        }
    }

    /// The ids of the other sessions that share the session's saved logins, for `status --json`.
    func peerIDs(of record: SessionRecord) -> [String] {
        state.withLock { state in Self.peers(of: record, in: state.sessions).map(\.id) }
    }

    /// Sessions share saved logins when they are on one profile identity (never compared by name), and a test
    /// session (`OFFSTAGE_TEST_EPHEMERAL`) or one that keeps no saved logins (ofs-5mq.3) keeps none, so it neither counts
    /// as sharing nor is counted by the others.
    private static func peers(of record: SessionRecord, in sessions: [String: SessionRecord]) -> [ProfilePeer] {
        guard let identity = record.profileChoice?.resolution.profile?.identity, !record.sharesNothing else { return [] }
        return sessions.values
            .filter { $0.claudeSessionID != record.claudeSessionID && !$0.sharesNothing
                && $0.profileChoice?.resolution.profile?.identity == identity }
            .sorted { ($0.firstAttachedAt, $0.claudeSessionID) < ($1.firstAttachedAt, $1.claudeSessionID) }
            .map { ProfilePeer(id: $0.claudeSessionID, name: $0.sessionName) }
    }

    /// A refused choice resolved again, only when the map was the reason: a flag or variable cannot change without a
    /// new hello.
    private func recheck(_ choice: ProfileChoice) -> ProfileChoice {
        guard choice.resolution.problem?.source == .map else { return choice }
        return ProfileChoice(request: choice.request, resolution: profiles.resolve(choice.request))
    }
}
