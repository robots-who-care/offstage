import Foundation
import MCP
import OffstageEngine

/// The `steps` tool (ofs-5uz.10; docs/feature-priorities.md section 1, finding 2): calls to the other tools, run in order
/// in one call, with one combined reply. It covers most of what agents wrote Playwright's run_code scripts for, without
/// running agent code in the app.
///
/// - **The same handler.** Each step is a `ToolCall` of its own tool with the steps call's caller, run by the handler that
///   call would get alone (`ContractToolHandler`: the same runner, session gate and contract). So every policy applies as
///   it does to a call on its own: the session gate, tab resolution and the rule that a call must name its tab while
///   several agent tabs are open (ofs-5uz.28), the evaluate switch, the fill lock, held dialogs, page notices, the
///   untrusted block, redaction and the spill. Steps reimplements no tool.
/// - **In order, each settled.** A step starts once the one before it has replied, and every action replies only after
///   its page settled (`SettleAfterAction`). Steps adds no wait of its own.
/// - **The plan is checked first.** Nothing runs when `steps` is not a list of 1 to `maximumSteps` steps, a step is not an
///   object of `tool` and `arguments`, or its tool is not one of `stepTools`; steps itself is not, so steps do not nest.
///   A step's own arguments are its tool's to check, when that step runs.
/// - **One tab for all.** The call's `tab` goes to every step that names none, except tabs steps, whose `tab` is the tab
///   to select or close. A step's own `tab` wins.
/// - **Stop at the first failure.** A step whose reply is an error (its tool's arguments included) ends the call: the
///   reply says which step failed, by number and tool, carries its reply, and lists the steps not run, which nothing
///   touched. The combined reply is an error then (`StepsReport`). A cancel also ends the call, as a cancel before the next
///   step or, when the step running when it lands replies with an error, as a cancel during that step, not its failure.
/// - **Pause.** While the person has paused every session (ofs-ml8.13, `SessionPause`) a steps call is refused whole, before
///   its plan is read. A pause that begins while a call runs lets the running step finish and stops the call before the next
///   one; the reply begins `paused:`, reports the steps that ran and lists the rest as not run.
/// - **Reveal.** While the person looks at the caller's session in a window they opened (ofs-ml8.3, `SessionReveals`) a
///   steps call is refused whole, before its plan is read. A reveal that begins while a call runs refuses each later action
///   step as a call alone would be, so the call stops at the first one, as at any failed step; read steps still run.
/// - **Secrets.** A fill step's secret fields are redacted from every step's reply, the spill files of later steps
///   included, not only from the fill's own (`ResponseContract.redactingAlso`): from what came from the page or the agent,
///   as the fill redacts its own, so a short secret leaves later steps' refs and timings alone (`CallSecretRedaction`,
///   ofs-if3). The helper's trace writes their lengths only, as for a fill on its own (`HelperRelay.TraceRedaction`).
/// - **Bound.** A step's bound is its tool's own timeouts (`StepBound`), so a whole call takes at most the sum of its
///   steps' bounds. A step after the first starts only while its bound still fits in `callLimit` from the call's start;
///   otherwise the call stops before it and the reply names it. The helper puts no timeout on a call; the limit keeps a
///   call well inside the client's idle timeout for a tool (30 minutes on stdio, docs/feasibility.md).
/// - **Counting.** Each step is counted under its own tool's name, a fixed-time wait as `wait_fixed`, as a call of that
///   tool alone would be (`StepCallObserver`), and the steps call itself under `steps`.
public struct StepsToolHandler: ToolHandling {
    /// The most steps one call takes. Each step's reply is in the combined reply, and 20 action replies of a few hundred
    /// characters each already fill the 8,000-character inline limit, so more steps would mostly end in a file. At about
    /// 30 s of bound for a click, 20 steps is also about what `callLimit` holds.
    public static let maximumSteps = 20
    /// How long a call may run before it stops starting steps: 10 minutes, a third of the client's idle timeout for a tool.
    public static let callLimit: Duration = .seconds(600)
    /// The tools a step can call: the page tools, without the ones that wait for a person or need their own flow.
    public static let stepTools: [V1Tool] = [.navigate, .read, .click, .fill, .press, .wait, .evaluate, .tabs, .screenshot]

