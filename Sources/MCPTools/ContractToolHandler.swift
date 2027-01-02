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
///
/// With `reveals` (ofs-ml8.3), such a call is held while the person is looking at the caller's session in a window they
/// opened from the status menu: it waits for the human lease (ofs-ml8.4, `SessionReveals.refusesAfterLease`: up to
/// `leaseWait` for the person to hand the page back), goes on if they do, and is otherwise refused with
/// `SessionReveals.refusal`; it is checked again once the gate has admitted it, since the person may open the window while
/// the call waits there; reads still run. A `humanActive` refusal from the engine is counted in the reveal's lease too,
/// whether the tool throws it or turns it into its reply (`LeaseRefusals`).
public struct ContractToolHandler: ToolHandling {
    // Internal, not private: the steps tool (`StepsToolHandler`) runs each step through a handler of the same runner,
    // contract and gate, and checks the pause itself between steps.
    let runner: any ToolRunning
    let contract: ResponseContract
    let gate: (any SessionCallGate)?
    let pause: SessionPause?
    let reveals: SessionReveals?

    public init(runner: any ToolRunning, contract: ResponseContract, gate: (any SessionCallGate)? = nil, pause: SessionPause? = nil,
                reveals: SessionReveals? = nil) {
        self.runner = runner
        self.contract = contract
        self.gate = gate
        self.pause = pause
        self.reveals = reveals
    }

    public func handle(_ call: ToolCall) async throws -> CallTool.Result {
        var reply: ToolReply
        do {
            if pause?.refuses(call) == true { throw SessionRefusal(message: SessionPause.refusal) }
            if await reveals?.refusesAfterLease(call) == true { throw SessionRefusal(message: SessionReveals.refusal) }
            try await gate?.admit(call.caller)
            // The gate may have held the call while the person opened the session's window.
            if await reveals?.refusesAfterLease(call) == true { throw SessionRefusal(message: SessionReveals.refusal) }
            // A `humanActive` refusal the tool turns into its reply is counted in the reveal's lease as a thrown one is.
            var countRefusal: (@Sendable () -> Void)?
            if let reveals { countRefusal = { reveals.noteEngineRefusal(call) } }
            reply = try await LeaseRefusals.$counter.withValue(countRefusal) { try await runner.run(call) }
        } catch let error as EngineError {
            if case .humanActive = error { reveals?.noteEngineRefusal(call) }
            reply = .failure(EngineToolCall.message(for: error))
        } catch let refusal as ProfilePolicyRefusal {
            reply = .failure(refusal.description)
        } catch let refusal as SessionRefusal {
            reply = .failure(refusal.message)
        } catch let refusal as TabRequiredRefusal {
            reply = refusal.reply
        }
        if let gate {
            reply.details = await gate.takeLeadingNotices(for: call.caller) + reply.details + gate.takeNotices(for: call.caller)
        }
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
