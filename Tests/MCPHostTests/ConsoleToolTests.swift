import Foundation
import MCP
@testable import MCPTools
import OffstageEngine
import Testing
@testable import MCPHost

/// The console tool (ofs-5uz.30) through the real registry over a scripted engine: the arguments, the reply lines, the
/// level filter, the dropped and changed-document notes, the failures, and the response contract's redaction and spill.
@Suite("console tool")
struct ConsoleToolTests {
    private static let address = URL(string: "https://a.test/app")!
    private let page = PageEngine.Page(url: ConsoleToolTests.address, title: "App", text: "hello")

    private struct Rig {
        let engine = PageEngine()
        let registry: SessionRegistry
        let caller: CallerIdentity

        init() {
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            let attachment = ledger.attach(.fake(session: "claude-console", reconnect: false, profile: "default"))
            caller = CallerIdentity(claudeSessionID: "claude-console", projectDirectory: "/work", connectionID: attachment.connectionID)
        }

        func console(_ arguments: [String: Value]) async throws -> ToolReply {
            try await ConsoleTool(engine: engine, tabs: registry).run(ToolCall(tool: .console, arguments: arguments, caller: caller))
        }

        func rendered(_ arguments: [String: Value], redaction: RedactionSet = RedactionSet(), store: (any SpillStoring)? = nil) async throws -> CallTool.Result {
            let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                              contract: ResponseContract(redaction: redaction, spillStore: store))
            return try await handler.handle(ToolCall(tool: .console, arguments: arguments, caller: caller))
        }

