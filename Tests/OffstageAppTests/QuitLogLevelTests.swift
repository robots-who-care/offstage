import Foundation
import Testing

/// ofs-42z: the quit paths' log lines must reach the log store after the process is gone. Info
/// messages live only in memory unless a fault or an error follows in the same process, so a
/// logout or restart, which ends the process, discarded every one of them at the sitting of
/// 2026-12-26 (sitting step H). This reads the source: every logger call that writes a quit-path
/// line in `AppController`, and the log closure it gives `SIGTERMHandler`, is `.notice` or higher.
@Suite("Quit log level")
struct QuitLogLevelTests {
    private static let source: String = {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appending(path: "Sources/Offstage/AppController.swift")
        return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    }()

    /// The start of each quit-path line, as `AppController` logs it.
    private static let quitMessages = [
        "terminate request ", "quit requested: ", "quit prepared: ", "quit preparation ran out of time",
        "goodbye sent", "quit answered on the first request ", "stores written before quit: ",
        "NSWorkspace announced ",
    ]

    private static func isBelowNotice(_ line: Substring) -> Bool {
        line.contains("logger.info(") || line.contains("logger.debug(") || line.contains("logger.trace(")
    }

    @Test("every quit-path line logs at notice or higher")
    func quitLinesPersist() throws {
        try #require(!Self.source.isEmpty, "could not read Sources/Offstage/AppController.swift")
        let lines = Self.source.split(separator: "\n", omittingEmptySubsequences: false)
        for message in Self.quitMessages {
            let calls = lines.filter { $0.contains("logger.") && $0.contains("(\"\(message)") }
            #expect(!calls.isEmpty, "no logger call found for \"\(message)\"")
            for call in calls {
                #expect(!Self.isBelowNotice(call), "\"\(message)\" logs below notice: \(call.trimmingCharacters(in: .whitespaces))")
            }
        }
    }

    @Test("the SIGTERM handler's log closure logs at notice or higher")
    func sigtermLinesPersist() throws {
        try #require(!Self.source.isEmpty, "could not read Sources/Offstage/AppController.swift")
        let start = try #require(Self.source.range(of: "log: { line, isError in"), "no log closure for SIGTERMHandler")
        let closure = Self.source[start.upperBound...].prefix(400)
        let lines = closure.split(separator: "\n")
        let calls = lines.prefix(while: { !$0.contains("let handler = SIGTERMHandler(") }).filter { $0.contains("logger.") }
        #expect(calls.count == 2, "expected an error call and a non-error call, found \(calls.count)")
        for call in calls {
            #expect(!Self.isBelowNotice(call), "the SIGTERM handler logs below notice: \(call.trimmingCharacters(in: .whitespaces))")
        }
    }
}
