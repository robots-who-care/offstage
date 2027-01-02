import MCP

/// The JSON Schema of each tool's arguments. These describe the v1 surface; the tool tasks refine them as the tools gain behavior.
enum ToolSchemas {
    static func inputSchema(for tool: V1Tool) -> Value {
        switch tool {
        case .navigate: navigate
        case .read: read
        case .click: click
        case .dialog: dialog
        case .upload: upload
        case .fill: fill
        case .press: press
        case .wait: wait
        case .evaluate: evaluate
        case .fetch: fetch
        case .requests: requests
        case .steps: steps
        case .tabs: tabs
        case .screenshot: screenshot
        case .console: console
        case .pdf: pdf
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

    /// Every tab-scoped tool's `tab`. Required while more than one tab the agents opened is open (ofs-5uz.28).
    private static let tab = string("The tab to act on. Required while several tabs you opened are open; else the current tab.")
    private static let timeout = integer("How long to wait, in milliseconds, before giving up.")
    private static let ref = string("An element ref from a snapshot read.")

    // MARK: Tools

    private static let navigate = object([
        "url": string("The address to open."),
        "action": string("Move through history instead of opening a URL.", options: ["back", "forward", "reload"]),
        "tab": tab,
        "timeoutMs": timeout,
        "session_name": string(ToolText.sessionNameDescription),
        "keep_days": integer(SessionKeep.argumentDescription),
        "read_only": boolean(ReadOnlyText.argumentDescription),
        "saved_logins": boolean(SavedLoginsText.argumentDescription),
    ])

    private static let read = object([
        "mode": string("What to return: text, markdown (the text with headings, lists, tables and links) or snapshot (refs to act on). Defaults to text.", options: ["text", "markdown", "snapshot"]),
        "tab": tab,
    ])

    /// The click tool (ofs-vhe.18): the target, `acceptDialogs` and `tab`. No `timeoutMs`: the click gets
    /// `ClickTool.timeout`, then the settle every action gets (`SettleAfterAction`).
    private static let click = object(targetProperties.merging([
        // Confirms only (`DialogPreAnswer.acceptDialogs`): a prompt needs text, so it stays held. Held is the default.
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

    /// The upload tool (ofs-xqd.6): the files, an optional target to click first, and `tab`. No `timeoutMs`: the wait after
    /// the answer is the settle every action gets.
    private static let upload = object(targetProperties.merging([
        "paths": ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": 20,
                  "description": "Absolute paths of the files to give the chooser, or one folder for a folder chooser. One file unless the input takes several."],
        "tab": tab,
    ]) { _, new in new }, required: ["paths"])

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

    /// The press tool (ofs-vhe.20): one key or chord at the focus, no target. No `timeoutMs`: the key gets
    /// `PressTool.timeout`, then the settle every action gets (`SettleAfterAction`).
    private static let press = object([
        "key": string("One key (Enter, Tab, Escape, ArrowDown, a) or chord (Meta+ArrowRight)."),
        "tab": tab,
    ], required: ["key"])

    /// The wait tool (ofs-vhe.20): conditions combine; `timeMs` stands alone (`WaitTool.parse`). `loaded` (ofs-78w) is the
    /// network-quiet wait.
    private static let wait = object([
        "loaded": boolean("true: wait until no data request has been open for 500 ms."),
        "text": string("Visible text to wait for: case-insensitive, spacing ignored."),
        "textGone": string("Visible text to wait to disappear."),
        "urlMatches": string("The URL to wait for: /regex/, a glob with *, or a substring."),
        "timeMs": integer("A fixed wait in milliseconds, alone, at most 60000. Prefer loaded or text."),
        "timeoutMs": integer("How long to wait for the condition, in milliseconds. Default 10000, at most 60000."),
        "tab": tab,
    ])

    /// The evaluate tool (ofs-5uz.7). No `timeoutMs`: a script gets `EvaluateTool.timeout`. `repeatable` is the opt-in to a
    /// second run after a navigation (ofs-5uz.4).
    private static let evaluate = object([
        "script": string("The body of an async function: return the result, await as needed."),
        "arguments": ["type": "object", "description": "Values to bind as variables in the script."],
        "world": string("Where to run. Defaults to isolated.", options: ["isolated", "page"]),
        "repeatable": boolean("Safe to run twice: a script cut off by the page loading another document runs once more in the new one."),
        "tab": tab,
    ], required: ["script"])

    /// The fetch tool (ofs-5uz.9). No `timeoutMs`: a request gets `FetchTool.timeout`. `method` stays a plain string (any
    /// case); the tool names the methods it takes when one is wrong.
    private static let fetch = object([
        "url": string("An http or https address, or a path on the tab's page (/api/me)."),
        "method": string("GET (the default), HEAD, POST, PUT, PATCH, DELETE or OPTIONS."),
        "headers": ["type": "object", "additionalProperties": ["type": "string"],
                    "description": "Request headers. No Cookie or Authorization: the login comes from the session."],
        "body": string("The request body, for methods other than GET and HEAD. Give its Content-Type in headers."),
        "tab": tab,
    ], required: ["url"])

    /// The requests tool (ofs-xqd.3): a list, a mark or one request's detail.
    private static let requests = object([
        "since": string("Since the mark (the default) or all.", options: ["mark", "all"]),
        "mark": boolean("Set the mark now, alone."),
        "method": string("Only this method, such as POST."),
        "type": string("Only this type (fetch, xhr, document, ...), or api for fetch and xhr."),
        "url": string("Only URLs containing this text."),
        "detail": integer("One request, by its number in the list."),
        "tab": tab,
    ])

    /// The steps tool (ofs-5uz.10): 1 to `StepsToolHandler.maximumSteps` calls of `StepsToolHandler.stepTools`, and a
    /// `tab` for the steps that name none (`StepsPlan`).
    private static let steps = object([
        "steps": [
            "type": "array",
            "minItems": 1,
            "maxItems": .int(StepsToolHandler.maximumSteps),
            "description": "The calls, in order.",
            "items": object([
                "tool": string("Which tool to call.", options: StepsToolHandler.stepTools.map(\.rawValue)),
                "arguments": ["type": "object", "description": "The tool's arguments."],
            ], required: ["tool"]),
        ],
        "tab": string("The tab for each step that names none, tabs steps aside."),
    ], required: ["steps"])

    /// The tabs tool. Its `tab` is the one to select or close, which needs it; the shared `tab` text is for tools that act in a tab.
    private static let tabs = object([
        "action": string("What to do. Defaults to list.", options: ["list", "new", "select", "close"]),
        "tab": string("The tab to select or close."),
        "url": string("The address to open, for a new tab."),
    ])

    private static let screenshot = object([
        "target": string("What to capture. Defaults to the viewport.", options: ["viewport", "element"]),
        "ref": ref,
        "tab": tab,
    ])

    private static let console = object([
        "since": string("What to return. Defaults to last-read: what is new since this tab's last read.", options: ["last-read", "load"]),
        "level": string("Return only entries at or above this level.", options: ["debug", "log", "info", "warn", "error"]),
        "tab": tab,
    ])

    private static let pdf = object([
        "area": string("What to save. Defaults to the whole page.", options: ["page", "viewport"]),
        "tab": tab,
    ])

    /// The sign_in tool (ofs-57v.8). No `timeoutMs`: the provider bounds its own calls (`SignInTool.fieldTimeout`), then the
    /// settle every action gets.
    private static let signIn = object([
        "item": string("Login id from this tool's list."),
        "usernameRef": string("Username field, if not found."),
        "passwordRef": string("Password field, if not found."),
        "submit": boolean("Submit after filling. Default true."),
        "submitRef": string("Button to click to submit."),
        "tab": tab,
    ])

    /// The fill_totp tool (ofs-57v.9). No `timeoutMs`: the provider bounds its own calls, then the settle every action gets.
    private static let fillTotp = object([
        "ref": string("The code field's ref (any box of a split code), from a snapshot read."),
        "item": string("Login id from this tool's list."),
        "submit": boolean("Press Enter after typing. Default true."),
        "submitRef": string("Button to click to submit."),
        "tab": tab,
    ], required: ["ref"])

    /// The request_human tool (ofs-ml8.6): the wait's defaults and bounds are `RequestHumanTool`'s.
    private static let requestHuman = object([
        "reason": string("What the person needs to do, in one sentence."),
        "timeoutMs": integer("Wait for the person to take over, in ms. Default 10 min, max 30."),
        "tab": tab,
    ], required: ["reason"])
}
