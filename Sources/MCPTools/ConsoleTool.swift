import Foundation
import MCP
import OffstageEngine

/// The `console` tool (ofs-5uz.30; docs/architecture.md, "The console tool"): what the current tab's page wrote to its
/// console, and the errors it raised, since the last time this tool read them.
///
/// - **What it holds.** Calls to `console.log`, `info`, `warn`, `error`, `debug` and `assert`, uncaught exceptions and
///   unhandled promise rejections of the tab's main frame (`ConsoleCapture`), each with its number, level, text and the
///   script address, line and column when the page gave them. The page keeps the newest 500 entries of a document.
/// - **The cursor.** By default a read returns what is new since this tab's last read (the first read of a document
///   returns everything); `since: "load"` returns everything the page still holds and moves the cursor to its end. A
///   read after the tab loaded another document says so: the entries of the document before are gone.
/// - **Filter.** `level` keeps the entries at or above it (debug, log, info, warn, error); the cursor still moves past the
///   rest, which the reply counts.
/// - **Contract.** One line per entry in the untrusted block, with newlines in a text written as `\n`; the response
///   contract redacts registered secrets and saves a body over 8,000 characters to a file. A read: it runs while sessions
///   are paused. The engine refuses it while a fill lock is held.
public struct ConsoleTool: ToolRunning {
    public static let timeout: Duration = .seconds(10)
    static let argumentNames: Set<String> = ["since", "level", "tab"]

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let timeout: Duration

    public init(engine: any BrowserEngine, tabs: any TabResolving, timeout: Duration = ConsoleTool.timeout) {
        self.engine = engine
        self.tabs = tabs
        self.timeout = timeout
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let (range, minimum) = try Self.parse(call.arguments)
        let tab = try await tabs.resolveTab(for: call.caller, requested: ToolArguments(call.arguments).string("tab"))
        let reply: ToolReply
        do throws(EngineError) {
            reply = Self.reply(for: try await engine.console(range, in: tab.tab, timeout: timeout), range: range, minimum: minimum)
        } catch {
            reply = Self.failure(error)
        }
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Arguments

    static func parse(_ values: [String: Value]) throws(EngineError) -> (ConsoleRange, ConsoleLevel?) {
        if let unknown = values.keys.filter({ !argumentNames.contains($0) }).sorted().first {
            throw .invalidRequest("console takes since, level and tab, not \(unknown)")
        }
        let arguments = ToolArguments(values)
        let range: ConsoleRange
        switch try arguments.string("since") {
        case nil, "last-read": range = .sinceLastRead
        case "load": range = .sinceLoad
        case let other?: throw .invalidRequest("since must be last-read or load, not \"\(other.count > 40 ? String(other.prefix(40)) + "…" : other)\"")
        }
        var minimum: ConsoleLevel?
        if let level = try arguments.string("level") {
            guard let parsed = ConsoleLevel(rawValue: level) else {
                throw .invalidRequest("level must be one of \(ConsoleLevel.allCases.map(\.rawValue).joined(separator: ", ")), not "
                    + "\"\(level.count > 40 ? String(level.prefix(40)) + "…" : level)\"")
            }
            minimum = parsed
        }
        return (range, minimum)
    }

    // MARK: Reply

    static func reply(for read: ConsoleRead, range: ConsoleRange, minimum: ConsoleLevel?) -> ToolReply {
        let kept = read.messages.filter { minimum == nil || $0.level >= minimum! }
        let hidden = read.messages.count - kept.count
        let scope = range == .sinceLoad ? "since the page loaded" : "since the last read"
        var outcome: String
        if kept.isEmpty {
            outcome = "No console messages \(scope)" + (minimum.map { " at \($0.rawValue) or above" } ?? "") + "."
        } else {
            let counts = ConsoleLevel.allCases.reversed().compactMap { level -> String? in
                let n = kept.filter { $0.level == level }.count
                return n == 0 ? nil : "\(n) \(level.rawValue)"
            }
            outcome = "\(kept.count) console message\(kept.count == 1 ? "" : "s") \(scope) (\(counts.joined(separator: ", ")))."
        }
        var details: [String] = []
        if hidden > 0 { details.append("\(hidden) more below the \(minimum!.rawValue) level \(hidden == 1 ? "was" : "were") skipped; the next read starts after them.") }
        if read.dropped > 0 {
            details.append("\(read.dropped) earlier message\(read.dropped == 1 ? "" : "s") dropped: the page keeps only the newest "
                + "\(ConsoleRead.bufferSize), and they came and went before this read.")
        }
        if read.documentChanged {
            details.append("The tab holds another document than the last read saw (it navigated or reloaded), so the earlier "
                + "document's messages are gone. Read again after each page you need.")
        }
        let body = kept.isEmpty ? nil : kept.map(line(for:)).joined(separator: "\n")
        var reply = ToolReply(outcome: outcome, page: PageContent(url: read.url, title: read.title, body: body))
        reply.details = details
        return reply
    }

    /// `#12 warn  text  (source:line:column)`; an uncaught error or rejection adds its kind after the level.
    static func line(for message: ConsoleMessage) -> String {
        var line = "#\(message.number) \(message.level.rawValue)"
        if message.kind != .console { line += " \(message.kind.rawValue)" }
        line += "  " + message.text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\n")
        if let source = message.source, !source.isEmpty {
            line += "  (\(source)"
            if let number = message.line { line += ":\(number)" + (message.column.map { ":\($0)" } ?? "") }
            line += ")"
        }
        return line
    }

    /// A fill lock's refusal reads exactly as read's and evaluate's (`EngineToolCall.message`), so every tool the lock refuses
    /// answers with the same words (ofs-5uz.12).
    static func failure(_ error: EngineError) -> ToolReply {
        .failure(EngineToolCall.message(for: error))
    }
}