    private let handler: ContractToolHandler
    private let callLimit: Duration

    /// - Parameters:
    ///   - handler: The handler every other call goes to; each step runs through one of the same runner, gate and contract.
    ///   - callLimit: The call's limit; a test passes a short one.
    public init(around handler: ContractToolHandler, callLimit: Duration = StepsToolHandler.callLimit) {
        self.handler = handler
        self.callLimit = callLimit
    }

    public func handle(_ call: ToolCall) async throws -> CallTool.Result {
        guard call.tool == .steps else {
            do {
                return try await handler.handle(call)
            } catch where !(error is CancellationError) && !Task.isCancelled {
                // Left to the MCP SDK, the error would go out as its own error result, its description unredacted and outside
                // any untrusted block (ofs-57v.6): it goes through the contract instead, named as a step's is.
                return handler.contract.render(.failure(Self.unreported(error, by: call.tool, asStep: false)), tool: call.tool,
                                               caller: call.caller)
            }
        }
        let plan: StepsPlan
        do {
            // While every session is paused (ofs-ml8.13) the call is refused whole, before its plan is read.
            if handler.pause?.refuses(call) == true { throw SessionRefusal(message: SessionPause.refusal) }
            if handler.reveals?.refuses(call) == true { throw SessionRefusal(message: SessionReveals.refusal) }
            // The gate admits the steps call here and then each step, as a call alone, so a session refused while the call
            // runs starts no further step. Admitting one request several times is harmless: `admit` only checks
            // (`SessionCallGate`), and notices are taken once, by the reply they land in.
            try await handler.gate?.admit(call.caller)
            plan = try StepsPlan.parse(call.arguments)
        } catch let error as EngineError {
            return await refused(EngineToolCall.message(for: error), for: call)
        } catch let refusal as SessionRefusal {
            return await refused(refusal.message, for: call)
        }
        // The steps handler checks the pause itself, between steps, so a step is never refused halfway as a failure of its own.
        // A reveal is checked per step (ofs-ml8.3): an action step of a session the person is looking at is refused as a call
        // alone would be, and the call stops there.
        let stepHandler = ContractToolHandler(
            runner: handler.runner, contract: handler.contract.redactingAlso(plan.secrets),
            gate: handler.gate, reveals: handler.reveals)
        var report = StepsReport(planned: plan.steps.map(\.tool))
        let started = ContinuousClock.now
        for (index, step) in plan.steps.enumerated() {
            if Task.isCancelled {
                report.stop = .cancelled(before: index)
                break
            }
            // A pause that began while the call ran (ofs-ml8.13) stops it here: the step before it finished as it would
            // have, and this one does not start.
            if handler.pause?.stopsSteps() == true {
                report.stop = .paused(before: index)
                break
            }
            let bound = StepBound.of(step)
            let elapsed = ContinuousClock.now - started
            if index > 0, elapsed + bound > callLimit {
                report.stop = .limit(before: index, elapsed: elapsed, bound: bound, limit: callLimit)
                break
            }
            let stepCall = ToolCall(tool: step.tool, arguments: step.arguments, caller: call.caller)
            await StepCallObserver.current?(stepCall)
            let result: CallTool.Result
            do {
                result = try await stepHandler.handle(stepCall)
            } catch {
                // A call on its own would end as a protocol error; here the steps before it must still be reported.
                result = stepHandler.contract.render(.failure(Self.unreported(error, by: step.tool)), tool: step.tool, caller: call.caller)
            }
            report.ran.append(StepsReport.Ran(tool: step.tool, result: result))
            if result.isError {
                // A cancel that lands while a step runs ends it with an error that is the cancel's, not the step's own.
                report.stop = Task.isCancelled ? .cancelledStep(at: index) : .failed(at: index)
                break
            }
        }
        return report.result(contract: handler.contract, caller: call.caller)
    }

