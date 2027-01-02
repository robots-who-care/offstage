import Foundation
import RelayWire
@preconcurrency import XPC

// One source file, linked into MCPHostTests and WebKitEngineTests (symlinks to Tests/Shared), as RegistryIsolation.swift is:
// the host's tests and the engine's read contention test (ofs-7xb) both reach the listener as a helper does.

/// A pretend relay helper: connects to the app's listener over real XPC, says hello, and then
/// exchanges JSON-RPC frames as the real helper does (`RelayWire` messages).
final class FakeHelper: @unchecked Sendable {
    private let connection: xpc_connection_t
    private let queue = DispatchQueue(label: "fake-helper")
    private let router = ResponseRouter()
    private(set) var acknowledgment: HelloAcknowledgment?
    private let goodbyes = GoodbyeFlag()

    /// Connects through the endpoint of an in-process listener.
    init(endpoint: xpc_endpoint_t) {
        connection = xpc_connection_create_from_endpoint(endpoint)
        xpc_connection_set_target_queue(connection, queue)
        let router = self.router
        let goodbyes = self.goodbyes
        xpc_connection_set_event_handler(connection) { event in
            switch xpc_get_type(event) {
            case XPC_TYPE_DICTIONARY:
                switch try? WireMessage(xpc: event) {
                case .data(let frame)?: router.deliver(frame)
                case .goodbye?: goodbyes.set()
                default: break
                }
            case XPC_TYPE_ERROR:
                router.endOfConnection()
            default:
                break
            }
        }
        xpc_connection_activate(connection)
    }

    /// Sends the hello and waits for the acknowledgment. Nil when the app refused or never answered.
    func sayHello(_ hello: HelperHello) async -> HelloAcknowledgment? {
        let reply: xpc_object_t = await withCheckedContinuation { continuation in
            xpc_connection_send_message_with_reply(connection, WireMessage.hello(hello).xpcMessage(), queue) { reply in
                nonisolated(unsafe) let reply = reply
                continuation.resume(returning: reply)
            }
        }
        guard let json = WireMessage.json(inReply: reply),
              let acknowledgment = try? JSONDecoder().decode(HelloAcknowledgment.self, from: Data(json.utf8)) else { return nil }
        self.acknowledgment = acknowledgment
        return acknowledgment
    }

    /// Asks the app for a command's JSON answer. Nil when the app does not answer (a refused peer).
    func ask(_ command: String) async -> String? {
        let reply: xpc_object_t = await withCheckedContinuation { continuation in
            xpc_connection_send_message_with_reply(connection, WireMessage.command(command).xpcMessage(), queue) { reply in
                nonisolated(unsafe) let reply = reply
                continuation.resume(returning: reply)
            }
        }
        return WireMessage.json(inReply: reply)
    }

    /// Sends `ping` and returns the app pid it answers, or nil when it does not answer.
    func ping() async -> Int64? {
        let reply: xpc_object_t = await withCheckedContinuation { continuation in
            xpc_connection_send_message_with_reply(connection, WireMessage.command("ping").xpcMessage(), queue) { reply in
                nonisolated(unsafe) let reply = reply
                continuation.resume(returning: reply)
            }
        }
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY else { return nil }
        let pid = xpc_dictionary_get_int64(reply, "pid")
        return pid == 0 ? nil : pid
    }

    /// Sends a `SessionStart` hook event, as `offstage-mcp session-event` does, and returns the app's answer.
    func sendSessionEvent(_ event: SessionStartEvent) async -> SessionEventAcknowledgment? {
        let reply: xpc_object_t = await withCheckedContinuation { continuation in
            xpc_connection_send_message_with_reply(connection, WireMessage.sessionEvent(event).xpcMessage(), queue) { reply in
                nonisolated(unsafe) let reply = reply
                continuation.resume(returning: reply)
            }
        }
        return WireMessage.json(inReply: reply).flatMap {
            try? JSONDecoder().decode(SessionEventAcknowledgment.self, from: Data($0.utf8))
        }
    }

