import Foundation

/// One request or response header, as sent or received. Several with one name stay separate.
public struct FetchHeader: Sendable, Equatable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// One HTTP request through a session's login (the fetch tool, ofs-5uz.9; docs/architecture.md, "The fetch tool"). The
/// login is the session's cookies, which the engine attaches itself: a request never carries a cookie or a credential
/// header of its own (`FetchRules.check`), except the `Authorization` header a page's own GET carried, which the requests
/// tool's re-fetch sends again (`replayedAuthorization`). Its descriptions never print that value.
public struct FetchRequest: Sendable, Equatable, CustomReflectable {
    /// In capitals: one of `FetchRules.methods`.
    public var method: String
    /// An absolute http or https address with a host and no user name or password.
    public var url: URL
    public var headers: [FetchHeader]
    /// The body, for methods other than GET and HEAD; nil sends none.
    public var body: Data?
    /// The most body bytes the response keeps; past it the body is cut there (`FetchResponse.isBodyCut`).
    public var maximumBodyBytes: Int
    /// The `Authorization` header the page's own request carried, sent again by the requests tool's GET re-fetch
    /// (ofs-5uz.35). Never from an agent: the fetch tool refuses the header in `headers`, and only a GET may carry this.
    /// Memory only: never logged, and the descriptions of a request show it as redacted.
    public var replayedAuthorization: String?

    public init(method: String = "GET", url: URL, headers: [FetchHeader] = [], body: Data? = nil,
                maximumBodyBytes: Int = FetchRules.maximumBodyBytes, replayedAuthorization: String? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.maximumBodyBytes = maximumBodyBytes
        self.replayedAuthorization = replayedAuthorization
    }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "method": method, "url": url, "headers": headers, "body": body as Any, "maximumBodyBytes": maximumBodyBytes,
            "replayedAuthorization": replayedAuthorization.map { _ in RequestHeaders.hiddenValue } as Any,
        ], displayStyle: .struct)
    }
}

/// How a fetch reached its server.
public enum FetchRoute: String, Sendable, Equatable {
    /// From the tab's page, in a script world of Offstage's own that the page cannot see: the target has the page's origin,
    /// so the browser attaches the page's cookies (HttpOnly ones included) and Offstage never handles a value.
    case page
    /// On a connection of its own (an ephemeral `URLSession`), with copies of the session's cookies for the target's
    /// address: the target is another origin than the tab's page (or the tab has none), whose login a page cannot carry.
    case copiedCookies = "copied-cookies"
}

/// A redirect the copied-cookie route did not follow (`FetchRules.redirectStop`): one to another host, so the session's
/// cookies for the target never go to a host they were not copied for; or, while the request carries a replayed
/// Authorization header, one to another origin on the host, so that header goes only to the origin the page sent it to.
public struct FetchStoppedRedirect: Sendable, Equatable {
    /// Why a redirect was not followed.
    public enum Reason: String, Sendable, Equatable {
        /// It leads to another host (or out of http and https).
        case anotherHost = "another-host"
        /// It stays on the host but changes the scheme or the port (https to http, another port's service), and the request
        /// carries a replayed Authorization header (`FetchRequest.replayedAuthorization`).
        case anotherOrigin = "another-origin"
    }

    /// Where the server pointed. Chosen by the server: untrusted.
    public var location: URL?
    public var reason: Reason

    public init(location: URL?, reason: Reason = .anotherHost) {
        self.location = location
        self.reason = reason
    }
}

/// What a fetch got back. Header values that carry credentials are already replaced (`FetchRules.shownHeaders`): no cookie
/// value leaves the engine.
public struct FetchResponse: Sendable, Equatable {
    public var route: FetchRoute
    public var status: Int
    /// The server's reason phrase, when the route sees it (the page route; HTTP/2 has none). Untrusted.
    public var statusText: String?
    /// The address the body came from, after the redirects followed. Untrusted.
    public var finalURL: URL?
    /// Whether a redirect was followed.
    public var redirected: Bool
    /// How many redirects were followed, when the route can count them (the copied-cookie route; the page route sees
    /// only whether there was one).
    public var redirectCount: Int?
    /// A redirect that was not followed (`FetchStoppedRedirect.reason` says why); the response is then the redirect itself.
    public var stoppedRedirect: FetchStoppedRedirect?
    public var headers: [FetchHeader]
    /// The body, or its first `FetchRequest.maximumBodyBytes` bytes when it was longer. Never logged.
    public var body: Data
    /// The body was longer than the request's limit, and `body` holds its start.
    public var isBodyCut: Bool
    /// For the copied-cookie route: how many of the session's cookies were copied for the target (never their names or
    /// values in a reply).
    public var copiedCookieCount: Int

