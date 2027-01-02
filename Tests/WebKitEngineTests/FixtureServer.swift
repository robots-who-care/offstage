import Foundation
import Network
import Synchronization

/// Serves the repository's fixture pages (`harness/fixtures/pages`, or another folder such as the
/// reader fixtures in `harness/fixtures/reader`) on the loopback interface, with the `/fixture-config.js`
/// the pages expect. One origin per server; `startPair(serving:)` gives two on adjacent ports for
/// pages that put a cross-origin frame on `localhost:<port + 1>`.
///
/// Extra routes: `/delay/<ms>` answers after that long, and any request with `?serverDelayMs=<ms>` does too; `/see-other?to=` (303) and `/redirect?status=&to=` (301, 302, 303,
/// 307 or 308) redirect to `to`, never stored; `/hold` takes the request and never answers (a long poll); `/events`
/// answers with an event stream that stays open; `/auth/challenge?scheme=&realm=` answers 401 with a `WWW-Authenticate`
/// challenge of that scheme and an HTML body (`authBodyMarker`), whatever credentials come, and logs whether the request
/// carried an `Authorization` header (ofs-5uz.15). `hold(targetsContaining:)` makes any other request a test names behave
/// like `/hold`. Every request is logged with its method and `Content-Length`, when it arrived, when the server began
/// writing its answer and when the client gave it up by closing the connection first (`served`), so a test can
/// compare the settle signals' in-flight count with the server's own count of open requests.
final class FixtureServer: Sendable {
    private let listener: NWListener
    private let held = Mutex<[NWConnection]>([])
    private let heldTargets = Mutex<[String]>([])
    private let log = Mutex<[ServedRequest]>([])
    let port: UInt16
    private let stopped = Mutex(false)

    /// Whether the server's listener is still accepting: false once it was stopped or failed.
    var isListening: Bool { !stopped.withLock { $0 } && listener.state == .ready }

    /// One request as the server saw it: its path (no query) and full target, when it arrived, when the server began
    /// writing its answer, and when the client closed the connection before the answer (a page that left, or a load
    /// WebKit canceled). Both nil while it is open: still delayed, held, or a stream.
    struct ServedRequest: Sendable {
        let path: String
        let target: String
        let arrived: ContinuousClock.Instant
        /// Stamped just before the answer is written, so the client cannot have seen it end any earlier: a bound that
        /// compares an engine stamp with it holds however late the server's threads run (ofs-faf.40). It used to be
        /// stamped when the write completed, on a GCD thread that under full-suite load could run after the engine had
        /// already seen the answer.
        var answered: ContinuousClock.Instant?
        var abandoned: ContinuousClock.Instant?
        /// The answer is being sent: a close from here on is the client finishing, not giving up.
        var answering = false
        /// The request carried an `Authorization` header.
        var hadAuthorization = false
        /// The request line's method (`GET`, `POST`, ...).
        var method = "GET"
        /// The request's `Content-Length` header (nil: none): a body was sent, such as a form's.
        var contentLength: Int?
        /// When the server stopped holding it open, either way.
        var ended: ContinuousClock.Instant? { answered ?? abandoned }
    }

    /// Every request so far, oldest first.
    var served: [ServedRequest] { log.withLock { $0 } }

    /// `harness/fixtures/pages`, found from this file's location.
    static let pagesDirectory: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("harness/fixtures/pages")

    /// `harness/fixtures/reader`: the ARIA and misdirect fixtures, first written for the reader spike.
    static let readerFixtureDirectory: URL = pagesDirectory
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("harness/fixtures/reader")

    /// Where a pair's first port is picked: below the kernel's ephemeral range (`net.inet.ip.portrange.first`, 49152 on
    /// macOS), so no port the kernel hands out can take the pair's second port between its two binds. The kernel hands
    /// those out in sequence to listeners on port 0 and to the local end of every client connection, from every process
    /// on the Mac (WebKit's network process, URLSession, other test runs), and the fixture server closes each connection
    /// after one answer. A pair that started on a kernel port could lose first + 1 that way on every try under a full
    /// run and fail its test with `cannotConnectToHost` (-1004, ofs-4ys). A port another process holds in this range
    /// fails the bind, and the pair tries other ports.
    static let pairPorts: Range<UInt16> = 20_000..<45_000

    /// Two servers on adjacent ports (the second on the first's port + 1), as the reader fixture's
    /// cross-origin frame expects. The first port is random in `pairPorts`.
    static func startPair(serving directory: URL = pagesDirectory) async throws -> (FixtureServer, FixtureServer) {
        for _ in 0..<40 {
            let port = UInt16.random(in: pairPorts)
            guard let first = try? await open(port: port, serving: directory) else { continue }
            guard let second = try? await open(port: port + 1, serving: directory) else {
                first.stop()
                continue
            }
            return (first, second)
        }
        throw URLError(.cannotConnectToHost)
    }

