import Foundation
import Network
import Synchronization

/// Serves `harness/fixtures/pages` on 127.0.0.1 only, as plain files: enough for the ref-oracle fixtures. This suite
/// has its own test target, so it runs in its own process after WebKitEngineTests and never shares the SPI registry,
/// the network process or the main actor with suites that stub, kill or time things; that target's `FixtureServer`
/// is not reachable from here, hence this small one.
final class PageServer: Sendable {
    private let listener: NWListener
    let port: UInt16

    static let pagesDirectory: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("harness/fixtures/pages")

    func url(_ page: String) -> URL { URL(string: "http://127.0.0.1:\(port)/\(page)")! }

    static func start() async throws -> PageServer {
        var attempt = 0
        while true {
            do { return try await open() } catch where attempt < 4 { attempt += 1 }
        }
    }

    private static func open() async throws -> PageServer {
        let parameters = NWParameters.tcp
        // Bound to 127.0.0.1: `NWListener(using: .tcp)` alone would listen on every interface.
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let isFirst = resumed.withLock { already in defer { already = true }; return !already }
                guard isFirst else { return }
                switch state {
                case .ready: continuation.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error): continuation.resume(throwing: error)
                default: resumed.withLock { $0 = false }
                }
            }
            listener.newConnectionHandler = { connection in
                connection.start(queue: .global())
                Self.serve(connection)
            }
            listener.start(queue: .global())
        }
        return PageServer(listener: listener, port: port)
    }

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    func stop() { listener.cancel() }

    private static func serve(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
            let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let target = request.split(separator: " ", maxSplits: 2).dropFirst().first.map(String.init) ?? "/"
            let path = String(target.split(separator: "?").first ?? "/").removingPercentEncoding ?? "/"
            let name = path.split(separator: "/").last.map(String.init) ?? ""
            let file = pagesDirectory.appendingPathComponent(name)
            let body: Data
            let status: String
            if !name.isEmpty, !name.hasPrefix("."), let contents = try? Data(contentsOf: file) {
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