        func open() async throws {
            _ = try await NavigateTool(engine: engine, tabs: registry)
                .run(ToolCall(tool: .navigate, arguments: ["url": .string(ConsoleToolTests.address.absoluteString)], caller: caller))
        }
    }

    private static func message(_ number: Int, _ level: ConsoleLevel, _ text: String, kind: ConsoleKind = .console,
                                source: String? = "https://a.test/app.js", line: Int? = 10, column: Int? = 5) -> ConsoleMessage {
        ConsoleMessage(number: number, level: level, kind: kind, text: text, source: source, line: line, column: column)
    }

    private static func text(of result: CallTool.Result) -> String {
        result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
    }

    @Test("a read lists each entry in order with level, text and place; the outcome counts the levels; the engine gets the default range")
    func reply() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        await rig.engine.answerConsole(with: .success(ConsoleRead(messages: [
            Self.message(1, .log, "booting"),
            Self.message(2, .warn, "slow\nthing", source: nil, line: nil, column: nil),
            Self.message(3, .error, "TypeError: x is undefined", kind: .uncaught, line: 42, column: nil),
            Self.message(4, .error, "Error: nope", kind: .unhandledRejection, source: nil, line: nil, column: nil),
        ], url: Self.address.absoluteString, title: "App")))

        let reply = try await rig.console([:])
        #expect(reply.outcome == "4 console messages since the last read (2 error, 1 warn, 1 log).")
        #expect(reply.isError == false)
        #expect(reply.page?.body?.components(separatedBy: "\n") == [
            "#1 log  booting  (https://a.test/app.js:10:5)",
            "#2 warn  slow\\nthing",
            "#3 error uncaught  TypeError: x is undefined  (https://a.test/app.js:42)",
            "#4 error unhandled-rejection  Error: nope",
        ])
        let call = try #require(await rig.engine.consoleCalls.last)
        #expect(call.range == .sinceLastRead && call.timeout == ConsoleTool.timeout)
    }

    @Test("since load asks for the whole document; level keeps entries at or above it and says how many were skipped")
    func rangeAndLevel() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        await rig.engine.answerConsole(with: .success(ConsoleRead(messages: [
            Self.message(1, .debug, "d"), Self.message(2, .log, "l"), Self.message(3, .warn, "w"), Self.message(4, .error, "e"),
        ])))

        let reply = try await rig.console(["since": "load", "level": "warn"])
        #expect(await rig.engine.consoleCalls.last?.range == .sinceLoad)
        #expect(reply.outcome == "2 console messages since the page loaded (1 error, 1 warn).")
        #expect(reply.details == ["2 more below the warn level were skipped; the next read starts after them."])
        #expect(reply.page?.body == "#3 warn  w  (https://a.test/app.js:10:5)\n#4 error  e  (https://a.test/app.js:10:5)")

        let none = try await rig.console(["level": "error", "since": "last-read"])
        #expect(none.outcome == "1 console message since the last read (1 error).")
        await rig.engine.answerConsole(with: .success(ConsoleRead(messages: [])))
        let empty = try await rig.console([:])
        #expect(empty.outcome == "No console messages since the last read." && empty.page?.body == nil)
    }

    @Test("dropped entries and a changed document are named in Offstage's words")
    func notes() async throws {
        let read = ConsoleRead(messages: [Self.message(900, .log, "late")], dropped: 1, documentChanged: true)
        let reply = ConsoleTool.reply(for: read, range: .sinceLastRead, minimum: nil)
        #expect(reply.details.count == 2)
        #expect(reply.details[0].hasPrefix("1 earlier message dropped: the page keeps only the newest 500"))
        #expect(reply.details[1].hasPrefix("The tab holds another document than the last read saw"))
    }

    @Test("bad arguments are refused before the engine")
    func arguments() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        for (arguments, message) in [
            (["since": Value.string("forever")], "since must be last-read or load, not \"forever\""),
            (["level": "loud"], "level must be one of debug, log, info, warn, error, not \"loud\""),
            (["since": 3], "since must be a string"),
            (["frame": "x"], "console takes since, level and tab, not frame"),
        ] as [([String: Value], String)] {
            do {
                _ = try await rig.console(arguments)
                Issue.record("\(arguments) was not refused")
            } catch let error as EngineError {
                #expect(error == .invalidRequest(message), "\(arguments)")
            }
        }
        #expect(await rig.engine.consoleCalls.isEmpty)
    }

    @Test("a fill lock and an engine without a console fail in Offstage's words")
    func failures() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        let lock = FillLock(tab: TabID("t"))
        await rig.engine.answerConsole(with: .failure(.fillLocked(lock)))
        let locked = try await rig.console([:])
        #expect(locked.isError && locked.outcome.hasPrefix("The console was not read: fill-locked:"), "\(locked.outcome)")
        await rig.engine.answerConsole(with: .failure(.capabilityUnavailable("this engine cannot read the console")))
        let unavailable = try await rig.console([:])
        #expect(unavailable.isError)
    }

    @Test("through the contract: the body is untrusted, a registered secret is scrubbed, and a long body goes to a file")
    func contract() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        let redaction = RedactionSet()
        redaction.register("hunter2-secret-value")
        await rig.engine.answerConsole(with: .success(ConsoleRead(messages: [
            Self.message(1, .error, "login failed for hunter2-secret-value"),
        ], url: Self.address.absoluteString, title: "App")))
        let result = try await rig.rendered([:], redaction: redaction)
        let text = Self.text(of: result)
        #expect(text.contains("<untrusted-page-content>"))
        #expect(!text.contains("hunter2-secret-value"), "the secret reached the reply")
        #expect(text.contains("login failed for"))

        let many = (1...400).map { Self.message($0, .log, String(repeating: "x", count: 60) + " \($0)") }
        await rig.engine.answerConsole(with: .success(ConsoleRead(messages: many)))
        let store = ScreenshotToolTests.KeptFiles()
        let long = Self.text(of: try await rig.rendered([:], store: store))
        #expect(long.contains("/spill/claude-console/"), "a body over 8,000 characters goes to a file: \(long.prefix(300))")
        #expect(long.count < 8_000 + 1_500)
    }

    @Test("console is a read while the person has paused sessions, and a read-only tool by its hints")
    func classification() {
        #expect(PauseClass.of(.console, arguments: [:]) == .read)
        #expect(V1Tool.console.definition.annotations.readOnlyHint == true)
        #expect(V1Tool.definitions.map(\.name).contains("console"))
    }
}