    /// The failure line for a step (or, with `asStep` false, a call alone) whose handler threw instead of replying. It is
    /// Offstage's own line, outside any untrusted block, and an error's description can carry page text (a WebKit error's
    /// address, say), so it names the error only by its domain and code: a Swift error's domain is its type's name, and an
    /// `NSError`'s is a constant of the framework that made it.
    static func unreported(_ error: any Error, by tool: V1Tool, asStep: Bool = true) -> String {
        let what = asStep ? "step" : "call"
        if error is CancellationError { return "The \(tool.rawValue) \(what) was cancelled before it replied." }
        let error = error as NSError
        return "The \(tool.rawValue) \(what) ended with an error its tool did not report (\(error.domain) \(error.code))."
    }

    /// A call refused before any step ran, with the session's pending notices as every reply has them.
    private func refused(_ message: String, for call: ToolCall) async -> CallTool.Result {
        var reply = ToolReply.failure(message)
        if let gate = handler.gate { reply.details += await gate.takeNotices(for: call.caller) }
        return handler.contract.render(reply, tool: .steps, caller: call.caller)
    }
}

/// Hears of each step a steps call starts, as a call of the step's own tool. The connection's server
/// (`MCPHost.ConnectionServerFactory`) binds it around every call it hands its handler, so the session's status counts
/// each step under its tool's name as a call of that tool alone would be, besides the steps call itself.
public enum StepCallObserver {
    @TaskLocal public static var current: (@Sendable (ToolCall) async -> Void)?
}

/// A steps call's arguments, checked before any step runs (`StepsToolHandler`).
struct StepsPlan: Equatable, Sendable {
    /// One step: its tool, and its arguments with the call's `tab` applied when the step names none.
    struct Step: Equatable, Sendable {
        var tool: V1Tool
        var arguments: [String: Value]
    }

    var steps: [Step]

    static let keys: Set<String> = ["steps", "tab"]
    static let stepKeys: Set<String> = ["tool", "arguments"]

    /// The tools a step can call, as a refusal lists them.
    static var toolList: String {
        let names = StepsToolHandler.stepTools.map(\.rawValue)
        return names.dropLast().joined(separator: ", ") + " or " + (names.last ?? "")
    }

    /// Throws `invalidRequest`, naming the step and what to change, for an argument steps does not take, a list that is
    /// empty or too long, a step that is not an object of `tool` and `arguments`, and a tool a step cannot call. Every
    /// message says no step ran.
    static func parse(_ arguments: [String: Value]) throws(EngineError) -> StepsPlan {
        if let unknown = arguments.keys.sorted().first(where: { !keys.contains($0) }) {
            throw .invalidRequest("steps takes steps and tab, not \(unknown); no step ran")
        }
        let maximum = StepsToolHandler.maximumSteps
        guard case .array(let list)? = arguments["steps"], !list.isEmpty else {
            throw .invalidRequest("steps must be a list of 1 to \(maximum) steps, each an object of tool and arguments; no step ran")
        }
        guard list.count <= maximum else {
            throw .invalidRequest("steps takes at most \(maximum) steps, not \(list.count): split them over several calls; no step ran")
        }
        guard arguments["tab"].map({ $0 == .null || $0.stringValue != nil }) ?? true else {
            throw .invalidRequest("tab must be a string: the tab for each step that names none; no step ran")
        }
        let tab = arguments["tab"]?.stringValue
        var steps: [Step] = []
        for (index, item) in list.enumerated() {
            steps.append(try step(item, number: index + 1, tab: tab))
        }
        return StepsPlan(steps: steps)
    }

