import Foundation
import MCP
import OffstageEngine

/// The `evaluate` tool (ofs-5uz.7): runs the agent's JavaScript, the body of an
/// async function, in the tab's page and returns what it returns as JSON.
///
/// - **World.** `isolated` (the default, as the frozen schema says) is a world of the agent's own, apart from the
///   page's scripts and from Offstage's own (`ScriptWorld`); `page` is the page's world, with its globals.
/// - **Guards**: a profile whose evaluate switch is off refuses the call before
///   anything else (`ProfilePolicyResolving.requireEvaluateAllowed`, `ProfilePolicyRefusal`); the engine refuses it
///   while a fill lock is held (`EngineError.fillLocked`), in either world.
/// - **Reply.** Offstage's outcome line (the world, and the result's type and size), then the tab's URL and title and
///   the result as JSON in the untrusted block: whatever a script returns came from the page. Above 8,000 characters
///   the response contract saves the whole result to the session's spill folder and keeps the first 1,000 inline.
///   Page notices (alerts the script raised and Offstage accepted, held dialogs) follow, as for every tool.
/// - **Failures.** An exception names its line in Offstage's words, and its type too when that is one of the platform's
///   own (`ScriptException.standardName`); its name and message (page text: a page can throw any name) go in the
///   untrusted block. A script that does not parse never ran. A timeout says the script may still be running. A
///   dialog held on the page fails the call at once, naming it; one the script opens does the same, and the script
///   waits there.
/// - **Timeout.** `timeout`, 30 s: the frozen schema has no `timeoutMs`. Long enough for scripts that await the
///   network through the session's login; a page whose script hangs costs at most that per call.
/// - **Repeatable** (ofs-5uz.4).
///   `repeatable: true` says the script is safe to run twice: when the page loads another document while it runs and the
///   call gets no answer, the engine runs it once more in the new document within the same timeout, and the reply says so
///   first among its details (`ranAgainLine`); a page that loads yet another during the second run fails the call as one
///   that kept navigating (`EngineError.scriptKeptNavigating`). Without it (the default) such a call fails as it always
///   has. A script that returned or threw is never run again.
public struct EvaluateTool: ToolRunning {
    /// How long a script may run before the call gives up on it.
    public static let timeout: Duration = .seconds(30)
    /// The longest exception message a reply quotes; the rest is cut with an ellipsis.
    static let maximumMessageLength = 2_000

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let policies: any ProfilePolicyResolving
    private let timeout: Duration

