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

    /// Takes the session's pending notices, so each is said once.
    func takeNotices(for claudeSessionID: String) -> [String] {
        state.withLock { state in
            guard let notices = state.sessions[claudeSessionID]?.notices, !notices.isEmpty else { return [] }
            state.sessions[claudeSessionID]?.notices = []
            return notices
        }
    }

    /// A refused choice resolved again, only when the map was the reason: a flag or variable cannot change without a
    /// new hello.
    private func recheck(_ choice: ProfileChoice) -> ProfileChoice {
        guard choice.resolution.problem?.source == .map else { return choice }
        return ProfileChoice(request: choice.request, resolution: profiles.resolve(choice.request))
    }
}
