import Foundation
import MCP
import MCPTools
import OffstageEngine
import Synchronization
import Testing

/// The process-wide redaction set (ofs-57v.6): resolved values with their spellings, how long each kind stays, and one
/// set applied to every session's replies. The values are made up for the tests; failures print lengths, not values.
@Suite("Redaction set")
struct RedactionSetTests {
    /// A clock a test moves by hand.
    final class ManualClock: Sendable {
        private let instant = Mutex(ContinuousClock.now)
        var now: ContinuousClock.Instant { instant.withLock { $0 } }
        func advance(by duration: Duration) { instant.withLock { $0 += duration } }
    }

    private static func text(of result: CallTool.Result) -> String {
        result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
    }

    @Test("a resolved value is registered with every spelling a page or an address gives it")
    func spellings() {
        let set = RedactionSet()
        let value = "fx Pw&<\"'/ä-17"
        set.registerResolved(value, keptFor: nil)
        let forms = [
            value,
            value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"))!,
            value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!,
            "fx Pw&amp;&lt;&quot;&#39;/ä-17",
            #"fx Pw&<\"'/ä-17"#,
        ]
        for (index, form) in forms.enumerated() {
            let redacted = set.redact("before \(form) after")
            let kept = redacted.contains(form)
            #expect(!kept, "spelling \(index) (\(form.count) characters) was kept")
            #expect(redacted == "before \(RedactionSet.replacement) after", "spelling \(index): \(redacted.count) characters")
        }
        #expect(set.count >= forms.count)
    }

    @Test("a value kept for a duration leaves the set when it ends; one kept for the process never does")
    func retention() {
        let clock = ManualClock()
        let set = RedactionSet(now: { clock.now })
        set.registerResolved("481902", keptFor: .seconds(90))
        set.registerResolved("fx-process-password-31", keptFor: nil)
        // A value every spelling of which is the value itself is one entry, not one per spelling.
        #expect(set.count == 2, "\(set.count) entries")
        #expect(set.redact("code 481902, password fx-process-password-31") == "code [redacted], password [redacted]")
        clock.advance(by: .seconds(89))
        #expect(set.redact("code 481902") == "code [redacted]", "still inside its retention")
        clock.advance(by: .seconds(2))
        #expect(set.redact("code 481902") == "code 481902", "past its retention the code is an ordinary number again")
        clock.advance(by: .seconds(86_400 * 30))
        #expect(set.redact("password fx-process-password-31") == "password [redacted]")
        // Registered again, a value keeps the later end, and never wins.
        set.register("fx-twice-7", keptFor: .seconds(10))
        set.register("fx-twice-7", keptFor: nil)
        set.register("fx-twice-7", keptFor: .seconds(1))
        clock.advance(by: .seconds(3_600))
        #expect(set.redact("fx-twice-7") == "[redacted]")
    }

    @Test("overlapping values leave no part of either behind, and a value inside the placeholder never rewrites it")
    func overlaps() {
        let set = RedactionSet()
        set.register("abcdef")
        set.register("cdefgh")
        set.register("dac")
        #expect(set.redact("x abcdefgh y") == "x [redacted] y")
        #expect(set.redact("abcdef cdefgh") == "[redacted] [redacted]")
        // "dac" occurs in "[redacted]": the placeholder is written after every match is found, so it stays whole.
        #expect(set.redact("abcdef") == "[redacted]")
        #expect(set.redact("a dac b") == "a [redacted] b")
        let extended = RedactionSet(adding: ["fx-call-only"], to: set)
        #expect(extended.redact("abcdef fx-call-only") == "[redacted] [redacted]")
        #expect(set.redact("fx-call-only") == "fx-call-only", "the base set does not take the extension's values")
    }

    @Test("one set answers for every session: a value one session's fill resolved is redacted from another session's reply")
    func everySession() async throws {
        let set = RedactionSet()
        let contract = ResponseContract(redaction: set)
        let value = "fx-Resolved-Elsewhere-62"
        set.registerResolved(value, keptFor: nil)
        struct EchoRunner: ToolRunning {
            let value: String
            func run(_ call: ToolCall) async throws -> ToolReply {
                // The page put the value in its title, its address and its text, and a script threw it as an error.
                var reply = ToolReply.content("Read the page as text.", url: "http://127.0.0.1/?p=\(value)", title: value, body: "x \(value) y")
                reply.details = ["the script threw Error: \(value)"]
                return reply
            }
        }
        let handler = ContractToolHandler(runner: EchoRunner(value: value), contract: contract)
        for (session, connection) in [("claude-a", 1), ("claude-b", 2)] {
            let caller = CallerIdentity(claudeSessionID: session, projectDirectory: nil, connectionID: connection)
            let output = Self.text(of: try await handler.handle(ToolCall(tool: .read, arguments: [:], caller: caller)))
            let leaked = output.contains(value)
            #expect(!leaked, "session \(session)'s reply holds the value")
            #expect(output.components(separatedBy: RedactionSet.replacement).count - 1 == 4, "\(session): \(output.count) characters")
        }
    }

    @Test("an error a tool does not map leaves through the contract, named by domain and code, never by its text")
    func unmappedError() async throws {
        let value = "fx-Thrown-Value-18"
        let set = RedactionSet()
        set.registerResolved(value, keptFor: nil)
        struct ThrowingRunner: ToolRunning {
            let value: String
            func run(_ call: ToolCall) async throws -> ToolReply {
                throw NSError(domain: "FxRedactionDomain", code: 3, userInfo: [NSLocalizedDescriptionKey: "page said \(value)"])
            }
        }
        let handler = StepsToolHandler(around: ContractToolHandler(runner: ThrowingRunner(value: value), contract: ResponseContract(redaction: set)))
        let caller = CallerIdentity(claudeSessionID: "claude-a", projectDirectory: nil, connectionID: 1)
        let result = try await handler.handle(ToolCall(tool: .evaluate, arguments: [:], caller: caller))
        let output = Self.text(of: result)
        #expect(result.isError == true)
        #expect(output == "The evaluate call ended with an error its tool did not report (FxRedactionDomain 3).", "\(output.count) characters")
        // A cancellation still leaves as one, for the SDK to answer.
        struct CancelledRunner: ToolRunning {
            func run(_ call: ToolCall) async throws -> ToolReply { throw CancellationError() }
        }
        let cancelled = StepsToolHandler(around: ContractToolHandler(runner: CancelledRunner(), contract: ResponseContract(redaction: set)))
        await #expect(throws: CancellationError.self) {
            _ = try await cancelled.handle(ToolCall(tool: .read, arguments: [:], caller: caller))
        }
    }
}
