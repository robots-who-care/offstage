import Foundation
import OffstageEngine
import Testing

/// The fetch tool's rules at the seam (ofs-5uz.9, `FetchRules`): what a request may be, which origin it shares with a page,
/// which of a store's cookies go with it, and how a response's credential headers are shown.
@Suite("Fetch rules")
struct FetchRulesTests {
    private static func url(_ text: String) -> URL { URL(string: text)! }

    private static func refusal(_ request: FetchRequest) -> String? {
        do throws(EngineError) {
            try FetchRules.check(request)
            return nil
        } catch {
            guard case .invalidRequest(let message) = error else { return "\(error)" }
            return message
        }
    }

    @Test("http and https addresses with a host pass; other schemes, no host and a user name or password are refused")
    func addresses() {
        for good in ["https://a.test/api", "http://127.0.0.1:8080/x?y=1", "HTTPS://A.TEST", "http://[::1]:9/"] {
            #expect(Self.refusal(FetchRequest(url: Self.url(good))) == nil, "\(good)")
        }
        let cases: [(String, String)] = [
            ("file:///etc/hosts", "only http and https addresses can be fetched, not file:"),
            ("data:text/plain,hello", "only http and https addresses can be fetched, not data:"),
            ("javascript:alert(1)", "only http and https addresses can be fetched, not javascript:"),
            ("ftp://a.test/file", "only http and https addresses can be fetched, not ftp:"),
            ("blob:https://a.test/1", "only http and https addresses can be fetched, not blob:"),
            ("about:blank", "only http and https addresses can be fetched, not about:"),
            ("https:///nohost", "\"https:///nohost\" has no host name"),
            ("https://user:pw@a.test/", "an address with a user name or password is refused: the login comes from the session's cookies"),
            ("https://user@a.test/", "an address with a user name or password is refused: the login comes from the session's cookies"),
        ]
        for (address, message) in cases {
            #expect(Self.refusal(FetchRequest(url: Self.url(address))) == message, "\(address)")
        }
    }