    public init(route: FetchRoute, status: Int, statusText: String? = nil, finalURL: URL?, redirected: Bool = false,
                redirectCount: Int? = nil, stoppedRedirect: FetchStoppedRedirect? = nil, headers: [FetchHeader] = [],
                body: Data = Data(), isBodyCut: Bool = false, copiedCookieCount: Int = 0) {
        self.route = route
        self.status = status
        self.statusText = statusText
        self.finalURL = finalURL
        self.redirected = redirected
        self.redirectCount = redirectCount
        self.stoppedRedirect = stoppedRedirect
        self.headers = headers
        self.body = body
        self.isBodyCut = isBodyCut
        self.copiedCookieCount = copiedCookieCount
    }

    /// The first value of the header `name` (case-insensitive).
    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// The fetch tool's rules, checked by the tool before anything reaches the engine and again by the engine: what a request
/// may be, which origin it shares with a page, which cookies go with it, and which response header values are hidden.
public enum FetchRules {
    /// The methods a fetch may use. CONNECT, TRACE and TRACK are not among them (browsers refuse them too).
    public static let methods = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]

    /// The most body bytes a response keeps: 10 MiB. Past it the body is cut and the reply says so.
    public static let maximumBodyBytes = 10 * 1024 * 1024
    /// The longest request body: 1 MiB.
    public static let maximumRequestBodyBytes = 1024 * 1024
    /// The most request headers, and the most bytes of their names and values together.
    public static let maximumRequestHeaders = 50
    public static let maximumRequestHeaderBytes = 16 * 1024

    /// Request headers that carry a login. The login comes from the session, never from the agent.
    public static let credentialRequestHeaders: Set<String> = ["cookie", "cookie2", "authorization", "proxy-authorization", "set-cookie",
                                                               "set-cookie2"]

    /// Request headers the browser sets itself (the Fetch standard's forbidden request-header names), refused on both routes
    /// so a request means the same whichever route it takes. Names starting `sec-` or `proxy-` are refused too.
    public static let browserRequestHeaders: Set<String> = [
        "accept-charset", "accept-encoding", "access-control-request-headers", "access-control-request-method",
        "access-control-request-private-network", "connection", "content-length", "date", "dnt", "expect", "host", "keep-alive",
        "origin", "referer", "te", "trailer", "transfer-encoding", "upgrade", "via",
    ]

    /// Checks a request whose method, address and headers are final. Throws `invalidRequest` saying what to change.
    public static func check(_ request: FetchRequest) throws(EngineError) {
        guard methods.contains(request.method) else {
            throw .invalidRequest("method must be \(methodList), not \(quoted(request.method))")
        }
        try checkAddress(request.url)
        if request.body != nil, request.method == "GET" || request.method == "HEAD" {
            throw .invalidRequest("a \(request.method) request has no body; use POST, PUT or PATCH to send one")
        }
        if let body = request.body, body.count > maximumRequestBodyBytes {
            throw .invalidRequest("the body is \(body.count) bytes, over the \(maximumRequestBodyBytes)-byte limit")
        }
        var extraBytes = 0
        if let authorization = request.replayedAuthorization {
            guard request.method == "GET" else {
                throw .invalidRequest("only a GET sends a page's Authorization header again, not a \(request.method)")
            }
            guard !authorization.isEmpty, RequestHeaders.isOneLine(authorization) else {
                throw .invalidRequest("the page's Authorization header must be one line to be sent again")
            }
            extraBytes = "Authorization".utf8.count + authorization.utf8.count
        }
        try checkHeaders(request.headers, extraBytes: extraBytes)
        guard request.maximumBodyBytes > 0 else { throw .invalidRequest("the body limit must be at least one byte") }
    }

    /// "GET, HEAD, POST, PUT, PATCH, DELETE or OPTIONS".
    public static var methodList: String { methods.dropLast().joined(separator: ", ") + " or " + (methods.last ?? "") }

