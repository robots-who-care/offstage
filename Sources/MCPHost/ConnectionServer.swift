import Foundation
import MCP
import MCPTools

/// Builds the MCP `Server` for one helper connection.
///
/// Every connection gets a server of its own with its own handlers, so a call is answered by the
/// server of the connection it came in on and carries that connection's `CallerIdentity`. The
/// tools registered are the frozen v1 surface; what they do is up to the `ToolHandling`.
struct ConnectionServerFactory: Sendable {
    var handler: any ToolHandling
    var activity: ToolCallActivity
    var ledger: AttachmentLedger
    var serverVersion: String
    /// The hosting mode label for a Claude session, read when a call starts; nil files every call
    /// under `none`.
    var hostingMode: (@Sendable (_ claudeSessionID: String?) async -> String)?
    /// Counts each call of a Claude session but `close` for its whole run, for `close` (the registry's `runningCalls`);
    /// nil counts none.
    var runningCalls: SessionCallCounter?

    init(
        handler: any ToolHandling = NotImplementedToolHandler(),
        activity: ToolCallActivity = ToolCallActivity(),
        ledger: AttachmentLedger,
        serverVersion: String = ConnectionServerFactory.bundleVersion,
        hostingMode: (@Sendable (_ claudeSessionID: String?) async -> String)? = nil,
        runningCalls: SessionCallCounter? = nil
    ) {
        self.hostingMode = hostingMode
        self.runningCalls = runningCalls
        self.handler = handler
        self.activity = activity
        self.ledger = ledger
        self.serverVersion = serverVersion
    }

    /// The app's version from its Info.plist, or "dev" when run outside a bundle.
    static var bundleVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    /// A server with every v1 tool registered, ready to start on the connection's transport.
    func makeServer(for caller: CallerIdentity) async -> Server {
        let server = Server(name: "offstage", version: serverVersion)
        for tool in V1Tool.allCases {
            await server.addTool(tool.definition) { arguments, context in
                // A long call (request_human, ofs-ml8.6) reports progress for the request's progress token.
                try await ToolProgress.$report.withValue({ progress, total, message in
                    try? await context.reportProgress(progress, total: total, message: message)
                }) {
                    try await run(ToolCall(tool: tool, arguments: arguments, caller: caller))
                }
            }
        }
        return server
    }

    /// One call: counted against the caller's session, and holding the activity while it runs. Each step a steps call
    /// starts is counted too (`StepCallObserver`, ofs-5uz.10), inside the steps call's one activity. A call that waits for
    /// the person (an approval, ofs-ml8.8; a handoff, ofs-ml8.6) says so through `HumanWait`, and is counted as waiting for
    /// the human meanwhile, a `request_human` call as a handoff (`ToolCallActivity.Call.setWaitingForHuman`, so the Mac may
    /// idle-sleep meanwhile, ofs-pqi). Every call but `close` is counted in `runningCalls` from here until its reply is made,
    /// a steps call once for all its steps, so `close` refuses rather than cut one short (ofs-3jg.12).
    private func run(_ original: ToolCall) async throws -> CallTool.Result {
        let call = withCurrentSession(original)
        let finished = call.tool == .close ? nil : call.caller.claudeSessionID.flatMap { runningCalls?.began($0) }
        defer { finished?() }
        let mode = await hostingMode?(call.caller.claudeSessionID) ?? SessionRegistry.noBrowserMode
        // A fixed-time wait is counted as `wait_fixed` instead of `wait` (ofs-vhe.20), so the total stays one per call.
        ledger.recordCall(tool: ToolCallCount.key(for: call), mode: mode, connectionID: call.caller.connectionID)
        return try await activity.hold(for: "\(call.tool.rawValue) call", session: call.caller.claudeSessionID,
                                       handoff: call.tool == .requestHuman) { held in
            try await HumanWait.$mark.withValue({ waiting in held.setWaitingForHuman(waiting) }) {
                try await HumanWait.$markPasswordManager.withValue({ waiting in held.setWaitingForPasswordManager(waiting) }) {
                    try await StepCallObserver.$current.withValue({ step in await recordStep(step) }) {
                        try await handler.handle(call)
                    }
                }
            }
        }
    }

    /// One step of a steps call, counted as a call of its own tool would be, under the hosting mode as it is when the
    /// step starts, and among the session's calls made as steps.
    private func recordStep(_ step: ToolCall) async {
        let mode = await hostingMode?(step.caller.claudeSessionID) ?? SessionRegistry.noBrowserMode
        ledger.recordCall(tool: ToolCallCount.key(for: step), mode: mode, connectionID: step.caller.connectionID, asStep: true)
    }

    /// The call with the caller's Claude session id as it is now: a `SessionStart` hook may have
    /// moved the connection to a new session (`/clear`) since the hello fixed the identity.
    private func withCurrentSession(_ call: ToolCall) -> ToolCall {
        guard let current = ledger.sessionID(ofConnection: call.caller.connectionID),
              current != call.caller.claudeSessionID else { return call }
        var updated = call
        updated.caller.claudeSessionID = current
        return updated
    }
}
