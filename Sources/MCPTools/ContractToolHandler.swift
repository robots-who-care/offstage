import MCP
import OffstageEngine

/// What a tool implementation looks like. It returns a `ToolReply`, not a `CallTool.Result`, so
/// it cannot skip the response contract.
public protocol ToolRunning: Sendable {
    /// Runs one call. Throw an `EngineError` for a failure the agent can act on; it becomes an
    /// error reply with a hint. A `ProfilePolicyRefusal` becomes an error reply with its own text,
    /// and a `TabRequiredRefusal` (from `TabResolving`) one that lists the session's tabs.
    func run(_ call: ToolCall) async throws -> ToolReply
}

/// The `ToolHandling` the app installs: runs a `ToolRunning` and renders its reply through the
/// `ResponseContract`. Nothing else turns a tool's output into a result.
///
/// With a `gate`, every call is admitted first (a refused session's calls fail with the gate's
/// words and no tool runs), and every reply, failures included, ends with the gate's pending
/// notices as detail lines.
///
/// With a `pause` (ofs-ml8.13), a call `PauseClass` names an action is refused while the person has paused every
/// session, before the gate or any tool runs, so nothing reaches a page: the reply is `SessionPause.refusal` and the
/// gate's notices.
public struct ContractToolHandler: ToolHandling {
    // Internal, not private: the steps tool (`StepsToolHandler`) runs each step through a handler of the same runner,
    // contract and gate, and checks the pause itself between steps.
    let runner: any ToolRunning
    let contract: ResponseContract
    let gate: (any SessionCallGate)?
    let pause: SessionPause?

    public init(runner: any ToolRunning, contract: ResponseContract, gate: (any SessionCallGate)? = nil, pause: SessionPause? = nil) {
        self.runner = runner
        self.contract = contract
        self.gate = gate
        self.pause = pause
    }

    public func handle(_ call: ToolCall) async throws -> CallTool.Result {
        var reply: ToolReply
        do {
            if pause?.refuses(call) == true { throw SessionRefusal(message: SessionPause.refusal) }
            try await gate?.admit(call.caller)
            reply = try await runner.run(call)
        } catch let error as EngineError {
            reply = .failure(EngineToolCall.message(for: error))
        } catch let refusal as ProfilePolicyRefusal {
            reply = .failure(refusal.description)
        } catch let refusal as SessionRefusal {
            reply = .failure(refusal.message)
        } catch let refusal as TabRequiredRefusal {
            reply = refusal.reply
        }
        if let gate { reply.details += await gate.takeNotices(for: call.caller) }
        return contract.render(reply, tool: call.tool, caller: call.caller)
    }
}

/// Stands in for every tool until it ships.
public struct NotImplementedToolRunner: ToolRunning {
    public init() {}

    public func run(_ call: ToolCall) async throws -> ToolReply {
        .failure("The \(call.tool.rawValue) tool is not implemented yet.")
    }
}