    /// An http or https address with a host, and no user name or password in it.
    public static func checkAddress(_ url: URL) throws(EngineError) {
        guard let scheme = url.scheme?.lowercased() else {
            throw .invalidRequest("\(quoted(url.absoluteString)) is not an address; include the scheme, for example https://example.com/api")
        }
        guard scheme == "http" || scheme == "https" else {
            throw .invalidRequest("only http and https addresses can be fetched, not \(scheme):")
        }
        guard let host = url.host(percentEncoded: false), !host.isEmpty else {
            throw .invalidRequest("\(quoted(url.absoluteString)) has no host name")
        }
        if url.user(percentEncoded: false) != nil || url.password(percentEncoded: false) != nil {
            throw .invalidRequest("an address with a user name or password is refused: the login comes from the session's cookies")
        }
    }

    /// Header names that are tokens, values on one line, and none that carries a login or that the browser sets.
    /// `extraBytes` counts toward the byte limit: a replayed Authorization header's (`FetchRequest.replayedAuthorization`).
    public static func checkHeaders(_ headers: [FetchHeader], extraBytes: Int = 0) throws(EngineError) {
        guard headers.count <= maximumRequestHeaders else {
            throw .invalidRequest("at most \(maximumRequestHeaders) headers, not \(headers.count)")
        }
        var bytes = extraBytes
        for header in headers {
            let name = header.name
            guard !name.isEmpty, name.utf8.allSatisfy(isTokenByte) else {
                throw .invalidRequest("\(quoted(name)) is not a header name: use letters, digits and - only")
            }
            let lower = name.lowercased()
            if credentialRequestHeaders.contains(lower) {
                throw .invalidRequest("the \(name) header is refused: the login comes from the session's cookies, never from the agent")
            }
            if browserRequestHeaders.contains(lower) || lower.hasPrefix("sec-") || lower.hasPrefix("proxy-") {
                throw .invalidRequest("the \(name) header is set by the browser, not by the request")
            }
            guard !header.value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else {
                throw .invalidRequest("the \(name) header's value must be one line")
            }
            bytes += name.utf8.count + header.value.utf8.count
        }
        guard bytes <= maximumRequestHeaderBytes else {
            throw .invalidRequest("the headers are \(bytes) bytes, over the \(maximumRequestHeaderBytes)-byte limit")
        }
    }

