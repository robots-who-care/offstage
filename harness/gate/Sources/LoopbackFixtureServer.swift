import Foundation
import Network

/// Serves the fixture page on the loopback interface, for the product cells (`--product`, inside the app): the product
/// loads pages only by URL (`BrowserEngine.navigate`), where the gate's own web views take the HTML directly. It listens
/// on 127.0.0.1 only, on a port the kernel picks, in the process that runs the cells, for the length of one run, and
/// answers `/input.html` with the fixture and every other path (the favicon) with 404. Nothing else is reachable.
final class LoopbackFixtureServer: @unchecked Sendable {
    private let listener: NWListener
    private let page: Data
    private let lock = NSLock()
    private var paths: [String] = []
    /// The port the kernel picked; set once the listener is ready.
    private(set) var port: UInt16 = 0

    var url: URL { URL(string: "http://127.0.0.1:\(port)/input.html")! }

    /// Paths requested so far, oldest first.
    var served: [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }

    /// Starts a server for `html`, or throws when no loopback port would listen.
    static func start(html: String) async throws -> LoopbackFixtureServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let server = LoopbackFixtureServer(listener: listener, page: Data(html.utf8))
        let port: UInt16? = await withCheckedContinuation { continuation in
            var resumed = false
            let resume: (UInt16?) -> Void = { value in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: value)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: resume(listener.port?.rawValue)
                case .failed, .cancelled: resume(nil)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak server] connection in server?.serve(connection) }
            listener.start(queue: .main)
        }
        guard let port, port > 0 else {
            listener.cancel()
            throw GateUsageError(description: "the loopback fixture server did not start")
        }
        server.port = port
        return server
    }

    private init(listener: NWListener, page: Data) {
        self.listener = listener
        self.page = page
    }

    func stop() {
        listener.cancel()
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else { return connection.cancel() }
            let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let path = String(target.split(separator: "?").first ?? "/")
            self.lock.lock()
            self.paths.append(path)
            self.lock.unlock()
            let found = path == "/input.html"
            let body = found ? self.page : Data("not found".utf8)
            let head = "HTTP/1.1 \(found ? "200 OK" : "404 Not Found")\r\nContent-Type: \(found ? "text/html; charset=utf-8" : "text/plain")\r\n"
                + "Content-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}