    @Test("the methods; a body only on methods that take one, within its limit")
    func methodsAndBodies() {
        let url = Self.url("https://a.test/api")
        for method in FetchRules.methods { #expect(Self.refusal(FetchRequest(method: method, url: url)) == nil, "\(method)") }
        #expect(Self.refusal(FetchRequest(method: "TRACE", url: url))
            == "method must be GET, HEAD, POST, PUT, PATCH, DELETE or OPTIONS, not \"TRACE\"")
        #expect(Self.refusal(FetchRequest(method: "get", url: url))?.hasPrefix("method must be") == true, "methods are in capitals")
        #expect(Self.refusal(FetchRequest(method: "GET", url: url, body: Data("x".utf8)))
            == "a GET request has no body; use POST, PUT or PATCH to send one")
        #expect(Self.refusal(FetchRequest(method: "HEAD", url: url, body: Data())) == "a HEAD request has no body; use POST, PUT or PATCH to send one")
        #expect(Self.refusal(FetchRequest(method: "POST", url: url, body: Data("x".utf8))) == nil)
        let big = Data(count: FetchRules.maximumRequestBodyBytes + 1)
        #expect(Self.refusal(FetchRequest(method: "POST", url: url, body: big))
            == "the body is \(big.count) bytes, over the \(FetchRules.maximumRequestBodyBytes)-byte limit")
        #expect(Self.refusal(FetchRequest(url: url, maximumBodyBytes: 0)) == "the body limit must be at least one byte")
    }

    @Test("the login comes from the session: cookie and credential headers are refused, and so are the browser's own")
    func headers() {
        let url = Self.url("https://a.test/api")
        func refused(_ name: String, _ value: String = "v") -> String? {
            Self.refusal(FetchRequest(url: url, headers: [FetchHeader(name: name, value: value)]))
        }
        for name in ["Cookie", "cookie", "COOKIE2", "Authorization", "Proxy-Authorization", "Set-Cookie"] {
            #expect(refused(name, "sid=fx-secret-value") == "the \(name) header is refused: the login comes from the session's cookies, never from the agent",
                    "\(name)")
            #expect(refused(name, "sid=fx-secret-value")?.contains("fx-secret-value") == false, "the value is never quoted")
        }
        for name in ["Host", "Content-Length", "Origin", "Referer", "Connection", "Transfer-Encoding", "Sec-Fetch-Site", "Proxy-Connection"] {
            #expect(refused(name) == "the \(name) header is set by the browser, not by the request", "\(name)")
        }
        for name in ["Accept", "Content-Type", "X-CSRF-Token", "X-Requested-With", "If-None-Match", "User-Agent"] {
            #expect(refused(name) == nil, "\(name)")
        }
        #expect(refused("Bad Name") == "\"Bad Name\" is not a header name: use letters, digits and - only")
        #expect(refused("") == "\"\" is not a header name: use letters, digits and - only")
        #expect(refused("X-A", "one\r\nX-B: two") == "the X-A header's value must be one line")
        let many = (0...FetchRules.maximumRequestHeaders).map { FetchHeader(name: "X-\($0)", value: "1") }
        #expect(Self.refusal(FetchRequest(url: url, headers: many)) == "at most \(FetchRules.maximumRequestHeaders) headers, not \(many.count)")
        let long = [FetchHeader(name: "X-Long", value: String(repeating: "a", count: FetchRules.maximumRequestHeaderBytes))]
        #expect(Self.refusal(FetchRequest(url: url, headers: long))?.hasPrefix("the headers are") == true)
    }

    @Test("one origin is scheme, host and port, default ports filled in; one host is the host alone; a redirect that carries a replayed Authorization header stays on one origin")
    func origins() {
        #expect(FetchRules.isSameOrigin(Self.url("https://a.test/x"), Self.url("https://A.TEST:443/y?z")))
        #expect(FetchRules.isSameOrigin(Self.url("http://127.0.0.1:80/"), Self.url("http://127.0.0.1/api")))
        #expect(!FetchRules.isSameOrigin(Self.url("http://a.test/"), Self.url("https://a.test/")))
        #expect(!FetchRules.isSameOrigin(Self.url("http://127.0.0.1:1/"), Self.url("http://127.0.0.1:2/")))
        #expect(!FetchRules.isSameOrigin(Self.url("http://127.0.0.1:1/"), Self.url("http://localhost:1/")))
        #expect(!FetchRules.isSameOrigin(Self.url("about:blank"), Self.url("about:blank")))
        #expect(FetchRules.isSameHost(Self.url("http://a.test/"), Self.url("https://A.test:8443/next")))
        #expect(!FetchRules.isSameHost(Self.url("https://a.test/"), Self.url("https://www.a.test/")))
        #expect(!FetchRules.isSameHost(Self.url("https://a.test/"), Self.url("ftp://a.test/")))

        // The copied-cookie route's redirects: on one host; with a replayed Authorization header, on one origin only, so an
        // https request's token never follows a redirect to http on its host, nor to another port.
        func stop(_ from: String, _ to: String?, authorization: Bool) -> FetchStoppedRedirect.Reason? {
            FetchRules.redirectStop(from: Self.url(from), to: to.map(Self.url), carryingAuthorization: authorization)
        }
        #expect(stop("https://a.test/api", "http://a.test/api", authorization: true) == .anotherOrigin)
        #expect(stop("https://a.test/api", "http://a.test/api", authorization: false) == nil)
        #expect(stop("https://a.test/api", "https://a.test:8443/api", authorization: true) == .anotherOrigin)
        #expect(stop("http://a.test/api", "https://a.test/api", authorization: true) == .anotherOrigin)
        #expect(stop("https://a.test/api", "https://A.TEST:443/next?page=2", authorization: true) == nil)
        #expect(stop("http://127.0.0.1:8080/a", "http://127.0.0.1:8080/b", authorization: true) == nil)
        #expect(stop("https://a.test/api", "https://b.test/api", authorization: true) == .anotherHost)
        #expect(stop("https://a.test/api", "https://b.test/api", authorization: false) == .anotherHost)
        #expect(stop("https://a.test/api", "ftp://a.test/api", authorization: false) == .anotherHost)
        #expect(stop("https://a.test/api", nil, authorization: false) == .anotherHost)
    }

    private static func cookie(_ name: String, domain: String, path: String = "/", secure: Bool = false,
                               expires: Date? = nil) -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [.name: name, .value: "fx-value-\(name)", .domain: domain, .path: path]
        if secure { properties[.secure] = "TRUE" }
        if let expires { properties[.expires] = expires }
        return HTTPCookie(properties: properties)!
    }

    @Test("the cookies a browser would send: domain, path, secure and expiry; an IP address only exactly")
    func cookieFilter() {
        let now = Date()
        let all = [
            Self.cookie("host", domain: "a.test"),
            Self.cookie("domain", domain: ".a.test"),
            Self.cookie("sub", domain: "www.a.test"),
            Self.cookie("other", domain: "b.test"),
            Self.cookie("suffix", domain: "xa.test"),
            Self.cookie("api", domain: "a.test", path: "/api"),
            Self.cookie("apix", domain: "a.test", path: "/apix"),
            Self.cookie("secure", domain: "a.test", secure: true),
            Self.cookie("expired", domain: "a.test", expires: now.addingTimeInterval(-60)),
            Self.cookie("later", domain: "a.test", expires: now.addingTimeInterval(3600)),
            Self.cookie("ip", domain: "127.0.0.1"),
            Self.cookie("ipdomain", domain: ".0.0.1"),
            Self.cookie("localhost", domain: "localhost"),
        ]
        func names(_ address: String) -> [String] {
            FetchRules.cookies(all, for: Self.url(address), now: now).map(\.name).sorted()
        }
        #expect(names("http://a.test/api/me") == ["api", "domain", "host", "later"])
        #expect(names("https://a.test/api") == ["api", "domain", "host", "later", "secure"])
        #expect(names("https://a.test/apix/1") == ["apix", "domain", "host", "later", "secure"])
        #expect(names("http://www.a.test/") == ["domain", "sub"])
        #expect(names("http://b.test/") == ["other"])
        #expect(names("http://127.0.0.1:18461/api/whoami") == ["ip"], "an IP address matches exactly, never by suffix")
        #expect(names("http://localhost:18462/") == ["localhost"])
        #expect(names("http://c.test/") == [])
        let anyPath = FetchRules.cookies(all, for: Self.url("http://a.test/other"), now: now, anyPath: true).map(\.name).sorted()
        #expect(anyPath == ["api", "apix", "domain", "host", "later"], "any path: host, scheme and expiry still apply")
    }

    @Test("credential response headers are hidden; Set-Cookie keeps names and attributes; challenges and the rest stay")
    func shownHeaders() throws {
        let from = Self.url("https://a.test/api/login")
        let raw = [
            FetchHeader(name: "content-type", value: "application/json"),
            FetchHeader(name: "set-cookie", value: "sid=fx-secret-sid; Path=/; HttpOnly; SameSite=Lax"),
            FetchHeader(name: "Set-Cookie", value: "a=fx-secret-a; Path=/; Domain=a.test; Secure, b=fx-secret-b; Path=/api"),
            FetchHeader(name: "x-csrf-token", value: "fx-secret-csrf"),
            FetchHeader(name: "X-Session-Id", value: "fx-secret-session"),
            FetchHeader(name: "x-goog-auth-token", value: "fx-secret-goog"),
            FetchHeader(name: "authorization", value: "Bearer fx-secret-bearer"),
            FetchHeader(name: "www-authenticate", value: "Basic realm=\"fixture\""),
            FetchHeader(name: "x-request-id", value: "req-1"),
        ]
        let shown = FetchRules.shownHeaders(raw, from: from)
        let text = shown.map { "\($0.name): \($0.value)" }.joined(separator: "\n")
        #expect(!text.contains("fx-secret"), "\(text)")
        #expect(shown[0].value == "application/json")
        #expect(shown[1].value == "sid=[redacted]; Path=/; HttpOnly; SameSite=Lax", "\(shown[1].value)")
        #expect(shown[2].value == "a=[redacted]; Domain=a.test; Path=/; Secure, b=[redacted]; Path=/api", "\(shown[2].value)")
        for index in 3...6 { #expect(shown[index].value == "[redacted]", "\(shown[index])") }
        #expect(shown[7].value == "Basic realm=\"fixture\"")
        #expect(shown[8].value == "req-1")
        // Hiding again changes nothing: the tool repeats it over the engine's answer.
        #expect(FetchRules.shownHeaders(shown, from: from) == shown)
        #expect(FetchRules.shownHeaders([FetchHeader(name: "set-cookie", value: "garbage")], from: nil)
            == [FetchHeader(name: "set-cookie", value: "[redacted]")])
    }
}