    public init(engine: any BrowserEngine, tabs: any TabResolving, policies: any ProfilePolicyResolving,
                timeout: Duration = EvaluateTool.timeout) {
        self.engine = engine
        self.tabs = tabs
        self.policies = policies
        self.timeout = timeout
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        try await policies.requireEvaluateAllowed(for: call.caller)
        // A read-only session refuses the agent's scripts in both worlds (ofs-5uz.32); the engine refuses them as well.
        try await ReadOnlyCheck.refuse(.script, for: call.caller, using: policies)
        let arguments = ToolArguments(call.arguments)
        let script = try Self.script(from: arguments)
        let bindings = try Self.bindings(from: arguments)
        let world = try Self.world(from: arguments)
        let repeatable = try arguments.bool("repeatable") ?? false
        let tab = try await tabs.resolveTab(for: call.caller, requested: arguments.string("tab"))
        let reply: ToolReply
        do throws(EngineError) {
            let result = try await engine.evaluate(script, arguments: bindings, world: world, repeatable: repeatable, in: tab.tab,
                                                   timeout: timeout)
            let page = (try? await engine.tabs(in: tab.session))?.first { $0.tab == tab.tab }
            var success = Self.reply(for: result.value, script: script, world: world, page: page)
            if result.ranAgainAfterNavigation { success.details.insert(Self.ranAgainLine, at: 0) }
            reply = success
        } catch {
            reply = Self.reply(for: error, timeout: timeout)
        }
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Arguments

    static func script(from arguments: ToolArguments) throws(EngineError) -> String {
        guard let script = try arguments.string("script"), !script.allSatisfy(\.isWhitespace) else {
            throw .invalidRequest("give a script: the body of an async function, such as return document.title")
        }
        return script
    }

    /// `arguments`: an object of names to JSON values, bound as the function's parameters (the engine checks the names).
    static func bindings(from arguments: ToolArguments) throws(EngineError) -> [String: ScriptValue] {
        switch arguments.values["arguments"] {
        case nil, .null?: return [:]
        case .object(let fields)?: return fields.mapValues(ScriptValue.init(mcpValue:))
        default: throw .invalidRequest("arguments must be an object of names to values, such as {\"selector\": \"h1\"}")
        }
    }

    static func world(from arguments: ToolArguments) throws(EngineError) -> ScriptWorld {
        switch try arguments.string("world") {
        case nil, "isolated": .isolated
        case "page": .page
        case let other?: throw .invalidRequest("world must be isolated or page, not \"\(other.count > 40 ? String(other.prefix(40)) + "…" : other)\"")
        }
    }

    // MARK: Reply

    /// The line a reply puts first among its details when the engine ran a repeatable script a second time, because the
    /// page loaded another document while the first run went unanswered (`ScriptResult.ranAgainAfterNavigation`, ofs-5uz.4).
    public static let ranAgainLine = "retried: the page loaded another document while the script ran, so it was run again in the new one"

    private static func worldName(_ world: ScriptWorld) -> String {
        switch world {
        case .isolated: "the isolated world"
        case .page: "the page's world"
        }
    }

    static func reply(for value: ScriptValue, script: String, world: ScriptWorld, page: TabSummary?) -> ToolReply {
        let outcome = "The script ran in \(worldName(world)) and returned \(summary(of: value, script: script))."
        return ToolReply(outcome: outcome,
                         page: PageContent(url: page?.url?.absoluteString, title: page?.title?.isEmpty == false ? page?.title : nil,
                                           body: value.jsonText))
    }

    /// The result's type and size, in Offstage's words: never its content, which is page text.
    static func summary(of value: ScriptValue, script: String) -> String {
        switch value {
        case .null where !mentionsReturn(script):
            "nothing (null): the script is the body of an async function, so give its result with return"
        case .null: "null"
        case .bool: "a boolean"
        case .number: "a number"
        case .string(let text): "a string of \(counted(text.count, "character"))"
        case .array(let values): "an array of \(counted(values.count, "item"))"
        case .object(let fields): "an object with \(counted(fields.count, "key"))"
        }
    }

    private static func mentionsReturn(_ script: String) -> Bool {
        script.contains(#/\breturn\b/#)
    }

    private static func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    static func reply(for error: EngineError, timeout: Duration) -> ToolReply {
        switch error {
        case .scriptException(let exception):
            let outcome = exception.didRun
                ? "The script threw \(exception.label)\(exception.place); what it did before that stays done. Fix the script and run it again."
                : "The script did not run: it has \(exception.standardName.map { "a \($0)" } ?? "an error")\(exception.place). Fix it and run it again."
            let message = exception.message.count > maximumMessageLength
                ? String(exception.message.prefix(maximumMessageLength)) + "…" : exception.message
            let kind = exception.didRun ? "exception" : "syntax error"
            return ToolReply(outcome: outcome, isError: true,
                             page: PageContent(body: "\(kind): " + (exception.name.map { "\($0): " } ?? "") + message))
        case .timedOut:
            return .failure("The script did not finish within \(seconds(timeout)), so its result is lost. It may still be running in the "
                + "page (a loop, or a wait that never ends). Make it finish sooner; if later calls on this tab time out too, close the tab "
                + "(\(V1Tool.tabs.rawValue), action close) and open a new one.")
        case .blockedByDialog:
            return .failure(EngineToolCall.message(for: error) + " If the script opened it, the script waits there and goes on "
                + "after the answer, but this call's result is not returned.")
        default:
            return .failure(EngineToolCall.message(for: error))
        }
    }

    private static func seconds(_ duration: Duration) -> String {
        let seconds = Int(duration.components.seconds)
        return seconds == 1 ? "1 second" : "\(seconds) seconds"
    }
}
