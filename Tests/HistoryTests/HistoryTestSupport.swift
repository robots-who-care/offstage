import Foundation
import SQLite3
import Synchronization

@testable import History

/// Each test works in its own folder under the system temporary directory, never the person's state folder, and removes
/// it when it ends (`defer { try? FileManager.default.removeItem(at: folder) }` right after the call).
func makeScratchFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(
        path: "offstage-history-test-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// The lines a store logged.
final class LogLines: Sendable {
    private let lines = Mutex<[String]>([])

    func add(_ line: String) { lines.withLock { $0.append(line) } }

    var all: [String] { lines.withLock { $0 } }

    func count(containing fragment: String) -> Int { all.filter { $0.contains(fragment) }.count }
}

/// 2027-01-02T03:04:05Z, the clock of tests that name a moved-aside file.
let fixedNow = Date(timeIntervalSince1970: 1_798_859_045)

func makeStore(in folder: URL, log: LogLines = LogLines(), redact: @escaping @Sendable (String) -> String = { $0 },
               now: @escaping @Sendable () -> Date = { fixedNow }) -> HistoryStore {
    HistoryStore(folder: folder, redaction: HistoryRedaction(redact), log: { log.add($0) }, now: now)
}

extension HistoryStore {
    /// Opens the store and waits until the open has finished.
    func openAndWait() async -> HistoryStoreState {
        open()
        await flush()
        return state
    }
}

/// A connection of the test's own to a store's file, to read what the store wrote.
func inspect(_ file: URL) throws -> SQLiteConnection {
    try SQLiteConnection(path: file.path, flags: SQLITE_OPEN_READWRITE)
}

extension SQLiteConnection {
    /// The rows of `sql`, each column as text (integers and reals printed, null as nil).
    func strings(_ sql: String, _ bindings: [SQLiteBinding] = []) throws -> [[String?]] {
        try rows(sql, bindings).map { row in
            row.map { value in
                switch value {
                case .integer(let number): String(number)
                case .real(let number): String(number)
                case .text(let text): text
                case .null: nil
                }
            }
        }
    }

    func count(_ table: String) throws -> Int64 {
        try integer("SELECT count(*) FROM \(table)") ?? -1
    }
}

func mode(of path: String) -> Int? {
    var status = stat()
    guard lstat(path, &status) == 0 else { return nil }
    return Int(status.st_mode & 0o7777)
}

func fileNames(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
}

/// A tool call row for `session`, started at `at`.
func toolCall(_ session: String, tool: String = "read", description: String = "read the page on example.test",
              at: Date = fixedNow) -> HistoryRecord {
    .toolCall(HistoryToolCall(session: session, tool: tool, mode: "text", description: description, outcome: .ok,
                              startedAt: at, duration: .milliseconds(12)))
}