    private static func step(_ item: Value, number: Int, tab: String?) throws(EngineError) -> Step {
        guard case .object(let values) = item else {
            throw .invalidRequest("step \(number) must be an object of tool and arguments; no step ran")
        }
        if let unknown = values.keys.sorted().first(where: { !stepKeys.contains($0) }) {
            throw .invalidRequest("step \(number) has no argument \(unknown): a step takes tool, and the tool's own arguments "
                + "inside arguments; no step ran")
        }
        guard let given = values["tool"], given != .null else {
            throw .invalidRequest("step \(number) needs a tool: \(toolList); no step ran")
        }
        guard case .string(let name) = given else { throw .invalidRequest("step \(number)'s tool must be a string; no step ran") }
        if name == V1Tool.steps.rawValue {
            throw .invalidRequest("step \(number) is steps, and steps do not nest: put its steps in this list; no step ran")
        }
        guard let tool = V1Tool(rawValue: name), StepsToolHandler.stepTools.contains(tool) else {
            let shown = name.count > 40 ? String(name.prefix(40)) + "…" : name
            throw .invalidRequest("step \(number)'s tool must be one of \(toolList), not \"\(shown)\"; no step ran")
        }
        var stepArguments: [String: Value]
        switch values["arguments"] {
        case nil, .null?: stepArguments = [:]
        case .object(let fields)?: stepArguments = fields
        default: throw .invalidRequest("step \(number)'s arguments must be an object of the \(name) tool's arguments; no step ran")
        }
        if let tab, tool != .tabs, stepArguments["tab"] == nil || stepArguments["tab"] == .null {
            stepArguments["tab"] = .string(tab)
        }
        return Step(tool: tool, arguments: stepArguments)
    }

    /// The secret values the plan's fill steps carry: the value of each field whose `secret` is given and is not false, as
    /// the helper's trace counts them (`HelperRelay.TraceRedaction`), so a malformed flag still keeps its value out.
    var secrets: [String] {
        steps.filter { $0.tool == .fill }.flatMap { step -> [String] in
            guard case .array(let fields)? = step.arguments["fields"] else { return [] }
            return fields.compactMap { field -> String? in
                guard case .object(let values) = field, let flag = values["secret"], flag != .null, flag != .bool(false),
                      case .string(let value)? = values["value"] else { return nil }
                return value
            }
        }
    }
}

/// The longest one step can take, from its tool's own timeouts and its arguments: the load or the action, the reads that
/// decide `pageChanged`, and the settle after an action (`SettleAfterAction.longestWait`). What `StepsToolHandler`
/// checks against its limit before it starts a step.
enum StepBound {
    static func of(_ step: StepsPlan.Step) -> Duration {
        let settle = SettleAfterAction.longestWait
        switch step.tool {
        case .navigate:
            return min(milliseconds(step, "timeoutMs") ?? NavigateTool.defaultTimeout, NavigateTool.maximumTimeout) + settle
        case .read:
            return ReadTool.defaultTimeout
        case .click:
            return ClickTool.timeout + ClickTool.textReadTimeout * 2 + settle
        case .fill:
            let fields = if case .array(let list)? = step.arguments["fields"] { max(1, list.count) } else { 1 }
            return FillTool.fieldTimeout * fields + FillTool.submitTimeout + FillTool.textReadTimeout * 2 + settle
        case .press:
            return PressTool.timeout + ClickTool.textReadTimeout * 2 + settle
        case .wait:
            let asked = milliseconds(step, "timeMs") ?? milliseconds(step, "timeoutMs") ?? WaitTool.defaultTimeout
            return min(asked, WaitTool.maximumTimeout)
        case .evaluate:
            return EvaluateTool.timeout
        case .screenshot:
            return ScreenshotTool.timeout
        default:
            // tabs: a new tab with an address loads and settles as navigate does by default.
            return NavigateTool.defaultCallBound
        }
    }

    private static func milliseconds(_ step: StepsPlan.Step, _ name: String) -> Duration? {
        guard let count = (try? ToolArguments(step.arguments).milliseconds(name)) ?? nil else { return nil }
        return .milliseconds(count)
    }
}
