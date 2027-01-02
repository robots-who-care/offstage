import Foundation
import RelayWire
@preconcurrency import XPC

/// `offstage-mcp session-event`: what a Claude Code `SessionStart` hook runs.
///
/// Claude passes the hook payload as JSON on stdin. The command forwards the session id to the app
/// together with the hook's ancestor pids, so the app can find the helper Claude started and move
/// it to the new session (`/clear`, `startup`, `resume`, `fork`).
///
/// The command never starts the app. It asks the process table whether the app is running, never the Mach service,
/// which would make launchd start it. After the user quits the app, a session's relay stands down until its next tool
/// call; a `/clear` in that session must not bring the app back either, so a `clear` hook finds no app and does nothing.
/// (This does not keep the app from starting in projects that never use it: the user-scope MCP entry starts a relay in
/// every project, and the relay connects at once.) A `startup`, `resume` or `fork` hook can run before launchd has started
/// the app for the new relay beside it, so it looks again every `pollInterval` until `answerReserve` before the end of
/// the budget, and only then gives up.
///
/// A hook must never get in Claude's way, so the command prints nothing (a hook's stdout becomes
/// conversation context), always exits 0, and gives up after `budget`. Failures go to the helper's
/// event log and the unified log.
public enum SessionEventCommand {
    /// Total time for reading the payload and getting the app's answer.
    public static let budget: DispatchTimeInterval = .milliseconds(900)

    /// How often a hook other than `clear` looks again for an app that launchd may be starting.
    static let pollInterval: TimeInterval = 0.05

    /// The end of the budget kept for the app's answer: a hook stops looking for the app this long before its deadline.
    static let answerReserve: DispatchTimeInterval = .milliseconds(300)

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
        run(appIsRunning: AppRunningCheck.isRunning, readPayload: readStandardInput(until:), send: { send($0, until: $1, log: $2) })
    }

    /// `run()` with the process check, the payload and the app round trip replaced, for tests.
    static func run(
        appIsRunning: () -> Bool,
        readPayload: (DispatchTime) -> Data?,
        send: (SessionStartEvent, DispatchTime, any RelayLog) -> Result<SessionEventAcknowledgment, LinkFailure>
    ) -> Int32 {
        let log = FileRelayLog()
        let deadline = DispatchTime.now() + budget
        guard let payload = readPayload(deadline),
              let event = makeEvent(from: payload, ancestorPIDs: ProcessAncestry.ancestors()) else {
            log.event("session-event-skipped", ["reason": "no readable hook payload with a session_id"])
            return 0
        }
        if !appIsRunning() {
            let startedMeanwhile = event.source != "clear" && waitForApp(appIsRunning, until: deadline - answerReserve)
            guard startedMeanwhile else {
                log.event("session-event-skipped", [
                    "reason": event.source == "clear" ? "the app is not running" : "the app did not start in time",
                    "source": event.source, "session": event.sessionID,
                ])
                return 0
            }
        }
        switch send(event, deadline, log) {
        case .success(let acknowledgment):
            log.event("session-event", [
                "source": event.source, "outcome": acknowledgment.outcome.rawValue, "session": event.sessionID,
            ])
        case .failure(let failure):
            log.event("session-event-failed", ["reason": failure.reason, "session": event.sessionID])
        }
        return 0
    }

    /// Looks for the app every `pollInterval` until `limit`; true once it is running.
    static func waitForApp(_ appIsRunning: () -> Bool, until limit: DispatchTime) -> Bool {
        while DispatchTime.now() < limit {
            Thread.sleep(forTimeInterval: pollInterval)
            if appIsRunning() { return true }
        }
        return false
    }

    private static func readStandardInput(until deadline: DispatchTime) -> Data? {
        let box = PayloadBox()
        let thread = Thread { box.finish(with: FileHandle.standardInput.readDataToEndOfFile()) }
        thread.start()
        return box.wait(until: deadline)
    }

    private static func send(
        _ event: SessionStartEvent, until deadline: DispatchTime, log: any RelayLog
    ) -> Result<SessionEventAcknowledgment, LinkFailure> {
        let queue = DispatchQueue(label: "offstage-mcp.session-event")
        let connection = AppConnection.make(queue: queue, log: log)
        let outcome = ReplyBox()
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_activate(connection)
        xpc_connection_send_message_with_reply(connection, WireMessage.sessionEvent(event).xpcMessage(), queue) { reply in
            outcome.finish(with: Self.acknowledgment(in: reply))
        }
        let result = outcome.wait(until: deadline) ?? .failure(LinkFailure(reason: "the app did not answer in time"))
        xpc_connection_cancel(connection)
        return result
    }

    private static func acknowledgment(in reply: xpc_object_t) -> Result<SessionEventAcknowledgment, LinkFailure> {
        guard let json = WireMessage.json(inReply: reply),
              let acknowledgment = try? JSONDecoder().decode(SessionEventAcknowledgment.self, from: Data(json.utf8)) else {
            return .failure(LinkFailure(reason: "no usable answer: \(WireMessage.errorDescription(of: reply))"))
        }
        return .success(acknowledgment)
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
private final class ReplyBox: DeadlineBox<Result<SessionEventAcknowledgment, LinkFailure>>, @unchecked Sendable {}
