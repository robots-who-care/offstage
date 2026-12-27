import Foundation
import RelayWire
@preconcurrency import XPC

/// `offstage-mcp session-event`: what a Claude Code `SessionStart` hook runs.
///
/// Claude passes the hook payload as JSON on stdin. The command forwards the session id to the app
/// together with the hook's ancestor pids, so the app can find the helper Claude started and move
/// it to the new session (`/clear`, `startup`, `resume`, `fork`).
///
/// A hook must never get in Claude's way, so the command prints nothing (a hook's stdout becomes
/// conversation context), always exits 0, and gives up after `budget`. Failures go to the helper's
/// event log and the unified log.
public enum SessionEventCommand {
    /// Total time for reading the payload and getting the app's answer.
    public static let budget: DispatchTimeInterval = .milliseconds(900)

    /// The fields of Claude's hook payload this command uses; the rest is ignored.
    struct HookPayload: Decodable {
        var sessionID: String
        var source: String?
        var currentDirectory: String?
        var transcriptPath: String?

        private enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case source
            case currentDirectory = "cwd"
            case transcriptPath = "transcript_path"
        }
    }

    /// Builds the event from a hook payload, or nil when the payload has no session id.
    static func makeEvent(from payload: Data, ancestorPIDs: [Int]) -> SessionStartEvent? {
        guard let hook = try? JSONDecoder().decode(HookPayload.self, from: payload), !hook.sessionID.isEmpty else {
            return nil
        }
        return SessionStartEvent(
            sessionID: hook.sessionID, source: hook.source ?? "unknown", currentDirectory: hook.currentDirectory,
            transcriptPath: hook.transcriptPath, ancestorPIDs: ancestorPIDs)
    }

    /// Runs the command and returns the exit code, which is always 0.
    public static func run() -> Int32 {
        let log = FileRelayLog()
        let deadline = DispatchTime.now() + budget
        guard let payload = readStandardInput(until: deadline),
              let event = makeEvent(from: payload, ancestorPIDs: ProcessAncestry.ancestors()) else {
            log.event("session-event-skipped", ["reason": "no readable hook payload with a session_id"])
            return 0
        }
        switch send(event, until: deadline, log: log) {
        case .success(let acknowledgement):
            log.event("session-event", [
                "source": event.source, "outcome": acknowledgement.outcome.rawValue, "session": event.sessionID,
            ])
        case .failure(let failure):
            log.event("session-event-failed", ["reason": failure.reason, "session": event.sessionID])
        }
        return 0
    }

    private static func readStandardInput(until deadline: DispatchTime) -> Data? {
        let box = PayloadBox()
        let thread = Thread { box.finish(with: FileHandle.standardInput.readDataToEndOfFile()) }
        thread.start()
        return box.wait(until: deadline)
    }

    private static func send(
        _ event: SessionStartEvent, until deadline: DispatchTime, log: any RelayLog
    ) -> Result<SessionEventAcknowledgement, LinkFailure> {
        let queue = DispatchQueue(label: "offstage-mcp.session-event")
        let connection = AppConnection.make(queue: queue, log: log)
        let outcome = ReplyBox()
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_activate(connection)
        xpc_connection_send_message_with_reply(connection, WireMessage.sessionEvent(event).xpcMessage(), queue) { reply in
            outcome.finish(with: Self.acknowledgement(in: reply))
        }
        let result = outcome.wait(until: deadline) ?? .failure(LinkFailure(reason: "the app did not answer in time"))
        xpc_connection_cancel(connection)
        return result
    }

    private static func acknowledgement(in reply: xpc_object_t) -> Result<SessionEventAcknowledgement, LinkFailure> {
        guard let json = WireMessage.json(inReply: reply),
              let acknowledgement = try? JSONDecoder().decode(SessionEventAcknowledgement.self, from: Data(json.utf8)) else {
            return .failure(LinkFailure(reason: "no usable answer: \(WireMessage.errorDescription(of: reply))"))
        }
        return .success(acknowledgement)
    }
}

/// A value handed from the thread that produced it to the one waiting, with a deadline.
private class DeadlineBox<Value: Sendable>: @unchecked Sendable {
    private let done = DispatchSemaphore(value: 0)
    private var value: Value?

    func finish(with newValue: Value) {
        value = newValue
        done.signal()
    }

    func wait(until deadline: DispatchTime) -> Value? {
        done.wait(timeout: deadline) == .success ? value : nil
    }
}

private final class PayloadBox: DeadlineBox<Data>, @unchecked Sendable {}
private final class ReplyBox: DeadlineBox<Result<SessionEventAcknowledgement, LinkFailure>>, @unchecked Sendable {}
