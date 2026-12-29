import MCP

/// The JSON Schema of each tool's arguments. These describe the v1 surface in
/// docs/feature-priorities.md section 6; the tool tasks refine them as the tools gain behavior.
enum ToolSchemas {
    static func inputSchema(for tool: V1Tool) -> Value {
        switch tool {
        case .navigate: navigate
        case .read: read
        case .click: click
        case .dialog: dialog
        case .fill: fill
        case .press: press
        case .wait: wait
        case .evaluate: evaluate
        case .fetch: fetch
        case .steps: steps
        case .tabs: tabs
        case .screenshot: screenshot
        case .signIn: signIn
        case .fillTotp: fillTotp
        case .requestHuman: requestHuman
        case .close: object([:])
        }
    }

    // MARK: Building blocks

    private static func object(_ properties: [String: Value], required: [String] = []) -> Value {
        var schema: [String: Value] = ["type": "object", "properties": .object(properties), "additionalProperties": false]
        if !required.isEmpty { schema["required"] = .array(required.map(Value.string)) }
        return .object(schema)
    }

    private static func string(_ description: String, options: [String]? = nil) -> Value {
        var schema: [String: Value] = ["type": "string", "description": .string(description)]
        if let options { schema["enum"] = .array(options.map(Value.string)) }
        return .object(schema)
    }

    private static func boolean(_ description: String) -> Value {
        ["type": "boolean", "description": .string(description)]
    }

    private static func integer(_ description: String) -> Value {
        ["type": "integer", "minimum": 0, "description": .string(description)]
    }

    /// The element argument of the action tools (ofs-vhe.12, `TargetArgument`): exactly one of `ref`, `role` (with an
    /// optional `name`) or `text`, and `exact` for the name or text. Kept flat, with no `oneOf`: clients reject combinators
    /// at a schema's top level, and the parser says which form was meant. The click tool (ofs-vhe.18) merges it in, and the
    /// fill tool (ofs-vhe.19) into each field.
    static let targetProperties: [String: Value] = [
        "ref": string("An element ref from a snapshot read. Give one of ref, role or text."),
        "role": string("The role the snapshot shows: button, link, textbox, checkbox, ..."),
        "name": string("With role: the element's name, as a case-insensitive substring unless exact."),
        "text": string("Text the element shows or contains, as a case-insensitive substring unless exact."),
        "exact": boolean("Match name or text as the whole string, case-sensitively."),
    ]

    private static let tab = string("The tab to act on. Defaults to the session's current tab.")
    private static let timeout = integer("How long to wait, in milliseconds, before giving up.")
    private static let ref = string("An element ref from a snapshot read.")

    // MARK: Tools

    private static let navigate = object([
        "url": string("The address to open."),
        "action": string("Move through history instead of opening a URL.", options: ["back", "forward", "reload"]),
        "tab": tab,
        "timeoutMs": timeout,
        "session_name": string(ToolText.sessionNameDescription),
    ])

    private static let read = object([
        "mode": string("What to return: text, markdown (the text with headings, lists, tables and links) or snapshot (refs to act on). Defaults to text.", options: ["text", "markdown", "snapshot"]),
        "tab": tab,
    ])

    /// The click tool (ofs-vhe.18): the target, `acceptDialogs` and `tab`. No `timeoutMs`: the click gets
    /// `ClickTool.timeout`, then the settle every action gets (`SettleAfterAction`).
    private static let click = object(targetProperties.merging([
        // Confirms only (`DialogPreAnswer.acceptDialogs`): a prompt needs text, so it stays held. Held is the default
        // (docs/decisions.md, 2026-12-23, "Agent policies").
        "acceptDialogs": boolean("Accept confirms the click opens. Without it they are held until answered with the dialog tool."),
        "tab": tab,
    ]) { _, new in new })

    /// The dialog tool (ofs-vhe.27). No `timeoutMs`: the wait after an answer is the settle every
    /// action gets (`SettleAfterAction`, ofs-vhe.15), capped at 10 s.
    private static let dialog = object([
        "action": string("accept is OK, dismiss is Cancel.", options: ["accept", "dismiss"]),
        "prompt_text": string("The text for a prompt. Omit it to send the prompt's default."),
        "tab": tab,
    ], required: ["action"])

    /// One field of the fill tool (ofs-vhe.19): the shared target, its value, and two switches. `perKey` sits on the field,
    /// not the call, so a code group types per key beside fields that paste; `secret` keeps a password the agent was given
    /// out of replies and logs (saved logins go through sign_in instead).
    private static let fillField = object(targetProperties.merging([
        "value": string("The text, or a select option's label or value."),
        "perKey": boolean("Type one key per character, for code boxes and key-checking fields."),
        "secret": boolean("A password or code: kept out of replies and logs."),
    ]) { _, new in new }, required: ["value"])

    /// The fill tool (ofs-vhe.19). No `timeoutMs`: each field gets `FillTool.fieldTimeout`, then the settle every action
    /// gets (`SettleAfterAction`).
    private static let fill = object([
        "fields": ["type": "array", "items": fillField, "minItems": 1, "description": "In order; stops at the first that fails."],
        "submit": boolean("Then press Enter in the last text input filled."),
        "tab": tab,
    ], required: ["fields"])

    private static let press = object([
        "key": string("A key or chord, such as Enter, Tab or Meta+A."),
        "tab": tab,
    ], required: ["key"])

    private static let wait = object([
        "text": string("Wait until this text appears."),
        "textGone": string("Wait until this text disappears."),
        "urlMatches": string("Wait until the URL matches this pattern."),
        "timeMs": integer("Wait this long, in milliseconds."),
        "timeoutMs": timeout,
        "tab": tab,
    ])

    /// The evaluate tool (ofs-5uz.7). No `timeoutMs`: a script gets `EvaluateTool.timeout`.
    private static let evaluate = object([
        "script": string("The body of an async function: return the result, await as needed."),
        "arguments": ["type": "object", "description": "Values to bind as variables in the script."],
        "world": string("Where to run. Defaults to isolated.", options: ["isolated", "page"]),
        "tab": tab,
    ], required: ["script"])

    private static let fetch = object([
        "url": string("The address to request."),
        "method": string("The HTTP method. Defaults to GET."),
        "headers": ["type": "object", "additionalProperties": ["type": "string"], "description": "Request headers."],
        "body": string("The request body."),
        "tab": tab,
    ], required: ["url"])

    private static let steps = object([
        "steps": [
            "type": "array",
            "minItems": 1,
            "description": "The calls to run in order. Stops at the first failure.",
            "items": object([
                "tool": string("Which tool to call.", options: ["navigate", "read", "click", "fill", "press", "wait", "evaluate", "tabs", "screenshot"]),
                "arguments": ["type": "object", "description": "The tool's arguments."],
            ], required: ["tool"]),
        ],
    ], required: ["steps"])

    private static let tabs = object([
        "action": string("What to do. Defaults to list.", options: ["list", "new", "select", "close"]),
        "tab": tab,
        "url": string("The address to open, for a new tab."),
    ])

    private static let screenshot = object([
        "target": string("What to capture. Defaults to the viewport.", options: ["viewport", "element"]),
        "ref": ref,
        "tab": tab,
    ])

    private static let signIn = object([
        "tab": tab,
        "account": string("Which saved login to use when the site has several."),
    ])

    private static let fillTotp = object([
        "ref": ref,
        "tab": tab,
    ])

    private static let requestHuman = object([
        "reason": string("What the person needs to do, in one sentence."),
        "timeoutMs": timeout,
        "tab": tab,
    ], required: ["reason"])
}
