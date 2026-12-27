import Foundation

/// Maps command names to handlers. Each call is wall-timed, runs under a user-initiated
/// activity (as the app's tool calls do), and is written to the action log.
@MainActor
final class CommandRouter {
    /// Result keys copied into the action log line as well as the reply: the settle measurement (ofs-1t4.4),
    /// which holds signals, timings and request kinds only, never page text or URLs.
    static let loggedResultKeys = ["settle", "after"]

    typealias Handler = @MainActor (ProbeArguments) async throws -> [String: Any]

    private var handlers: [String: Handler] = [:]
    private let log: ActionLog

    init(log: ActionLog) {
        self.log = log
    }

    func register(_ name: String, _ handler: @escaping Handler) {
        handlers[name] = handler
    }

    /// Runs one request line, `{"cmd": ..., "args": {...}}`, and returns the reply line:
    /// `{"ok", "cmd", "ms", "result" | "error"}`.
    func handle(_ line: Data) async -> Data {
        let started = ContinuousClock.now
        let (command, arguments) = Self.decode(line)
        var reply: [String: Any] = ["cmd": command]
        var logged: [String: Any] = [:]
        do {
            guard let handler = handlers[command] else {
                throw ProbeError.usage("unknown command '\(command)'; run offstage-probe help")
            }
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "offstage-probe \(command)")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let result = try await handler(arguments)
            for key in Self.loggedResultKeys { if let value = result[key] { logged[key] = value } }
            reply["result"] = result
            reply["ok"] = true
        } catch {
            reply["ok"] = false
            reply["error"] = String(describing: error)
        }
        let milliseconds = started.duration(to: .now).milliseconds
        reply["ms"] = milliseconds
        log.record(command: command, arguments: arguments, ok: reply["ok"] as? Bool ?? false,
                   milliseconds: milliseconds, error: reply["error"] as? String, extra: logged)
        return JSONValues.encode(reply)
    }

    private static func decode(_ line: Data) -> (String, ProbeArguments) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let command = object["cmd"] as? String else {
            return ("(unreadable request)", ProbeArguments(values: [:]))
        }
        return (command, ProbeArguments(values: object["args"] as? [String: Any] ?? [:]))
    }
}