    /// RFC 9110's `tchar`.
    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"): true
        default: Array("!#$%&'*+-.^_`|~".utf8).contains(byte)
        }
    }

    private static func quoted(_ text: String) -> String {
        "\"" + (text.count > 60 ? String(text.prefix(60)) + "…" : text) + "\""
    }

    // MARK: Origins

    /// Whether `a` and `b` have one origin: scheme, host and port, with the scheme's default port filled in.
    public static func isSameOrigin(_ a: URL, _ b: URL) -> Bool {
        guard let first = origin(of: a), let second = origin(of: b) else { return false }
        return first == second
    }

    /// `(scheme, host, port)` of an http or https address, lowercased, with the default port filled in.
    static func origin(of url: URL) -> (String, String, Int)? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        return (scheme, host, url.port ?? (scheme == "https" ? 443 : 80))
    }

    /// Whether a redirect from `from` to `to` stays on one host (case-insensitive) over http or https: the only redirects
    /// the copied-cookie route follows.
    public static func isSameHost(_ from: URL, _ to: URL) -> Bool {
        guard let first = origin(of: from), let second = origin(of: to) else { return false }
        return first.1 == second.1
    }

    /// Why the copied-cookie route does not follow a redirect from `from` (the request's own address; each hop is checked
    /// against it) to `to`, or nil when it follows it. It follows one on the same host over http or https; while the request
    /// carries a replayed Authorization header, only one on the same origin (scheme, host and port), where the route sets
    /// the header again, so it never goes in cleartext after https, nor to another port's service on the host.
    public static func redirectStop(from: URL, to: URL?, carryingAuthorization: Bool) -> FetchStoppedRedirect.Reason? {
        guard let to, isSameHost(from, to) else { return .anotherHost }
        return carryingAuthorization && !isSameOrigin(from, to) ? .anotherOrigin : nil
    }

    // MARK: Cookies

    /// The cookies of `all` that a browser would send to `url`: the domain matches (the exact host, or a domain cookie
    /// whose domain the host is or ends with; an IP address only exactly), the path matches (RFC 6265 path-match), a secure
    /// cookie only over https, and not expired. With `anyPath`, the path is not checked: the copied-cookie route copies
    /// every cookie for the host, so a same-host redirect to another path keeps its path-scoped cookies, and the request
    /// session's own cookie storage applies the path match on each hop.
    public static func cookies(_ all: [HTTPCookie], for url: URL, now: Date = Date(), anyPath: Bool = false) -> [HTTPCookie] {
        guard let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return [] }
        let path = url.path(percentEncoded: true).isEmpty ? "/" : url.path(percentEncoded: true)
        let secure = url.scheme?.lowercased() == "https"
        let isAddress = host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
        return all.filter { cookie in
            var domain = cookie.domain.lowercased()
            let isDomainCookie = domain.hasPrefix(".")
            if isDomainCookie { domain.removeFirst() }
            let domainMatches = host == domain || (isDomainCookie && !isAddress && host.hasSuffix("." + domain))
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            let pathMatches = path == cookiePath
                || (path.hasPrefix(cookiePath) && (cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).hasPrefix("/")))
            let live = cookie.expiresDate.map { $0 > now } ?? true
            return domainMatches && (anyPath || pathMatches) && (secure || !cookie.isSecure) && live
        }
    }

    // MARK: Response headers

    /// What replaces a hidden header value.
    public static let hiddenValue = "[redacted]"

    /// Response headers whose values are hidden: logins, session ids and tokens.
    public static let credentialResponseHeaders: Set<String> = [
        "set-cookie", "set-cookie2", "cookie", "cookie2", "authorization", "proxy-authorization", "authentication-info",
        "proxy-authentication-info", "x-csrf-token", "x-xsrf-token", "csrf-token", "x-auth-token", "x-access-token",
        "x-refresh-token", "x-api-key", "x-amz-security-token",
    ]

    /// Parts of a header name that mark a credential in it (`x-session-id`, `x-goog-auth-token`). The two challenge
    /// headers (`www-authenticate`, `proxy-authenticate`) name a scheme and a realm, not a credential, and stay.
    static let credentialNameParts = ["token", "secret", "session", "password", "passwd", "apikey", "api-key", "api_key", "auth"]
    static let challengeHeaders: Set<String> = ["www-authenticate", "proxy-authenticate"]

    /// Whether the response header `name`'s value is hidden.
    public static func hidesValue(ofHeader name: String) -> Bool {
        let lower = name.lowercased()
        if challengeHeaders.contains(lower) { return false }
        return credentialResponseHeaders.contains(lower) || credentialNameParts.contains { lower.contains($0) }
    }

    /// The headers as a reply may show them: a credential header's value hidden, and a `Set-Cookie` one shown as each cookie's
    /// name and attributes with the value hidden (`fx_session=[redacted]; Path=/; HttpOnly`). `url` is the address the
    /// response came from, which scopes the cookies.
    public static func shownHeaders(_ headers: [FetchHeader], from url: URL?) -> [FetchHeader] {
        headers.map { header in
            let lower = header.name.lowercased()
            guard hidesValue(ofHeader: lower) else { return header }
            if lower == "set-cookie", let url {
                return FetchHeader(name: header.name, value: shownSetCookie(header.value, from: url))
            }
            return FetchHeader(name: header.name, value: hiddenValue)
        }
    }

    /// A `Set-Cookie` value (one, or several joined with commas) as names and attributes only; `hiddenValue` when it does
    /// not parse.
    static func shownSetCookie(_ value: String, from url: URL) -> String {
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": value], for: url)
        guard !cookies.isEmpty else { return hiddenValue }
        return cookies.map { cookie in
            var parts = ["\(cookie.name)=\(hiddenValue)"]
            if cookie.domain.hasPrefix(".") { parts.append("Domain=\(cookie.domain.dropFirst())") }
            parts.append("Path=\(cookie.path.isEmpty ? "/" : cookie.path)")
            if let expires = cookie.expiresDate { parts.append("Expires=\(httpDate(expires))") }
            if cookie.isSecure { parts.append("Secure") }
            if cookie.isHTTPOnly { parts.append("HttpOnly") }
            if let sameSite = cookie.sameSitePolicy { parts.append("SameSite=\(sameSite.rawValue.capitalized)") }
            return parts.joined(separator: "; ")
        }.joined(separator: ", ")
    }

    private static func httpDate(_ date: Date) -> String {
        date.formatted(Date.VerbatimFormatStyle(
            format: "\(weekday: .abbreviated), \(day: .twoDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) GMT",
            locale: Locale(identifier: "en_US_POSIX"), timeZone: .gmt, calendar: Calendar(identifier: .gregorian)))
    }
}
