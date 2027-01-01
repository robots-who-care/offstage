import Foundation

// The request headers the requests tool keeps and sends again (ofs-5uz.35; docs/architecture.md, "The requests tool").

/// One header a page's request carried, as the engine captured it when WebKit sent the request. Held in memory with the
/// request's record only: never on disk or in a log. A secret header's value (`isSecret`, `RequestHeaders.isSecret`) is
/// never shown: its descriptions print the name only, a reply shows it as redacted, and the requests tool adds it to its
/// reply's redaction.
public struct RequestHeader: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let name: String
    /// As sent. A secret header's value is only for sending it again and for redaction.
    public let value: String
    public let isSecret: Bool

    public init(name: String, value: String) {
        self.name = name
        self.value = value
        isSecret = RequestHeaders.isSecret(name: name, value: value)
    }

    public var description: String { "\(name): \(isSecret ? RequestHeaders.hiddenValue : value)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror {
        Mirror(self, children: ["name": name, "value": isSecret ? RequestHeaders.hiddenValue : value, "isSecret": isSecret],
               displayStyle: .struct)
    }
}

/// Which captured request headers are secret, how many are kept, and which a GET re-fetch sends again.
///
/// - **Never held:** `Cookie` and `Cookie2` (the resource-load observer drops them): the session's store supplies cookies.
/// - **Secret** (`isSecret`): `Authorization` and `Proxy-Authorization`; any header whose name contains one of
///   `secretNameParts` (`X-API-Key`, `X-CSRF-Token`, `X-Session-Id`, `Ocp-Apim-Subscription-Key`); and any value that reads as
///   a credential: an authorization scheme (`Bearer`, `Basic`, ...) followed by a space and more, or a JSON Web Token.
/// - **Sent again** (`replay`): every header but the ones the browser or the route sets (the Fetch standard's forbidden
///   names, `Sec-` and `Proxy-` ones, `User-Agent`, `Priority`, `Upgrade-Insecure-Requests`), the hop-by-hop ones (`Connection` and the names it lists,
///   `Keep-Alive`, `TE`, `Trailer`, `Transfer-Encoding`, `Upgrade`, `Proxy-Connection`), and the ones that would make the
///   answer partial, empty or cached (a conditional `If-` header, `Range`, `Cache-Control`, `Pragma`). `Authorization` is
///   sent again (`FetchRequest.replayedAuthorization`); `Proxy-Authorization` and `Cookie` never are.
public enum RequestHeaders {
    /// What a reply shows for a secret header's value.
    public static let hiddenValue = "[redacted]"

    /// The most headers, and header bytes (names and values together), kept for one request: the fetch tool's request
    /// limits, so what is kept can be sent again whole. Headers past either limit are not kept.
    public static let maximumCount = FetchRules.maximumRequestHeaders
    public static let maximumBytes = FetchRules.maximumRequestHeaderBytes

    /// Names whose values are credentials.
    public static let secretNames: Set<String> = ["authorization", "proxy-authorization"]
    /// Parts of a name that mark its value as a credential, matched in the lowercased name.
    public static let secretNameParts = ["auth", "token", "key", "secret", "session", "csrf", "xsrf", "password", "passwd",
                                         "credential", "signature", "cookie", "jwt", "bearer"]
    /// Authorization schemes: a value that starts with one, a space and more is a credential, whatever the header's name.
    static let credentialSchemes: Set<String> = ["basic", "bearer", "digest", "dpop", "hoba", "mutual", "negotiate", "ntlm", "token",
                                                 "aws4-hmac-sha256", "sharedkey", "sharedkeylite", "sharedaccesssignature", "sso-key"]

    /// Names a re-fetch never sends again (besides `Sec-`, `Proxy-` and `If-` ones, and the names a `Connection` header lists).
    static let unsentNames: Set<String> = FetchRules.browserRequestHeaders.union([
        "cookie", "cookie2", "proxy-authorization", "user-agent", "priority", "upgrade-insecure-requests", "proxy-connection", "range",
        "cache-control", "pragma",
    ])

    /// Whether the header `name` with `value` is a secret one (the type's notes).
    public static func isSecret(name: String, value: String) -> Bool {
        let lower = name.lowercased()
        if secretNames.contains(lower) || secretNameParts.contains(where: { lower.contains($0) }) { return true }
        return looksLikeCredential(value)
    }

    /// A value that reads as a credential: an authorization scheme followed by a space and more, or a JSON Web Token.
    static func looksLikeCredential(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let space = trimmed.firstIndex(of: " "), credentialSchemes.contains(trimmed[..<space].lowercased()),
           trimmed[space...].contains(where: { !$0.isWhitespace }) {
            return true
        }
        return trimmed.contains(#/eyJ[A-Za-z0-9_\-]{4,}\.[A-Za-z0-9_\-]{4,}\./#)
    }

    /// The headers kept of `raw`, in its order: at most `maximumCount`, within `maximumBytes`; `cut` when some were left out.
    public static func kept(_ raw: [(name: String, value: String)]) -> (headers: [RequestHeader], cut: Bool) {
        var headers: [RequestHeader] = []
        var bytes = 0
        var cut = false
        for (name, value) in raw {
            let size = name.utf8.count + value.utf8.count
            guard headers.count < maximumCount, bytes + size <= maximumBytes else {
                cut = true
                continue
            }
            bytes += size
            headers.append(RequestHeader(name: name, value: value))
        }
        return (headers, cut)
    }

    /// What a GET re-fetch sends of a request's captured headers.
    public struct Replay: Sendable, Equatable {
        /// Sent again as the request's headers, in the captured order.
        public var headers: [FetchHeader] = []
        /// The `Authorization` header's value, sent again as `FetchRequest.replayedAuthorization`.
        public var authorization: String?
        /// The names sent again, `Authorization` among them, in the captured order.
        public var sent: [String] = []
        /// The names not sent again, in the captured order.
        public var unsent: [String] = []

        public init() {}
    }

    /// What a GET re-fetch sends of `headers` (the type's notes). Each header sent passes `FetchRules.checkHeaders`, and all
    /// of them together stay within its limits.
    public static func replay(_ headers: [RequestHeader]) -> Replay {
        let listed = Set(headers.filter { $0.name.lowercased() == "connection" }
            .flatMap { $0.value.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() } })
        var replay = Replay()
        var bytes = 0
        for header in headers {
            let lower = header.name.lowercased()
            let size = header.name.utf8.count + header.value.utf8.count
            let fits = bytes + size <= FetchRules.maximumRequestHeaderBytes
            if lower == "authorization" {
                guard replay.authorization == nil, fits, isOneLine(header.value), !header.value.isEmpty else {
                    replay.unsent.append(header.name)
                    continue
                }
                replay.authorization = header.value
            } else {
                let fetchHeader = FetchHeader(name: header.name, value: header.value)
                guard !isUnsent(lower), !listed.contains(lower), fits, replay.headers.count < FetchRules.maximumRequestHeaders,
                      (try? FetchRules.checkHeaders([fetchHeader])) != nil else {
                    replay.unsent.append(header.name)
                    continue
                }
                replay.headers.append(fetchHeader)
            }
            bytes += size
            replay.sent.append(header.name)
        }
        return replay
    }

    /// Whether a re-fetch never sends the header `lower` (lowercased), whatever its value.
    static func isUnsent(_ lower: String) -> Bool {
        unsentNames.contains(lower) || lower.hasPrefix("sec-") || lower.hasPrefix("proxy-") || lower.hasPrefix("if-")
    }

    static func isOneLine(_ value: String) -> Bool {
        !value.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
    }
}