    /// Hands a launch over, as a copy of the app a person started does (ofs-y16), and returns the app's JSON answer: a
    /// `HandOverAcknowledgment`, or `{"error": ...}` when the peer's access does not cover it. Nil without an answer.
    func handOver(_ request: HandOverRequest) async -> String? {
        let reply: xpc_object_t = await withCheckedContinuation { continuation in
            xpc_connection_send_message_with_reply(connection, WireMessage.handOver(request).xpcMessage(), queue) { reply in
                nonisolated(unsafe) let reply = reply
                continuation.resume(returning: reply)
            }
        }
        return WireMessage.json(inReply: reply)
    }

    func send(_ json: String) {
        xpc_connection_send_message(connection, WireMessage.data(Data(json.utf8)).xpcMessage())
    }

    /// Sends a request and returns the response with the same id, skipping other frames.
    func request(id: Int, method: String, params: String = "{}") async throws -> JSONFrame {
        send(#"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#)
        return try await response(id: id)
    }

    func response(id: Int, timeout: Duration = .seconds(10)) async throws -> JSONFrame {
        try await router.wait(forResponseTo: id, timeout: timeout)
    }

    /// Whether the app has said goodbye (the user quit it).
    var hasReceivedGoodbye: Bool { goodbyes.isSet }

    /// The notifications the server sent so far (`notifications/progress` among them), in order.
    var notifications: [JSONFrame] { router.notifications }

    /// Ends the connection, as a helper that exits does.
    func disconnect() {
        xpc_connection_cancel(connection)
    }
}

/// One JSON-RPC message the app sent, with its fields read on demand.
struct JSONFrame: Sendable {
    let data: Data

    var object: [String: Any] { (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:] }
}

enum FakeHelperError: Error {
    case connectionEnded
    case timedOut(Int)
}

extension HelperHello {
    static func fake(
        session: String?, project: String? = "/work/project", helperPID: Int = 5000, parentPID: Int = 4000,
        reconnect: Bool = false, profile: String? = nil, profileEnvironment: String? = nil
    ) -> HelperHello {
        HelperHello(claudeSessionID: session, claudeProjectDirectory: project, currentDirectory: project ?? "/",
                    parentProcessID: parentPID, helperProcessID: helperPID, isReconnect: reconnect,
                    profileFlag: profile, profileEnvironment: profileEnvironment)
    }
}

/// Hands each response to whoever waits for its id, so many calls can be in flight at once.
final class ResponseRouter: @unchecked Sendable {
    private let lock = NSLock()
    private var arrived: [Int: JSONFrame] = [:]
    private var waiting: [Int: CheckedContinuation<JSONFrame, Error>] = [:]
    private var isEnded = false
    private var notes: [JSONFrame] = []

    /// The notifications the server sent (frames with a method and no id), in order.
    var notifications: [JSONFrame] {
        lock.lock()
        defer { lock.unlock() }
        return notes
    }

    func deliver(_ frame: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else { return }
        if object["method"] != nil, object["id"] == nil {
            lock.lock()
            notes.append(JSONFrame(data: frame))
            lock.unlock()
            return
        }
        guard let id = object["id"] as? Int, object["method"] == nil else { return }
        lock.lock()
        let waiter = waiting.removeValue(forKey: id)
        if waiter == nil { arrived[id] = JSONFrame(data: frame) }
        lock.unlock()
        waiter?.resume(returning: JSONFrame(data: frame))
    }

    func endOfConnection() {
        lock.lock()
        isEnded = true
        let stranded = waiting
        waiting = [:]
        lock.unlock()
        for waiter in stranded.values { waiter.resume(throwing: FakeHelperError.connectionEnded) }
    }

    func wait(forResponseTo id: Int, timeout: Duration) async throws -> JSONFrame {
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.fail(id, with: FakeHelperError.timedOut(id))
        }
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let frame = arrived.removeValue(forKey: id) {
                lock.unlock()
                continuation.resume(returning: frame)
            } else if isEnded {
                lock.unlock()
                continuation.resume(throwing: FakeHelperError.connectionEnded)
            } else {
                waiting[id] = continuation
                lock.unlock()
            }
        }
    }

    private func fail(_ id: Int, with error: Error) {
        lock.lock()
        let waiter = waiting.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume(throwing: error)
    }
}

/// Set once when the app says goodbye.
final class GoodbyeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
