import Foundation
import OffstageIdentity
import RelayWire
@preconcurrency import XPC

/// `offstage-mcp --status` and its siblings (`--counters`, `--dev-force-activation`): sends one
/// command to the app and prints the JSON answer.
///
/// It goes through the same peer check as the relay, so a binary that is not the signed helper
/// is refused and gets no listing. It also starts the app, as any connection does.
enum AppStatusQuery {
    /// Runs the query and prints the answer. Returns the exit code: 0 with the JSON on stdout, 1
    /// with the reason on stderr.
    static func run(command: String = "status", timeout: DispatchTimeInterval = .seconds(30)) -> Int32 {
        switch fetch(command: command, timeout: timeout) {
        case .success(let json):
            FileHandle.standardOutput.write(Data((json + "\n").utf8))
            return 0
        case .failure(let failure):
            FileHandle.standardError.write(Data("offstage-mcp: \(failure.reason)\n".utf8))
            return 1
        }
    }

    /// Sends `command` to the app and returns the JSON it answered, or why there is none.
    static func fetch(command: String, timeout: DispatchTimeInterval = .seconds(30)) -> Result<String, LinkFailure> {
        let log = FileRelayLog()
        let queue = DispatchQueue(label: "offstage-mcp.status")
        let connection = AppConnection.make(queue: queue, log: log)
        let outcome = Outcome()
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_activate(connection)
        xpc_connection_send_message_with_reply(connection, WireMessage.command(command).xpcMessage(), queue) { reply in
            outcome.finish(with: reply)
        }
        let finished = outcome.wait(timeout: timeout)
        xpc_connection_cancel(connection)
        guard finished, let result = outcome.result else { return .failure(LinkFailure(reason: "the app did not answer in time")) }
        return result
    }

    /// The reply, handed from the XPC queue to the waiting caller.
    private final class Outcome: @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private(set) var result: Result<String, LinkFailure>?

        func finish(with reply: xpc_object_t) {
            if let json = WireMessage.json(inReply: reply) {
                result = .success(json)
            } else {
                let description = WireMessage.errorDescription(of: reply)
                result = .failure(LinkFailure(reason: AppRefusal(errorDescription: description)?.message()
                    ?? "the app refused or dropped the connection: \(description)"))
            }
            done.signal()
        }

        func wait(timeout: DispatchTimeInterval) -> Bool {
            done.wait(timeout: .now() + timeout) == .success
        }
    }
}
