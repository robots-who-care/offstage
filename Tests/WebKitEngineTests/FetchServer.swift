import Foundation
import Network
import Synchronization

/// A loopback HTTP server for the fetch tool's page tests (ofs-5uz.9). It reads whole requests (headers and a
/// `Content-Length` body), answers one per connection, and records what each request carried: its host, method, path, the
/// names of its cookies and which of them held the value the server gave out, a few headers, and its body's size. It
/// never echoes a cookie value.
///
/// Reached as `127.0.0.1` and as `localhost` on the same port, which are two origins and two cookie hosts.
///
/// Routes: `/page` (a page); `/login?name=<n>` (a page that sets the HttpOnly cookie `<n>` to the server's secret for it);
/// `/whoami` (JSON: the host, method, cookie names, the names whose value was the secret, the body's size and type, and
/// the `X-Fx-Test` header); `/redirect?to=<address>[&status=<3xx>]`; `/big?bytes=<n>` (text); `/binary` (bytes with a NUL);
/// `/token` (a JSON token field, an `X-Auth-Token` header and a `Set-Cookie`, all holding `tokenValue`); `/slow?ms=<n>`;
/// `/held?gate=<name>` (answered once the test calls `open(gate:)`, or after 30 s); `/bearer` (an API that wants
/// `Authorization: Bearer <bearerToken>`: 401 without it, and with it text that echoes the token and the `X-Fx-Client`
/// header, for the requests tool's header replay, ofs-5uz.35); and any page given to `start` by path (the requests tool's
/// fixtures, ofs-xqd.3).
final class FetchServer: Sendable {
    /// One request as the server saw it. Never a cookie value.
    struct Seen: Sendable, Equatable {
        var host: String
        var method: String
        var path: String
        var cookieNames: [String]
        /// The cookie names whose value was the secret the server gave out for that name.
        var validNames: [String]
        var contentType: String?
        var testHeader: String?
        var bodyLength: Int
        /// The query, as sent.
        var query: String = ""
        /// Every header, by lowercased name (repeated ones joined with "; "), cookies and credentials included: the tests
        /// that send them compare them, and nothing here is printed but by a test that fails.
        var headers: [String: String] = [:]
    }

    private let listener: NWListener
    private let log = Mutex<[Seen]>([])
    /// `/held` answers waiting for their gate, by gate name; a gate opened before its request came answers it at once.
    private let gates = Mutex<(waiting: [String: [@Sendable () -> Void]], open: Set<String>)>(([:], []))
    let port: UInt16
    /// The value each cookie name gets from `/login`, chosen at random per server.
    let secrets: [String: String]
    /// What `/token` answers in its body field, its header and its cookie.
    let tokenValue: String
    /// HTML pages by path, served with status 200.
    let pages: [String: String]
    /// The bearer token `/bearer` wants.
    let bearerToken: String

    var seen: [Seen] { log.withLock { $0 } }

    /// Answers every `/held` request for `gate`, and any that comes later.
    func open(gate: String) {
        let answers = gates.withLock { state in
            state.open.insert(gate)
            return state.waiting.removeValue(forKey: gate) ?? []
        }
        answers.forEach { $0() }
    }

    static func start(cookieNames: [String], pages: [String: String] = [:],
                      bearerToken: String = "fxbearer" + UUID().uuidString.replacingOccurrences(of: "-", with: "")) async throws -> FetchServer {
        var attempt = 0
        while true {
            do {
                return try await open(cookieNames: cookieNames, pages: pages, bearerToken: bearerToken)
            } catch where attempt < 4 {
                attempt += 1
            }
        }
    }

