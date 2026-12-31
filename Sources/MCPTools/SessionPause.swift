import MCP
import Synchronization

/// How a tool call stands while the person has paused every session (ofs-ml8.13): an action is refused before it starts,
/// and a read runs as usual.
///
/// Every tool of the surface is classified here, by an exhaustive switch, so a tool added to `V1Tool` cannot build until
/// it is placed, and `SessionPauseTests` checks the whole table. A tool is an action when it can change a page, a browser
/// or what the person sees: input, navigation, scripts, dialog answers, opening and closing tabs or the session, requests
/// through the session's login, the credential tools and a handoff to the person. A read only looks at what is there.
public enum PauseClass: String, Sendable, Equatable, CaseIterable {
    /// Refused while paused, before anything reaches a page.
    case action
    /// Runs while paused: it changes no page.
    case read

    /// The class of `call`: its tool's, and for `tabs` its action's.
    public static func of(_ call: ToolCall) -> PauseClass {
        of(call.tool, arguments: call.arguments)
    }

    /// The class of a call of `tool` with `arguments`.
    ///
    /// - `read`, `wait`, `screenshot`, `console` and `pdf` are reads (`console` only reads what the page already logged, and `pdf`
    ///   only paints it). A screenshot of an element scrolls it into view first when no part of
    ///   it is in view, and a hidden capture that holds a video with no frame or a flat canvas renders the page once in its
    ///   hidden window (the reply names both); neither is input, so both stay allowed.
    /// - `requests` is a read for its list and its mark, which only read what the engine recorded; its `detail` can send a
    ///   GET through the session's login, as fetch does, so a call with a detail is an action.
    /// - `tabs` is a read for `list` (the default) and `select`, which only changes the session's current tab; `new` and
    ///   `close`, and an action it does not know or an argument of the wrong type, are actions, so a malformed call is
    ///   refused rather than guessed at.
    /// - Every other tool is an action. `steps` is refused whole; a steps call that is already running stops before its
    ///   next step (`StepsToolHandler`).
    public static func of(_ tool: V1Tool, arguments: [String: Value]) -> PauseClass {
        switch tool {
        case .read, .wait, .screenshot, .console, .pdf:
            return .read
        case .requests:
            switch arguments["detail"] {
            case nil, .null?: return .read
            default: return .action
            }
        case .tabs:
            switch arguments["action"] {
            case nil, .null?: return .read
            case .string(let action)? where action == "list" || action == "select": return .read
            default: return .action
            }
        case .navigate, .click, .dialog, .upload, .fill, .press, .evaluate, .fetch, .steps, .signIn, .fillTotp, .requestHuman, .close:
            return .action
        }
    }
}

/// The person's pause of every session (ofs-ml8.13): one per app process, shared by every connection's tool calls.
///
/// While it is on, `ContractToolHandler` refuses every call `PauseClass` names an action at once, before the session gate
/// or any tool runs, with `refusal`, and a running steps call stops before its next step. A call that was already
/// running when the pause began finishes as it would have.
///
/// The app owns it: it reads the stored pause once (the first time anything asks), and the person's Pause Agents
/// and Resume Agents, or the dev hook, change it and store it (`settings.json`), so a relaunch keeps it.
/// Refusals are counted for `offstage-mcp status`, by tool and with nothing of the call's arguments.
public final class SessionPause: Sendable {
    /// What a refused call answers: the kind first, as every refusal of Offstage's begins, then what was done (nothing),
    /// what will change it, and that calling again will not.
    public static let refusal = "paused: the person paused agents from Offstage's menu bar icon. Nothing was done. "
        + nextStep

    /// The guidance every pause refusal ends with, the steps call's included.
    static let nextStep = "Wait for them to choose Resume Agents, or ask them; retrying gets the same answer until then."

    /// The pause and its refusals, as `status` reports them.
    public struct Snapshot: Sendable, Equatable {
        public var isPaused: Bool
        /// Calls refused since the app started, a steps call stopped between steps included.
        public var refusedCalls: Int
        /// Calls refused since the pause now in force began; 0 while not paused.
        public var refusedSincePaused: Int
        /// `refusedCalls` by tool name.
        public var refusedByTool: [String: Int]

        public init(isPaused: Bool, refusedCalls: Int = 0, refusedSincePaused: Int = 0, refusedByTool: [String: Int] = [:]) {
            self.isPaused = isPaused
            self.refusedCalls = refusedCalls
            self.refusedSincePaused = refusedSincePaused
            self.refusedByTool = refusedByTool
        }
    }

    private struct State {
        var isPaused: Bool
        var refusedByTool: [String: Int] = [:]
        var refusedSincePaused = 0

        var snapshot: Snapshot {
            Snapshot(isPaused: isPaused, refusedCalls: refusedByTool.values.reduce(0, +),
                     refusedSincePaused: isPaused ? refusedSincePaused : 0, refusedByTool: refusedByTool)
        }

        mutating func count(_ tool: V1Tool) {
            refusedByTool[tool.rawValue, default: 0] += 1
            refusedSincePaused += 1
        }
    }

    private let state = Mutex<State?>(nil)
    private let initial: @Sendable () -> Bool

    /// - Parameter initiallyPaused: The stored pause, read the first time anything asks, so building the pause reads
    ///   nothing.
    public init(initiallyPaused: @escaping @Sendable () -> Bool = { false }) {
        initial = initiallyPaused
    }

    /// Whether every session is paused now.
    public var isPaused: Bool {
        withState { $0.isPaused }
    }

    /// The pause and its refusal counts now.
    public var snapshot: Snapshot {
        withState { $0.snapshot }
    }

    /// Turns the pause on or off. Returns the snapshot just before the change and whether anything changed; a pause that
    /// begins starts its own refusal count.
    @discardableResult
    public func set(_ paused: Bool) -> (before: Snapshot, changed: Bool) {
        withState { state in
            let before = state.snapshot
            guard state.isPaused != paused else { return (before, false) }
            state.isPaused = paused
            state.refusedSincePaused = 0
            return (before, true)
        }
    }

    /// Whether `call` must be refused now: the pause is on and the call is an action. A refusal is counted.
    public func refuses(_ call: ToolCall) -> Bool {
        withState { state in
            guard state.isPaused, PauseClass.of(call) == .action else { return false }
            state.count(call.tool)
            return true
        }
    }

    /// Whether a running steps call must stop before its next step: the pause is on. The stop is counted as a refused
    /// `steps` call.
    func stopsSteps() -> Bool {
        withState { state in
            guard state.isPaused else { return false }
            state.count(.steps)
            return true
        }
    }

    private func withState<Result: Sendable>(_ body: (inout State) -> Result) -> Result {
        state.withLock { stored in
            var current = stored ?? State(isPaused: initial())
            defer { stored = current }
            return body(&current)
        }
    }
}
