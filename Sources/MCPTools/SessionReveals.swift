import OffstageEngine
import Synchronization

/// The sessions a person is looking at in a window they opened from Offstage's menu bar icon (ofs-ml8.3; docs/architecture.md,
/// "Reveal and hide"): one per app process, shared by every connection's tool calls, like `SessionPause`.
///
/// While a session is revealed, `ContractToolHandler` refuses every call of that session that `PauseClass` names an action, at
/// once and before the session gate or any tool runs, with `refusal`: input, navigation, scripts, dialog answers, opening and
/// closing tabs or the session, requests through its login, the credential tools and a handoff. It checks again once the
/// gate has admitted the call, right before the tool runs, so a call that waited in the gate while the reveal began is
/// refused too. A call already past both checks when the reveal begins meets the engine's own refusal where it reaches a
/// page (`EngineError.humanActive`, the same words): the engine refuses every call that would act on a page of a session
/// whose pages are in the person's window, after waiting for the reveal it arrived during. Reads run as usual (read, wait,
/// the tab list and selection, screenshot). Other sessions are not affected. A steps call is refused whole when it starts
/// while its session is revealed; one that is running when the reveal begins goes on, and each of its later action steps is
/// refused as a call alone would be, which ends the call there.
///
/// Only the person's choice in the status menu marks a session revealed (the app's reveal controller), and closing the
/// window unmarks it. Nothing an agent can call marks one: no tool and no host command reveals a session. The human lease of
/// ofs-ml8.4 refines what an agent's input does while the person holds the window (a short wait before the refusal).
public final class SessionReveals: Sendable {
    /// What a refused call answers: the kind first, as every refusal of Offstage's begins, then what was done (nothing),
    /// what still works, what will change it, and that calling again will not. It is the engine's refusal for the same
    /// state with its hint (`EngineError.humanActive`), so a call the engine refuses answers the same words.
    public static let refusal = EngineToolCall.message(for: .humanActive)

    /// The guidance the refusal ends with.
    static let nextStep = "Reading the page still works. Wait for them to close the window, or ask them; retrying an action gets the "
        + "same answer until then."

    /// The reveals and their refusals, as `status` reports them.
    public struct Snapshot: Sendable, Equatable {
        /// The Claude sessions revealed now, sorted.
        public var revealed: [String]
        /// Calls refused since the app started because their session was revealed.
        public var refusedCalls: Int
        /// `refusedCalls` by tool name.
        public var refusedByTool: [String: Int]

        public init(revealed: [String] = [], refusedCalls: Int = 0, refusedByTool: [String: Int] = [:]) {
            self.revealed = revealed
            self.refusedCalls = refusedCalls
            self.refusedByTool = refusedByTool
        }
    }

    private struct State {
        var revealed: Set<String> = []
        var refusedByTool: [String: Int] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    /// Marks the Claude session revealed (true) or no longer revealed (false). Returns whether anything changed.
    @discardableResult
    public func set(_ isRevealed: Bool, claudeSession claudeSessionID: String) -> Bool {
        state.withLock { state in
            if isRevealed { return state.revealed.insert(claudeSessionID).inserted }
            return state.revealed.remove(claudeSessionID) != nil
        }
    }

    /// Whether the Claude session is revealed now.
    public func isRevealed(_ claudeSessionID: String) -> Bool {
        state.withLock { $0.revealed.contains(claudeSessionID) }
    }

    /// The reveals and their refusal counts now.
    public var snapshot: Snapshot {
        state.withLock { state in
            Snapshot(revealed: state.revealed.sorted(), refusedCalls: state.refusedByTool.values.reduce(0, +),
                     refusedByTool: state.refusedByTool)
        }
    }

    /// Whether `call` must be refused now: its caller's session is revealed and the call is an action. A refusal is counted.
    /// A caller with no Claude session id has no session to reveal and is never refused here.
    public func refuses(_ call: ToolCall) -> Bool {
        guard let claudeSessionID = call.caller.claudeSessionID else { return false }
        return state.withLock { state in
            guard state.revealed.contains(claudeSessionID), PauseClass.of(call) == .action else { return false }
            state.refusedByTool[call.tool.rawValue, default: 0] += 1
            return true
        }
    }
}
