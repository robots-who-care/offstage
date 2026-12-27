import Foundation
import Network
import Synchronization

/// A WebSocket server on 127.0.0.1 (Network framework's own WebSocket protocol, loopback only): it accepts
/// every connection, answers each message with the same text, and keeps the connection open until `stop`.
/// For the settle tests: a page with an open WebSocket must still settle.
final class WebSocketServer: Sendable {
    private let listener: NWListener
    private let connections = Mutex<[NWConnection]>([])
    let port: UInt16

    /// Connections accepted so far.
    var acceptedCount: Int { connections.withLock { $0.count } }

    static func start() async throws -> WebSocketServer {
        let parameters = NWParameters.loopbackOnly(port: .any)
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        let listener = try NWListener(using: parameters)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let isFirst = resumed.withLock { already in defer { already = true }; return !already }
                guard isFirst else { return }
                switch state {
                case .ready: continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): listener.cancel(); continuation.resume(throwing: error)
                default: resumed.withLock { $0 = false }
                }
            }
            listener.newConnectionHandler = { _ in }
            listener.start(queue: .global())
        }
        return WebSocketServer(listener: listener, port: port)
    }

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    }

    var url: String { "ws://127.0.0.1:\(port)/socket" }

    func stop() {
        listener.cancel()
        connections.withLock { all in
            all.forEach { $0.cancel() }
            all.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        connections.withLock { $0.append(connection) }
        connection.start(queue: .global())
        echo(on: connection)
    }

    private func echo(on connection: NWConnection) {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard error == nil, let data else { return }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
            let reply = NWConnection.ContentContext(identifier: "echo", metadata: [metadata])
            connection.send(content: data, contentContext: reply, isComplete: true, completion: .contentProcessed { _ in })
            _ = context
            self?.echo(on: connection)
        }
    }
}
