import Foundation
import Network
import Synchronization

/// A loopback HTTP server that records the `Cookie` header of every request and echoes it into the page, for the idle tier 2
/// tests (ofs-3jg.8): a cookie a restore's load sent reached the server, not only the page's jar. Every response is
/// `Cache-Control: no-store`, so a restore or a history move loads from the server, never from a cache.
///
/// Routes: `/page/<n>` (title `Page <n>`, the request's cookies in `#cookies`, a text field `#field` and a button `#confirm`
/// that asks `confirm('tier2-confirm')`), and `/set-session-cookie/<name>` (title `Set`, sets `<name>=1` with no expiry: a
/// session-only cookie, gone when the store's network process ends), and `/set-persistent-cookie/<name>` (the same with a
/// day's `Max-Age`: kept on disk, for idle tier 3, ofs-3jg.10). For the crash recovery tests (ofs-3jg.13): `/hold` gets no
/// answer until the server stops (a load that never commits), and `/loading-page/<n>` is `/page/<n>` with an image from
/// `/hold` (a page that commits and keeps loading).
final class CookieEchoServer: Sendable {
    struct Request: Sendable, Equatable {
        var path: String
        var cookie: String?
    }

    private let listener: NWListener
    private let log = Mutex<[Request]>([])
    /// The connections `/hold` keeps open, canceled by `stop`.
    private let held = Mutex<[NWConnection]>([])
    let port: UInt16

    static func start() async throws -> CookieEchoServer {
        let listener = try NWListener(using: .loopbackOnly(port: .any))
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
            listener.newConnectionHandler = { _ in }
            listener.start(queue: .global())
        }
        return CookieEchoServer(listener: listener, port: port)
    }

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    /// Every request so far, in order.
    var requests: [Request] { log.withLock { $0 } }

    func clearRequests() {
        log.withLock { $0.removeAll() }
    }

    func stop() {
        listener.cancel()
        for connection in held.withLock({ held in defer { held.removeAll() }; return held }) { connection.cancel() }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else { return connection.cancel() }
            let lines = request.components(separatedBy: "\r\n")
            let path = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let cookie = lines.first { $0.lowercased().hasPrefix("cookie:") }
                .map { String($0.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespaces) }
            if path != "/favicon.ico" { self.log.withLock { $0.append(Request(path: path, cookie: cookie)) } }
            if path == "/hold" { return self.held.withLock { $0.append(connection) } }
            let response = Self.response(for: path, cookie: cookie)
            connection.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private static func response(for path: String, cookie: String?) -> String {
        if path.hasPrefix("/loading-page/") {
            let number = String(path.dropFirst("/loading-page/".count)).filter(\.isNumber)
            return page(title: "Page \(number)", body: "<p>loading</p><img src=\"/hold\" alt=\"\">")
        }
        if path.hasPrefix("/page/") {
            let number = String(path.dropFirst("/page/".count)).filter(\.isNumber)
            let cookies = escaped(cookie ?? "none")
            return page(title: "Page \(number)", body: """
                <p id="cookies">\(cookies)</p>
                <label>Field <input id="field" type="text" name="field"></label>
                <button id="confirm" onclick="document.body.dataset.answer = String(confirm('tier2-confirm'))">Confirm</button>
                """)
        }
        if path.hasPrefix("/set-session-cookie/") {
            let name = String(path.dropFirst("/set-session-cookie/".count)).filter { $0.isLetter || $0.isNumber }
            return page(title: "Set", body: "<p>set</p>", headers: "Set-Cookie: \(name)=1; Path=/; SameSite=Lax\r\n")
        }
        if path.hasPrefix("/set-persistent-cookie/") {
            // A cookie kept for a day: on disk once the network process writes its jar (idle tier 3, ofs-3jg.10).
            let name = String(path.dropFirst("/set-persistent-cookie/".count)).filter { $0.isLetter || $0.isNumber }
            return page(title: "Set", body: "<p>set</p>", headers: "Set-Cookie: \(name)=1; Path=/; Max-Age=86400; SameSite=Lax\r\n")
        }
        return "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
    }

    private static func page(title: String, body: String, headers: String = "") -> String {
        let html = "<!doctype html><html><head><title>\(title)</title></head><body>\(body)</body></html>"
        return "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nCache-Control: no-store\r\n\(headers)"
            + "Content-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
