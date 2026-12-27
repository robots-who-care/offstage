import MCP

/// Who is calling: the Claude Code session behind one helper connection.
///
/// Every `tools/call` carries it, so a handler never has to guess which session a call belongs to
/// and two connected sessions cannot see each other's calls.
public struct CallerIdentity: Equatable, Sendable {
    /// `CLAUDE_CODE_SESSION_ID` from the helper's hello, nil when the helper ran outside Claude Code.
    public var claudeSessionID: String?
    /// `CLAUDE_PROJECT_DIR` from the hello: the session's root (docs/decisions.md, host plumbing).
    public var projectDirectory: String?
    /// The app's own number for the connection, unique for the life of the app.
    public var connectionID: Int

    public init(claudeSessionID: String?, projectDirectory: String?, connectionID: Int) {
        self.claudeSessionID = claudeSessionID
        self.projectDirectory = projectDirectory
        self.connectionID = connectionID
    }
}

/// One `tools/call`, with the name already checked against the surface.
public struct ToolCall: Sendable {
    public var tool: V1Tool
    public var arguments: [String: Value]
    public var caller: CallerIdentity

    public init(tool: V1Tool, arguments: [String: Value], caller: CallerIdentity) {
        self.tool = tool
        self.arguments = arguments
        self.caller = caller
    }
}

/// Runs the tools. Later tasks supply the real handler; `NotImplementedToolHandler` stands in.
public protocol ToolHandling: Sendable {
    /// Runs one call. A failure the agent can act on should come back as an `isError` result; a
    /// thrown error is a protocol error.
    func handle(_ call: ToolCall) async throws -> CallTool.Result
}

/// Answers every call with "not implemented yet", so `tools/list` shows the real surface before
/// any tool does anything. Its answers go through the response contract like every other tool's.
public struct NotImplementedToolHandler: ToolHandling {
    private let handler: ContractToolHandler

    public init(contract: ResponseContract = ResponseContract()) {
        handler = ContractToolHandler(runner: NotImplementedToolRunner(), contract: contract)
    }

    public func handle(_ call: ToolCall) async throws -> CallTool.Result {
        try await handler.handle(call)
    }
}
