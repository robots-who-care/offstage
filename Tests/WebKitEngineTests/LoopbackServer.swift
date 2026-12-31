import Foundation
import Network
import Synchronization

/// A tiny HTTP server on the loopback interface for navigation tests: fixed routes, no
/// dependencies, and a route that accepts a request and never answers.
///
/// Routes: `/final` (200, title "Final"), `/second` (200, title "Second"), `/hop/<n>` (302 to
/// `/hop/<n-1>`, then `/final`), `/missing` (404 with a body), `/images` (a page whose image never
/// loads), `/hang` (never answers), `/spa` (a page that can `pushState` between entries), `/empty`
/// (204 No Content), `/select` (a select and a box that count mousedowns), `/file` (an octet-stream attachment), `/inline-file` (an octet-stream
/// body with no disposition, a type WebKit cannot show), `/set-persistent-cookie/<name>` (a page that sets
/// `<name>=1` for 30 days), `/cookie-page` (a page that sets nothing) and `/set-cookie/<name>` (a tiny response that sets
/// `<name>=1` for 30 days, for a page's `fetch`).
final class LoopbackServer: Sendable {
    private let listener: NWListener
    private let held = Mutex<[NWConnection]>([])
    let port: UInt16

    static func start() async throws -> LoopbackServer {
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
        return LoopbackServer(listener: listener, port: port)
    }

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    func stop() {
        listener.cancel()
        held.withLock { connections in
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    // MARK: Serving

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else { return connection.cancel() }
            let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            guard let response = self.response(for: path) else {
                self.held.withLock { $0.append(connection) }
                return
            }
            connection.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    /// The raw response for a path, or nil to leave the connection hanging.
    private func response(for path: String) -> String? {
        switch path {
        case "/final": page(200, title: "Final", body: "<p>final page</p>")
        case "/second": page(200, title: "Second", body: "<p>second page</p>")
        case "/missing": page(404, title: "Gone", body: "<p>no such page</p>")
        case "/images": page(200, title: "Images", body: "<p>text</p><img src=\"/hang\">")
        case "/hang": nil
        case "/opener": openerPage()
        case "/popup": page(200, title: "Popup", body: "<script>opener.postMessage('oauth-done', '*'); close();</script>")
        case "/popup-stay": page(200, title: "Popup stays", body: "<p>open</p>")
        case "/select": selectPage()
        case "/spa": page(200, title: "Spa", body: "<p>single page</p>")
        case "/empty": "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
        case "/file": download(disposition: "attachment; filename=\"report.bin\"")
        case "/inline-file": download(disposition: nil)
        // Downloads (ofs-xqd.7): a link with a `download` attribute to a plain text body, and an attachment with no length.
        case "/download-link": page(200, title: "Download link", body: "<a id=\"dl\" href=\"/text-file\" download=\"renamed.txt\">get</a>")
        case "/text-file": "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"
        case "/stream-file":
            "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"stream.bin\"\r\nConnection: close\r\n\r\n"
                + String(repeating: "x", count: 8_192)
        case "/cookie-page": page(200, title: "Cookies", body: "<p>cookies</p>")
        // A redirect to Offstage's own link scheme, which no page may hand to another app (ExternalSchemeTests).
        case "/redirect-to-link": redirect(to: "offstage://resume")
        default:
            if path.hasPrefix("/hop/"), let remaining = Int(path.dropFirst(5)) {
                redirect(to: remaining <= 1 ? "/final" : "/hop/\(remaining - 1)")
            } else if path.hasPrefix("/set-persistent-cookie/") {
                persistentCookiePage(name: String(path.dropFirst("/set-persistent-cookie/".count)))
            } else if path.hasPrefix("/set-cookie/") {
                setCookieResponse(name: String(path.dropFirst("/set-cookie/".count)))
            } else {
                page(404, title: "Unknown", body: "")
            }
        }
    }

    private func page(_ status: Int, title: String, body: String) -> String {
        let html = "<!doctype html><html><head><title>\(title)</title></head><body>\(body)</body></html>"
        return "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status))\r\n"
            + "Content-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
    }

    /// A page that records a message from a popup in its title, as an OAuth opener would.
    private func openerPage() -> String {
        page(200, title: "Opener", body: "<script>addEventListener('message', e => { document.title = 'got:' + e.data; });</script>")
    }

    /// A select and a plain box, both counting the mousedown events that reach the page.
    private func selectPage() -> String {
        page(200, title: "Select", body: """
            <select id="menu" aria-label="FxMenu"><option>Alpha</option><option>Beta</option></select>
            <div id="box" role="button" tabindex="0" aria-label="FxBox" style="width:100px;height:40px;background:#ccc">box</div>
            <script>
            // The count lives in the DOM: the agent's scripts run in another world and cannot see page globals.
            for (const id of ['menu', 'box']) {
              const element = document.getElementById(id);
              element.dataset.downs = '0';
              element.addEventListener('mousedown', () => { element.dataset.downs = String(Number(element.dataset.downs) + 1); }, true);
            }
            </script>
            """)
    }

    private func download(disposition: String?) -> String {
        let header = disposition.map { "Content-Disposition: \($0)\r\n" } ?? ""
        return "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\n\(header)Content-Length: 4\r\nConnection: close\r\n\r\nDATA"
    }

    private func persistentCookiePage(name: String) -> String {
        let html = "<!doctype html><html><head><title>Cookie</title></head><body><p>set</p></body></html>"
        return "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"
            + "Set-Cookie: \(name)=1; Path=/; Max-Age=2592000; SameSite=Lax\r\n"
            + "Content-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
    }

    private func setCookieResponse(name: String) -> String {
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\n"
            + "Set-Cookie: \(name)=1; Path=/; Max-Age=2592000; SameSite=Lax\r\n"
            + "Content-Length: 2\r\nConnection: close\r\n\r\nok"
    }

    private func redirect(to location: String) -> String {
        "HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    }
}
