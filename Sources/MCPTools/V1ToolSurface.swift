import MCP

/// The 16 tools of v1: the 15 frozen by the user on 2026-12-17 (docs/decisions.md, "v1 tool
/// surface"), plus `dialog`, added by the user on 2026-12-23 ("v1 tool surface: dialog added").
///
/// Adding a case needs its own entry in decisions.md. `tools/list` is generated from this enum,
/// so the surface the agent sees cannot drift from it.
public enum V1Tool: String, CaseIterable, Sendable {
    case navigate
    case read
    case click
    case dialog
    case fill
    case press
    case wait
    case evaluate
    case fetch
    case steps
    case tabs
    case screenshot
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