    /// A server on `requested`, or on any free port. A free port is retried a few times, because a port the
    /// kernel hands out can still refuse to listen (EADDRINUSE) right after an earlier test's server on it.
    static func start(port requested: UInt16? = nil, serving directory: URL = pagesDirectory) async throws -> FixtureServer {
        if requested != nil { return try await open(port: requested, serving: directory) }
        var attempt = 0
        while true {
            do { return try await open(port: nil, serving: directory) } catch where attempt < 4 { attempt += 1 }
        }
    }

    /// How long a new listener may take to become ready before the start gives it up (and a free port or a pair tries
    /// again). Readiness takes milliseconds; the bound only keeps a listener that never gets there from hanging its test.
    private static let readyTimeout: DispatchTimeInterval = .seconds(10)

    private static func open(port requested: UInt16?, serving directory: URL) async throws -> FixtureServer {
        let parameters = NWParameters.loopbackOnly(port: requested.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        // No address reuse: the kernel refuses a bind on a port another socket holds, so two servers never share one.
        parameters.allowLocalEndpointReuse = false
        let listener = try NWListener(using: parameters)
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            let finish: @Sendable (Result<UInt16, any Error>) -> Void = { result in
                guard resumed.withLock({ already in defer { already = true }; return !already }) else { return }
                if case .failure = result { listener.cancel() }
                continuation.resume(with: result)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(listener.port?.rawValue ?? 0))
                case .failed(let error): finish(.failure(error))
                // A port in use can leave the listener waiting rather than failed.
                case .waiting(let error) where requested != nil: finish(.failure(error))
                default: break
                }
            }
            listener.newConnectionHandler = { _ in }
            listener.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + readyTimeout) { finish(.failure(URLError(.timedOut))) }
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .failed, .waiting: print("FIXTURE-SERVER port \(port) left ready: \(state)")
            default: break
            }
        }
        return FixtureServer(listener: listener, port: port, directory: directory)
    }

    private let directory: URL

    private init(listener: NWListener, port: UInt16, directory: URL) {
        self.listener = listener
        self.port = port
        self.directory = directory
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
    }

    func url(_ page: String) -> URL { URL(string: "http://127.0.0.1:\(port)/\(page)")! }

    /// From now on, takes every request whose target (path and query) contains `fragment` and never answers it, as
    /// `/hold` does: the request ends only when the client closes the connection, or at `stop()`. For a test that must not
    /// race the server's own answer (ofs-faf.35: a page's request that WebKit drops at the next commit).
    func hold(targetsContaining fragment: String) {
        heldTargets.withLock { $0.append(fragment) }
    }

    func stop() {
        stopped.withLock { $0 = true }
        listener.cancel()
        held.withLock { connections in
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global())
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else { return connection.cancel() }
            let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let path = String(target.split(separator: "?").first ?? "/")
            let headers = request.split(separator: "\r\n\r\n", maxSplits: 1).first.map { $0.split(separator: "\r\n") } ?? []
            let hadAuthorization = headers.contains { $0.lowercased().hasPrefix("authorization:") }
            let contentLength = headers.first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) }
            let index = self.log.withLock { log in
                var served = ServedRequest(path: path, target: target, arrived: .now)
                served.hadAuthorization = hadAuthorization
                served.method = request.split(separator: " ").first.map(String.init) ?? "GET"
                served.contentLength = contentLength
                log.append(served)
                return log.count - 1
            }
            self.watchForClose(connection, index: index)
            if path == "/hold" || self.heldTargets.withLock({ $0.contains { target.contains($0) } }) {
                self.held.withLock { $0.append(connection) }
                return
            }
            switch path {
            case "/events":
                self.held.withLock { $0.append(connection) }
                let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\n\r\ndata: hello\n\n"
                connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
                return
            default: break
            }
            let query = Self.query(of: target)
            var (status, type, body) = self.resource(at: path)
            // `/delay/<milliseconds>` answers after that long, for pages that await a fetch; `/api/delay?ms=&tag=` is
            // harness/fixtures/server.py's form, which the delayed-XHR fixture (xhr.html) calls.
            var delayMilliseconds = path.hasPrefix("/delay/") ? Int(path.dropFirst("/delay/".count)) ?? 0 : 0
            // `?serverDelayMs=<milliseconds>` on any request answers it that much later: a page load that stays provisional
            // (uncommitted) that long (nav-retry.html, ofs-5uz.4).
            if let late = query["serverDelayMs"].flatMap(Int.init), late > 0 { delayMilliseconds = late }
            if path == "/api/delay" {
                delayMilliseconds = Int(query["ms"] ?? "500") ?? 500
                let tag = query["tag"].map { "\"\($0)\"" } ?? "null"
                (status, type, body) = (200, "application/json", Data("{\"delayed_ms\": \(delayMilliseconds), \"tag\": \(tag)}".utf8))
            }
            var extraHeaders = ""
            // `?link=<value>` on any request adds a `Link: <value>` header (a preconnect hint, the local network fence's tests).
            if let link = query["link"], !link.contains("\r"), !link.contains("\n") { extraHeaders += "Link: \(link)\r\n" }
            if path == "/auth/challenge" {
                let scheme = query["scheme"] ?? "Basic"
                let realm = query["realm"] ?? "fx-realm"
                let challenge = switch scheme {
                case "Digest": #"Digest realm="\#(realm)", qop="auth", nonce="fx0nonce0123456789", opaque="fx0opaque""#
                case "NTLM", "Negotiate": scheme
                default: #"\#(scheme) realm="\#(realm)""#
                }
                extraHeaders = "WWW-Authenticate: \(challenge)\r\nCache-Control: no-store\r\n"
                (status, type, body) = (401, "text/html; charset=utf-8",
                                        Data("<!doctype html><title>fx 401</title><p id=body>\(Self.authBodyMarker) \(scheme)</p>".utf8))
            }
            // `/see-other?to=<path>` answers 303 See Other to `to`: a form posted there lands on a GET page (post, redirect,
            // get), as the hosting switch's POST check needs. `/redirect?status=<301|302|303|307|308>&to=<path>` answers
            // that redirect: 307 and 308 keep the method and body, so a form posted there is posted again to `to`. Never
            // stored (a 301 or 308 is otherwise cacheable), so every request reaches the server's log.
            if path == "/see-other" || path == "/redirect" {
                let code = path == "/see-other" ? 303 : Int(query["status"] ?? "") ?? 0
                if [301, 302, 303, 307, 308].contains(code) {
                    extraHeaders = "Location: \(query["to"] ?? "/")\r\nCache-Control: no-store\r\n"
                    (status, type, body) = (code, "text/plain", Data("redirect \(code)".utf8))
                } else {
                    (status, type, body) = (400, "text/plain", Data("unknown redirect status".utf8))
                }
            }
            let reason = switch status {
            case 301: "Moved Permanently"
            case 302: "Found"
            case 303: "See Other"
            case 307: "Temporary Redirect"
            case 308: "Permanent Redirect"
            case 400: "Bad Request"
            case 401: "Unauthorized"
            default: "OK"
            }
            let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(extraHeaders)Connection: close\r\n\r\n"
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(delayMilliseconds)) { [weak self] in
                // A client that gave the request up gets no answer. The answer is stamped before it is written (see
                // `ServedRequest.answered`).
                let gaveUp = self?.log.withLock { log -> Bool in
                    if log[index].abandoned != nil { return true }
                    log[index].answering = true
                    log[index].answered = .now
                    return false
                }
                if gaveUp != false { return connection.cancel() }
                connection.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
    }

    /// Stamps `abandoned` when the client closes the connection before the answer is sent: the end of the request
    /// as far as the client is concerned. A canceled connection after the answer changes nothing.
    private func watchForClose(_ connection: NWConnection, index: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if isComplete || error != nil {
                self.log.withLock { log in
                    if !log[index].answering, log[index].abandoned == nil { log[index].abandoned = .now }
                }
            } else {
                self.watchForClose(connection, index: index)
            }
        }
    }

    private static func query(of target: String) -> [String: String] {
        guard let components = URLComponents(string: target) else { return [:] }
        return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
    }

    /// The text of `/auth/challenge`'s 401 body.
    static let authBodyMarker = "fx-401-body"

    /// Pages made by a test, by name, served in place of files.
    static let inlinePages = Mutex<[String: String]>([:])

    private func resource(at path: String) -> (Int, String, Data) {
        if let html = Self.inlinePages.withLock({ $0[String(path.dropFirst())] }) {
            return (200, "text/html; charset=utf-8", Data(html.utf8))
        }
        if path.hasPrefix("/delay/") { return (200, "text/plain", Data("ok".utf8)) }
        if path == "/fixture-config.js" {
            // Two origins, as harness/fixtures/server.py lists them, the second on `localhost:<port + 1>`: the second server
            // of `startPair`, so `__fixture.otherOrigin()` names the pair's cross-origin side (targeting.html's frames).
            let origin = "http://127.0.0.1:\(port)"
            let other = port < UInt16.max ? "http://localhost:\(port + 1)" : origin
            return (200, "text/javascript",
                    Data("window.__fixtureConfig = {\"origins\": [\"\(origin)\", \"\(other)\"], \"self\": \"\(origin)\"};".utf8))
        }
        let name = String(path.dropFirst())
        guard !name.isEmpty, !name.contains("/"), !name.contains(".."),
              let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else {
            return (404, "text/plain", Data("not found".utf8))
        }
        return (200, name.hasSuffix(".js") ? "text/javascript" : "text/html; charset=utf-8", data)
    }
}

extension NWParameters {
    /// TCP bound to 127.0.0.1 only, so a test server never accepts a connection from the LAN.
    /// `NWListener(using: .tcp, on:)` alone listens on every interface (`*:port`), which a network scanner
    /// on the user's network can see during a run. Pages that use `localhost` still reach it: the resolver
    /// gives ::1 and 127.0.0.1, and a refused ::1 falls back at once (the Python fixture servers do the same).
    static func loopbackOnly(port: NWEndpoint.Port) -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
        return parameters
    }
}
