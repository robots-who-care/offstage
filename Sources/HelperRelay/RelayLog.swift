import Foundation
import OffstageIdentity
import os

/// Where the relay records what it does. Frame contents never go to the event log.
protocol RelayLog: Sendable {
    /// Records one event, for example `("connected", ["attach": "new"])`.
    func event(_ name: String, _ fields: [String: String])

    /// Records one frame verbatim, in direction `c2a` (Claude to app), `a2c` (app to Claude) or `h2c` (a reply the helper
    /// made itself, such as the retryable `-32050` error). A no-op unless tracing is on.
    func trace(_ direction: String, _ frame: Data)
}

extension RelayLog {
    func event(_ name: String) { event(name, [:]) }
}

/// Logs to the unified log, and to JSONL files when the debug environment asks for them:
///
/// - `OFFSTAGE_MCP_HELPER_LOG=<path>`: one JSON line per event;
/// - `OFFSTAGE_MCP_TRACE=<path>`: one JSON line per frame, verbatim (it contains page content and
///   the values typed through `fill`; for debugging only), except the dialog tool's `prompt_text` and
///   the value of each fill field marked `secret`, which are written as their lengths (`TraceRedaction`).
final class FileRelayLog: RelayLog, @unchecked Sendable {
    private let logger = Logger(subsystem: OffstageIdentity.logSubsystem, category: "relay")
    private let eventFile: JSONLinesFile?
    private let traceFile: JSONLinesFile?

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        eventFile = environment["OFFSTAGE_MCP_HELPER_LOG"].map(JSONLinesFile.init(path:))
        traceFile = environment["OFFSTAGE_MCP_TRACE"].map(JSONLinesFile.init(path:))
    }

    func event(_ name: String, _ fields: [String: String]) {
        let detail = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        logger.info("\(name, privacy: .public) \(detail, privacy: .public)")
        eventFile?.append(fields.merging(["event": name]) { current, _ in current })
    }

    func trace(_ direction: String, _ frame: Data) {
        guard let traceFile else { return }
        traceFile.append(["dir": direction, "line": String(decoding: TraceRedaction.redacting(frame), as: UTF8.self)])
    }
}

/// Appends JSON objects, one per line, each with a timestamp and the process id.
final class JSONLinesFile: @unchecked Sendable {
    private let handle: FileHandle?
    private let lock = NSLock()

    init(path: String) {
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        handle = FileHandle(forWritingAtPath: path)
        _ = try? handle?.seekToEnd()
    }

    func append(_ fields: [String: String]) {
        guard let handle else { return }
        var record = fields
        record["time"] = ISO8601DateFormatter.string(
            from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        record["pid"] = String(getpid())
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        lock.lock()
        defer { lock.unlock() }
        try? handle.write(contentsOf: data + Data("\n".utf8))
    }
}
