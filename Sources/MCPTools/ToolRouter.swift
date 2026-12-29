import OffstageEngine

/// Sends each call to the runner that implements its tool, and answers "not implemented yet" for
/// tools that have none. Each tool task adds its runner here when it ships.
public struct ToolRouter: ToolRunning {
    private let runners: [V1Tool: any ToolRunning]
    private let fallback: any ToolRunning

    public init(_ runners: [V1Tool: any ToolRunning], fallback: any ToolRunning = NotImplementedToolRunner()) {
        self.runners = runners
        self.fallback = fallback
    }

    /// The runners of the tools that exist so far: `navigate`, `read`, `click`, `dialog`, `fill`, `press`, `wait`,
    /// `evaluate`, `tabs` and `screenshot`.
    /// The session registry is `tabs`: it finds tabs, names sessions and resolves each caller's profile policy.
    public static func standard(engine: any BrowserEngine,
                                tabs: any TabManaging & SessionNaming & ProfilePolicyResolving) -> ToolRouter {
        ToolRouter([
            .navigate: NavigateTool(engine: engine, tabs: tabs),
            .read: ReadTool(engine: engine, tabs: tabs),
            .click: ClickTool(engine: engine, tabs: tabs),
            .dialog: DialogTool(engine: engine, tabs: tabs),
            .fill: FillTool(engine: engine, tabs: tabs),
            .press: PressTool(engine: engine, tabs: tabs),
            .wait: WaitTool(engine: engine, tabs: tabs),
            .evaluate: EvaluateTool(engine: engine, tabs: tabs, policies: tabs),
            .tabs: TabsTool(engine: engine, tabs: tabs),
            .screenshot: ScreenshotTool(engine: engine, tabs: tabs),
        ])
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        try await (runners[call.tool] ?? fallback).run(call)
    }
}
