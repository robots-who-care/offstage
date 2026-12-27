import Foundation
import Network
import Synchronization

/// Serves `harness/fixtures/pages` as plain files on two loopback origins, `http://127.0.0.1:<port>` and
/// `http://localhost:<port + 1>`, for `clipboard.html` and its cross-origin child. Both listeners are bound to
/// 127.0.0.1 only. This target runs in its own process, so `WebKitEngineTests`' `FixtureServer` is not reachable here.
final class ClipboardServer: Sendable {
    private let listeners: [NWListener]
    let port: UInt16

    static let pagesDirectory: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("harness/fixtures/pages")

    func url(_ page: String) -> URL { URL(string: "http://127.0.0.1:\(port)/\(page)")! }

    /// Two listeners on adjacent ports; retried on a few port pairs.
    static func start() async throws -> ClipboardServer {
        for _ in 0..<20 {
            guard let first = try? await listen(on: nil) else { continue }
            guard let port = first.port?.rawValue, port < UInt16.max, let second = try? await listen(on: port + 1) else {
                first.cancel()
                continue
            }
            return ClipboardServer(listeners: [first, second], port: port)
        }
        throw URLError(.cannotConnectToHost)
    }

    private init(listeners: [NWListener], port: UInt16) {
        self.listeners = listeners
        self.port = port
    }

    func stop() { listeners.forEach { $0.cancel() } }

    private static func listen(on requested: UInt16?) async throws -> NWListener {
        let parameters = NWParameters.tcp
        let port = requested.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        let listener = try NWListener(using: parameters)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let isFirst = resumed.withLock { already in defer { already = true }; return !already }
                guard isFirst else { return }
                switch state {
                case .ready: continuation.resume()
                case .failed(let error): listener.cancel(); continuation.resume(throwing: error)
                case .waiting(let error): listener.cancel(); continuation.resume(throwing: error)
                default: resumed.withLock { $0 = false }
                }
            }
            listener.newConnectionHandler = { connection in
                connection.start(queue: .global())
                serve(connection)
            }
            listener.start(queue: .global())
        }
        return listener
    }

    private static func serve(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let target = request.split(separator: " ", maxSplits: 2).dropFirst().first.map(String.init) ?? "/"
            let path = String(target.split(separator: "?").first ?? "/").removingPercentEncoding ?? "/"
            let name = path.split(separator: "/").last.map(String.init) ?? ""
            let body: Data
            let status: String
            if !name.isEmpty, !name.hasPrefix("."), !name.contains(".."),
               let contents = try? Data(contentsOf: pagesDirectory.appendingPathComponent(name)) {
                body = contents
                status = "200 OK"
            } else {
                body = Data("not found".utf8)
                status = "404 Not Found"
            }
            let type = name.hasSuffix(".js") ? "text/javascript" : name.hasSuffix(".html") ? "text/html; charset=utf-8" : "text/plain"
            var answer = Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
            answer.append(body)
            connection.send(content: answer, completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
