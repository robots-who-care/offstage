import MCP

/// The MCP behavior hints for each tool. They are hints for the client's permission prompts, not
/// enforcement.
enum ToolAnnotations {
    static func annotations(for tool: V1Tool) -> Tool.Annotations {
        switch tool {
        case .read, .screenshot, .console, .pdf, .tabs, .wait:
            // wait (ofs-vhe.20) only watches the page: it sends no input and changes nothing.
            Tool.Annotations(title: title(for: tool), readOnlyHint: true, openWorldHint: false)
        case .requests:
            // Its detail sends a GET again through the session's login (ofs-xqd.3): it reaches the web, and never writes.
            Tool.Annotations(title: title(for: tool), readOnlyHint: true, openWorldHint: true)
        case .close:
            Tool.Annotations(title: title(for: tool), destructiveHint: false, idempotentHint: true, openWorldHint: false)
        case .dialog:
            // Accepting "Delete this?" deletes, and the page then acts on the web. Not idempotent (the
            // default): a second identical call answers nothing, or the next dialog.
            Tool.Annotations(title: title(for: tool), destructiveHint: true, openWorldHint: true)
        default:
            Tool.Annotations(title: title(for: tool), openWorldHint: true)
        }
    }

    private static func title(for tool: V1Tool) -> String {
        tool.rawValue.split(separator: "_").map { $0.capitalized }.joined(separator: " ")
    }
}
