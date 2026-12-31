import MCP

/// The 20 tools of v1: the 15 fixed for v1 on 2026-12-17, plus `dialog`, added on 2026-12-23, and `upload`, `console`,
/// `pdf` and `requests`, added on 2026-12-30 with the other Playwright parity tools.
///
/// Adding a case is a deliberate change to the v1 surface. `tools/list` is generated from this enum,
/// so the surface the agent sees cannot drift from it.
public enum V1Tool: String, CaseIterable, Sendable {
    case navigate
    case read
    case click
    case dialog
    case upload
    case fill
    case press
    case wait
    case evaluate
    case fetch
    case requests
    case steps
    case tabs
    case screenshot
    case console
    case pdf
    case signIn = "sign_in"
    case fillTotp = "fill_totp"
    case requestHuman = "request_human"
    case close

    /// The MCP definition of the tool: name, description and input schema.
    public var definition: Tool {
        return Tool(
            name: rawValue,
            description: ToolText.description(for: self),
            inputSchema: ToolSchemas.inputSchema(for: self),
            annotations: ToolAnnotations.annotations(for: self)
        )
    }

    /// Every tool's definition, in the order of the v1 list.
    public static var definitions: [Tool] { allCases.map(\.definition) }
}
