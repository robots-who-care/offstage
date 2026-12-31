import OffstageEngine
import Synchronization

/// One secret fill at a time in each browser session (ofs-5uz.12): `sign_in`, `fill_totp` and a `fill` call with a secret field
/// (the steps tool's fill steps included) take the session's turn for their whole run, from the form search through the submit,
/// the settle and the clearing of what they filled, and give it back when they return, however they end.
///
/// **A second call is refused at once, not queued.** While one call holds the turn, another secret fill in the same session,
/// on the same tab or on another, gets `fill_busy` and nothing is filled, typed or asked of the password manager:
/// - Two fills on one tab would interleave key presses (per-key entry types into whatever holds the focus, and each call moves
///   the focus), and each call's lock check and clearing would see the other's fields as its own.
/// - A call that waited would run on a page the agent has not seen since: the first call's submit usually loads another page,
///   or clears a form that did not move on. Refused, the agent reads the first call's reply and decides again.
/// - A waiting call would also sit, silent, behind the first call's approval prompt and password manager calls (minutes at
///   worst), and a sign-in is an attempt a site counts; a refusal costs one more call.
///
/// Sessions do not share turns: two Claude sessions have their own tabs and views, so their keys cannot meet.
public final class SecretFillGate: Sendable {
    /// The call that holds a session's turn.
    public struct Busy: Error, Sendable, Equatable {
        /// The tool that holds it (`sign_in`, `fill_totp`, `fill`).
        public let tool: String
        /// The tab it fills.
        public let tab: TabID

        /// The refusal for `tool`, saying what was not done (`nothing was filled`).
        public func reply(for tool: String, nothing: String) -> ToolReply {
            .failure("fill_busy: a \(self.tool) call is filling a secret on tab \(tab) of this session, and secret fills run one at a time, "
                + "so \(nothing). Call \(tool) again once that call has returned; its reply says where the page is.")
        }
    }

    private let turns = Mutex<[SessionID: Busy]>([:])

    public init() {}

    /// Runs `body` holding `session`'s turn, or returns the call that holds it without running anything.
    public func withTurn<T>(in session: SessionID, tool: String, tab: TabID, _ body: () async -> T) async -> Result<T, Busy> {
        let holder = turns.withLock { turns -> Busy? in
            if let held = turns[session] { return held }
            turns[session] = Busy(tool: tool, tab: tab)
            return nil
        }
        if let holder { return .failure(holder) }
        defer { _ = turns.withLock { $0.removeValue(forKey: session) } }
        return .success(await body())
    }

    /// The call that holds `session`'s turn now, if any. For tests.
    func holder(of session: SessionID) -> Busy? { turns.withLock { $0[session] } }
}