    private static func open(cookieNames: [String], pages: [String: String], bearerToken: String) async throws -> FetchServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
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
        let secrets = Dictionary(uniqueKeysWithValues: cookieNames.map { ($0, "fxsecret" + UUID().uuidString.replacingOccurrences(of: "-", with: "")) })
        return FetchServer(listener: listener, port: port, secrets: secrets,
                           tokenValue: "fxtoken" + UUID().uuidString.replacingOccurrences(of: "-", with: ""), pages: pages,
                           bearerToken: bearerToken)
    }

    private init(listener: NWListener, port: UInt16, secrets: [String: String], tokenValue: String, pages: [String: String],
                 bearerToken: String) {
        self.listener = listener
        self.port = port
        self.secrets = secrets
        self.tokenValue = tokenValue
        self.pages = pages
        self.bearerToken = bearerToken
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
    }

    func url(_ pathAndQuery: String, host: String = "127.0.0.1") -> URL {
        URL(string: "http://\(host):\(port)\(pathAndQuery)")!
    }

    func stop() { listener.cancel() }

    // MARK: Serving

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        receive(on: connection, buffer: Data())
    }

    /// Reads until the headers and the body they announce are in, then answers.
    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                let length = Self.headers(head)["content-length"].flatMap { Int($0) } ?? 0
                let bodyStart = end.upperBound
                if buffer.count - bodyStart >= length {
                    return self.answer(head: head, body: buffer[bodyStart..<(bodyStart + length)], on: connection)
                }
            }
            guard !isComplete, error == nil else { return connection.cancel() }
            self.receive(on: connection, buffer: buffer)
        }
    }

    private static func headers(_ head: String) -> [String: String] {
        var fields: [String: String] = [:]
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            fields[name] = fields[name].map { $0 + "; " + value } ?? value
        }
        return fields
    }

    private func answer(head: String, body: Data, on connection: NWConnection) {
        let requestLine = head.components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
        let method = requestLine.first.map(String.init) ?? "GET"
        let target = requestLine.count > 1 ? String(requestLine[1]) : "/"
        let components = URLComponents(string: target)
        let path = components?.path ?? "/"
        let query = Dictionary((components?.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        let fields = Self.headers(head)
        let cookies = (fields["cookie"] ?? "").split(separator: ";").compactMap { pair -> (String, String)? in
            let parts = pair.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        }
        let seen = Seen(host: fields["host"] ?? "", method: method, path: path, cookieNames: cookies.map(\.0).sorted(),
                        validNames: cookies.filter { secrets[$0.0] == $0.1 }.map(\.0).sorted(), contentType: fields["content-type"],
                        testHeader: fields["x-fx-test"], bodyLength: body.count, query: components?.percentEncodedQuery ?? "",
                        headers: fields)
        log.withLock { $0.append(seen) }
        let send: @Sendable (Data) -> Void = { (response: Data) in
            connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in connection.cancel() })
        }
        if path == "/slow" {
            let milliseconds = Int(query["ms"] ?? "") ?? 1_000
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(milliseconds)) {
                send(Self.response(200, type: "text/plain", body: Data("slow".utf8)))
            }
            return
        }
        if path == "/held" {
            let gate = query["gate"] ?? ""
            let answered = Mutex(false)
            let answer: @Sendable () -> Void = {
                guard answered.withLock({ done in defer { done = true }; return !done }) else { return }
                send(Self.response(200, type: "text/plain", body: Data("held".utf8)))
            }
            let isOpen = gates.withLock { state in
                if state.open.contains(gate) { return true }
                state.waiting[gate, default: []].append(answer)
                return false
            }
            if isOpen { answer() } else { DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(30), execute: answer) }
            return
        }
        send(response(path: path, query: query, seen: seen))
    }

    private func response(path: String, query: [String: String], seen: Seen) -> Data {
        if let page = pages[path] { return Self.response(200, type: "text/html; charset=utf-8", body: Data(page.utf8)) }
        switch path {
        case "/page":
            return Self.page("Fetch page")
        case "/login":
            let name = query["name"] ?? ""
            guard let secret = secrets[name] else { return Self.response(404, type: "text/plain", body: Data("no such cookie".utf8)) }
            return Self.page("Logged in", headers: [("Set-Cookie", "\(name)=\(secret); Path=/; HttpOnly; SameSite=Lax")])
        case "/whoami":
            let fields: [String: Any] = ["host": seen.host, "method": seen.method, "names": seen.cookieNames, "valid": seen.validNames,
                                         "bodyLength": seen.bodyLength, "contentType": seen.contentType ?? NSNull(),
                                         "test": seen.testHeader ?? NSNull()]
            let json = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data("{}".utf8)
            return Self.response(200, type: "application/json", body: json)
        case "/redirect":
            let status = Int(query["status"] ?? "") ?? 302
            return Self.response(status, type: "text/plain", body: Data(), headers: [("Location", query["to"] ?? "/page")])
        case "/big":
            let count = Int(query["bytes"] ?? "") ?? 100_000
            let line = Data("fx-big-body 0123456789 abcdefghijklmnopqrstuvwxyz\n".utf8)
            var body = Data(capacity: count)
            while body.count < count { body.append(line.prefix(count - body.count)) }
            return Self.response(200, type: "text/plain; charset=utf-8", body: body)
        case "/bearer":
            guard seen.headers["authorization"] == "Bearer \(bearerToken)" else {
                return Self.response(401, type: "text/plain", body: Data("fx-bearer: no token".utf8),
                                     headers: [("WWW-Authenticate", "Bearer realm=\"fx\"")])
            }
            // The echo puts the token where only the reply's own redaction can find it: no token name, no scheme word.
            let echo = "fx-bearer ok; seen credentials: \(bearerToken); client: \(seen.headers["x-fx-client"] ?? "none")"
            return Self.response(200, type: "text/plain; charset=utf-8", body: Data(echo.utf8))
        case "/binary":
            return Self.response(200, type: "application/octet-stream", body: Data([0x00, 0xFF, 0x10, 0x80, 0x41, 0x00, 0x42]))
        case "/token":
            let json = Data(#"{"access_token":"\#(tokenValue)","user":"fx-user"}"#.utf8)
            return Self.response(200, type: "application/json", body: json,
                                 headers: [("X-Auth-Token", tokenValue), ("Set-Cookie", "fx_set=\(tokenValue); Path=/; HttpOnly")])
        default:
            return Self.response(404, type: "text/plain", body: Data("not found".utf8))
        }
    }

    private static func page(_ title: String, headers: [(String, String)] = []) -> Data {
        response(200, type: "text/html; charset=utf-8",
                 body: Data("<!doctype html><meta charset=\"utf-8\"><title>\(title)</title><p>\(title)</p>".utf8), headers: headers)
    }

    private static func response(_ status: Int, type: String, body: Data, headers: [(String, String)] = []) -> Data {
        var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : status == 404 ? "Not Found" : "Status")\r\n"
        head += "Content-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n"
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        return Data((head + "\r\n").utf8) + body
    }
}
