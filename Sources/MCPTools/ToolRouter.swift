import Credentials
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

    /// The runners of the tools that exist so far: `navigate`, `read`, `click`, `dialog`, `upload`, `fill`, `press`, `wait`,
    /// `evaluate`, `fetch`, `requests`, `tabs`, `screenshot`, `console` and `pdf`, `close` when `tabs` can end a session (`SessionClosing`), and `sign_in` and `fill_totp` when there is a credential provider (the app's,
    /// ofs-57v.8, .9).
    /// The session registry is `tabs`: it finds tabs, names sessions and resolves each caller's profile policy. `approvals`
    /// asks the person before a login's first fill in each Claude session (ofs-ml8.8; the app's `PersonApprovals`); without
    /// it the credential tools fill without asking. `redaction` is the set the response contract redacts with, which the
    /// requests tool's address filter applies before it matches, so it never finds a value the reply hides. `handoffs` are the
    /// app's handoffs to the person (ofs-ml8.6): with them `request_human` runs; without, it is not implemented.
    public static func standard(engine: any BrowserEngine, tabs: any TabManaging & SessionNaming & ProfilePolicyResolving,
                                credentials: (any CredentialProvider)? = nil, approvals: (any PersonApproving)? = nil,
                                redaction: RedactionSet = .shared,
                                extraUploadRoots: @escaping @Sendable (SessionID) -> [String] = { _ in [] },
                                handoffs: HumanHandoffs? = nil) -> ToolRouter {
        // One secret fill at a time per session, across sign_in, fill_totp and the fill tool's secret fields (ofs-5uz.12).
        let secretFills = SecretFillGate()
        var runners: [V1Tool: any ToolRunning] = [
            .navigate: NavigateTool(engine: engine, tabs: tabs),
            .read: ReadTool(engine: engine, tabs: tabs),
            .click: ClickTool(engine: engine, tabs: tabs),
            .dialog: DialogTool(engine: engine, tabs: tabs),
            .upload: UploadTool(engine: engine, tabs: tabs, extraRoots: extraUploadRoots),
            .fill: FillTool(engine: engine, tabs: tabs, gate: secretFills),
            .press: PressTool(engine: engine, tabs: tabs),
            .wait: WaitTool(engine: engine, tabs: tabs),
            .evaluate: EvaluateTool(engine: engine, tabs: tabs, policies: tabs),
            .tabs: TabsTool(engine: engine, tabs: tabs),
            .screenshot: ScreenshotTool(engine: engine, tabs: tabs),
            .console: ConsoleTool(engine: engine, tabs: tabs),
            .pdf: PDFTool(engine: engine, tabs: tabs),
            .fetch: FetchTool(engine: engine, tabs: tabs),
            .requests: RequestsTool(engine: engine, tabs: tabs, redaction: redaction),
        ]
        if let handoffs { runners[.requestHuman] = RequestHumanTool(tabs: tabs, handoffs: handoffs) }
        if let credentials {
            runners[.signIn] = SignInTool(engine: engine, tabs: tabs, provider: credentials, approvals: approvals, gate: secretFills)
            runners[.fillTotp] = TotpTool(engine: engine, tabs: tabs, provider: credentials, approvals: approvals, gate: secretFills)
        }
        // `close` needs a registry that can end a session (ofs-3jg.12); the app's registry is one.
        if let closer = tabs as? any SessionClosing { runners[.close] = CloseTool(closer: closer, handoffs: handoffs) }
        return ToolRouter(runners)
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        try await (runners[call.tool] ?? fallback).run(call)
    }
}
