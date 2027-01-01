import Foundation
import MCP
import OffstageEngine

/// The `fetch` tool (ofs-5uz.9; docs/architecture.md, "The fetch tool"): one HTTP request through the session's login, with
/// the status and headers inline and the body in a file.
///
/// - **Arguments.** `url` (http or https, or a path resolved against the tab's page), `method` (GET by default; HEAD,
///   POST, PUT, PATCH, DELETE or OPTIONS), `headers` (an object of strings, never a cookie or a credential header: the login
///   comes from the session), `body` (a string, for methods other than GET and HEAD; sent as `text/plain` unless the headers
///   give a `Content-Type`) and `tab`. Every check runs before anything is sent (`FetchRules`).
/// - **Route.** The engine picks it (`FetchRoute`): a target with the tab's page's origin goes out from the page, with its
///   cookies; any other on Offstage's own connection with copies of the session's cookies for the target's host. Cookie
///   values never reach the tool.
/// - **Reply.** Offstage's outcome (method, status, size and type of the body), lines on the route and redirects, the body
///   saved to the session's spill folder (`file:` and `size:`), and in the untrusted block the final address, the status
///   line, the response headers (credential values hidden, `Set-Cookie` as names and attributes) and, for a text body, a
///   preview of its first `previewLength` characters. A text body is decoded, redacted (the redaction set, then token
///   names) and saved as text; any other body is saved as its bytes, with no preview. An HTTP error status is a reply, not
///   an error: the agent reads the status.
/// - **Guards.** A read-only session refuses a method that writes before a tab is resolved; GET and HEAD still run. The
///   engine refuses the call while a fill lock is held and drops a response that came back while one engaged. A pause
///   refuses it (an action). The time limit is `timeout`; the body limit `FetchRules.maximumBodyBytes`, past which the
///   file holds the start and the reply says so.
public struct FetchTool: ToolRunning {
    /// How long a request may take, redirects and the body included.
    public static let timeout: Duration = .seconds(30)
    /// How much of a text body the reply shows inline.
    public static let previewLength = 1_000
    /// The most characters of response headers the reply lists; the rest are counted.
    static let headerTextLimit = 3_000
    /// The longest header value a reply shows; the rest is cut with an ellipsis.
    static let headerValueLimit = 1_000
    /// The `Content-Type` a body is sent with when the headers give none: what a browser's fetch sends for a string body.
    static let defaultBodyType = "text/plain;charset=UTF-8"
    static let argumentNames: Set<String> = ["url", "method", "headers", "body", "tab"]

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let timeout: Duration
    private let maximumBodyBytes: Int

    public init(engine: any BrowserEngine, tabs: any TabResolving, timeout: Duration = FetchTool.timeout,
                maximumBodyBytes: Int = FetchRules.maximumBodyBytes) {
        self.engine = engine
        self.tabs = tabs
        self.timeout = timeout
        self.maximumBodyBytes = maximumBodyBytes
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let parsed = try Self.parse(call.arguments)
        // A read-only session refuses requests that write (ofs-5uz.32): they would go out on a route no read-only layer reaches.
        if WriteRefusal.isWrite(parsed.method) { try await ReadOnlyCheck.refuse(.writeFetch, for: call.caller, using: tabs) }
        let tab = try await tabs.resolveTab(for: call.caller, requested: parsed.tab)
        let pageURL = parsed.address.isAbsolute ? nil : (try? await engine.tabs(in: tab.session))?.first { $0.tab == tab.tab }?.url
        let url = try Self.resolve(parsed.address, against: pageURL)
        let request = FetchRequest(method: parsed.method, url: url, headers: parsed.headers, body: parsed.body,
                                   maximumBodyBytes: maximumBodyBytes)
        try FetchRules.check(request)
        let reply: ToolReply
        do throws(EngineError) {
            reply = Self.reply(for: try await engine.fetch(request, in: tab.tab, timeout: timeout), request: request)
        } catch {
            reply = Self.reply(for: error, request: request, timeout: timeout)
        }
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Arguments

    /// The address as given: absolute (with a scheme), or a path for the tab's page to resolve.
    struct Address: Equatable {
        var text: String
        var isAbsolute: Bool
    }

    struct Arguments: Equatable {
        var address: Address
        var method: String
        var headers: [FetchHeader]
        var body: Data?
        var tab: String?
    }

    static func parse(_ values: [String: Value]) throws(EngineError) -> Arguments {
        if let unknown = values.keys.filter({ !argumentNames.contains($0) }).sorted().first {
            throw .invalidRequest("fetch takes url, method, headers, body and tab, not \(unknown)")
        }
        let arguments = ToolArguments(values)
        guard let raw = try arguments.string("url")?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            throw .invalidRequest("give a url: an http or https address, or a path on the tab's page such as /api/me")
        }
        let address = try Self.address(raw)
        let method = (try arguments.string("method") ?? "GET").trimmingCharacters(in: .whitespaces).uppercased()
        guard FetchRules.methods.contains(method) else {
            throw .invalidRequest("method must be \(FetchRules.methodList), not \"\(method.count > 20 ? String(method.prefix(20)) + "…" : method)\"")
        }
        var headers = try Self.headers(values["headers"])
        try FetchRules.checkHeaders(headers)
        var body: Data?
        if let text = try arguments.string("body") {
            guard method != "GET" && method != "HEAD" else {
                throw .invalidRequest("a \(method) request has no body; use POST, PUT or PATCH to send one")
            }
            body = Data(text.utf8)
            if !headers.contains(where: { $0.name.caseInsensitiveCompare("Content-Type") == .orderedSame }) {
                headers.append(FetchHeader(name: "Content-Type", value: defaultBodyType))
            }
        }
        return Arguments(address: address, method: method, headers: headers, body: body, tab: try arguments.string("tab"))
    }

    /// An address with a scheme is checked now (only http and https, a host, no user name or password); one without is a
    /// path the tab's page resolves.
    static func address(_ raw: String) throws(EngineError) -> Address {
        guard let url = URL(string: raw) else {
            throw .invalidRequest("\"\(raw.count > 60 ? String(raw.prefix(60)) + "…" : raw)\" is not an address")
        }
        guard url.scheme != nil else { return Address(text: raw, isAbsolute: false) }
        try FetchRules.checkAddress(url)
        return Address(text: raw, isAbsolute: true)
    }

    /// `headers`: an object of names to string values, in name order.
    static func headers(_ value: Value?) throws(EngineError) -> [FetchHeader] {
        switch value {
        case nil, .null?: return []
        case .object(let fields)?:
            var headers: [FetchHeader] = []
            for (name, value) in fields.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
                guard let text = value.stringValue else { throw .invalidRequest("the \(name) header's value must be a string") }
                headers.append(FetchHeader(name: name, value: text))
            }
            return headers
        default:
            throw .invalidRequest("headers must be an object of names to strings, such as {\"Accept\": \"application/json\"}")
        }
    }

    /// The absolute address: as given, or the path resolved against the tab's page.
    static func resolve(_ address: Address, against page: URL?) throws(EngineError) -> URL {
        if address.isAbsolute, let url = URL(string: address.text) { return url }
        guard let page, let scheme = page.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let url = URL(string: address.text, relativeTo: page)?.absoluteURL else {
            throw .invalidRequest("\"\(address.text.count > 60 ? String(address.text.prefix(60)) + "…" : address.text)\" is a path, and the "
                + "tab has no web page to resolve it against; give a full address such as https://example.com/api/me")
        }
        try FetchRules.checkAddress(url)
        return url
    }

    // MARK: Reply

    static func reply(for response: FetchResponse, request: FetchRequest) -> ToolReply {
        let type = mediaType(of: response.header("content-type"))
        let bytes = response.body.count
        let isText = bytes > 0 && isTextBody(response.body, mediaType: type)
        var outcome = "Fetched with \(request.method): status \(response.status)"
        if bytes == 0 {
            outcome += ", no body."
        } else {
            let what = type.map { "of \($0)" } ?? (isText ? "of text" : "of data with no type")
            outcome += response.isBodyCut ? ", the first \(bytes) bytes \(what) (the body is longer). "
                : ", \(bytes) byte\(bytes == 1 ? "" : "s") \(what). "
            outcome += "The body is saved to the file below."
        }

        var details = [routeLine(for: response)]
        if response.redirected {
            if let count = response.redirectCount {
                details.append("redirects: followed \(count) on the target's host; the final address is in the page block.")
            } else {
                details.append("redirects: the page followed the server's redirect; the final address is in the page block.")
            }
        }
        switch response.stoppedRedirect?.reason {
        case .anotherHost:
            details.append("not followed: the server redirected to another host, so Offstage stopped there and the session's cookies "
                + "went nowhere else. The location is in the page block; fetch it to follow, with that host's cookies.")
        case .anotherOrigin:
            details.append("not followed: the server redirected to another scheme or port on the target's host, and the request carried "
                + "the page's Authorization header, which goes only to the origin the page sent it to, so Offstage stopped there. The "
                + "location is in the page block; fetch it to follow, with the session's cookies and without that header.")
        case nil:
            break
        }
        if response.isBodyCut {
            details.append("cut: the body is longer than the \(request.maximumBodyBytes)-byte limit, so the file holds only its first "
                + "\(request.maximumBodyBytes) bytes.")
        }
        if bytes > 0, !isText { details.append("body: not text, so there is no preview; the file holds its bytes as they came.") }
        if response.status == 401 || response.status == 403 {
            details.append("The server answered \(response.status): this session may not be signed in to that site, or lacks the "
                + "permission. Sign in on one of its pages (navigate, then sign_in), then fetch again.")
        }

        // The engine hides credential header values already; hiding them again here is idempotent and keeps any engine honest.
        var shown = response
        shown.headers = FetchRules.shownHeaders(response.headers, from: response.finalURL ?? request.url)
        var reply = ToolReply(outcome: outcome, page: PageContent(url: (response.finalURL ?? request.url).absoluteString,
                                                                  body: block(for: shown)), details: details)
        if isText {
            reply.attachment = ReplyAttachment(text: decodedText(response.body, contentType: response.header("content-type")),
                                               label: "fetch", contents: "the response body",
                                               inlineItems: "lines of the status, headers and body preview", previewLength: previewLength)
        } else if bytes > 0 {
            reply.image = ReplyImage(data: response.body, label: "fetch", contents: "the response body",
                                     fileExtension: fileExtension(for: type), pixelWidth: 0, pixelHeight: 0,
                                     sizeText: type ?? "data with no type")
        }
        return reply
    }

    static func routeLine(for response: FetchResponse) -> String {
        switch response.route {
        case .page:
            return "route: from the tab's page, which has the target's origin, so the page's cookies went with it; Offstage never "
                + "sees their values."
        case .copiedCookies:
            let count = response.copiedCookieCount
            let carried = count == 0 ? "none of the session's cookies (it has none for the target's host)"
                : "the session's \(count == 1 ? "one cookie" : "\(count) cookies") for the target's host (copies, values never shown)"
            return "route: Offstage's own connection, since the target is not the tab's page's origin; it carried \(carried), and "
                + "keeps no cookie the response sets."
        }
    }

    /// The untrusted block's body: the status line, the headers (within `headerTextLimit`), and a stopped redirect's location.
    static func block(for response: FetchResponse) -> String {
        var lines = ["status: \(response.status)" + (response.statusText.map { " " + oneLine($0) } ?? "")]
        if let location = response.stoppedRedirect?.location { lines.append("redirect not followed, location: \(location.absoluteString)") }
        lines.append(response.headers.isEmpty ? "headers: none" : "headers:")
        var used = 0
        for (index, header) in response.headers.enumerated() {
            var value = oneLine(header.value)
            if value.count > headerValueLimit { value = String(value.prefix(headerValueLimit)) + "…" }
            let line = "  \(oneLine(header.name)): \(value)"
            if used + line.count + 1 > headerTextLimit {
                let left = response.headers.count - index
                lines.append("  (\(left) more header\(left == 1 ? "" : "s") not listed)")
                break
            }
            used += line.count + 1
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private static func oneLine(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { ResponseContract.breaksLines($0) ? " " : $0 }))
    }

    /// A fill lock's refusal reads exactly as read's and evaluate's (`EngineToolCall.message`), so every tool the lock refuses
    /// answers with the same words (ofs-5uz.12).
    static func reply(for error: EngineError, request: FetchRequest, timeout: Duration) -> ToolReply {
        switch error {
        case .timedOut:
            return .failure("The \(request.method) request got no complete response within \(Int(timeout.components.seconds)) seconds, "
                + "so nothing was saved. The server may be slow or holding the request; try again, or ask for less.")
        default:
            return .failure(EngineToolCall.message(for: error))
        }
    }

    // MARK: Bodies

    /// A `Content-Type`'s media type (`type/subtype`, lowercased, no parameters), or nil when it has none Offstage can
    /// name: the server chooses it, so only a plain token pair goes in Offstage's own lines.
    static func mediaType(of contentType: String?) -> String? {
        guard let essence = contentType?.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased(),
              essence.wholeMatch(of: #/[a-z0-9][a-z0-9!#$&^_.+\-]{0,63}\/[a-z0-9][a-z0-9!#$&^_.+\-]{0,63}/#) != nil else { return nil }
        return essence
    }

    /// Media types that are text, besides `text/*` and the `+json` and `+xml` suffixes.
    static let textMediaTypes: Set<String> = [
        "application/json", "application/xml", "application/javascript", "application/ecmascript", "application/x-javascript",
        "application/x-www-form-urlencoded", "application/graphql", "application/x-ndjson", "application/jsonl", "application/csv",
        "application/yaml", "application/x-yaml", "application/toml", "application/sql", "image/svg+xml",
    ]

    /// Whether a body is text, to be decoded, redacted and previewed: a text media type, or any body that is valid UTF-8 with
    /// no NUL byte (so a JSON body sent as `application/octet-stream` is still redacted). Anything else is saved as bytes.
    static func isTextBody(_ body: Data, mediaType: String?) -> Bool {
        if let type = mediaType,
           type.hasPrefix("text/") || type.hasSuffix("+json") || type.hasSuffix("+xml") || textMediaTypes.contains(type) { return true }
        return !body.contains(0) && String(validating: body, as: UTF8.self) != nil
    }

    /// The body as text, in the charset the `Content-Type` names (UTF-8 when none, or one the system does not know), with
    /// invalid bytes replaced.
    static func decodedText(_ body: Data, contentType: String?) -> String {
        let charset = contentType?.split(separator: ";").dropFirst().lazy.compactMap { parameter -> String? in
            let pair = parameter.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, pair[0].lowercased() == "charset" else { return nil }
            return pair[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
        }.first
        if let charset, charset != "utf-8", charset != "utf8" {
            let encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: body, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) {
                return text
            }
        }
        return String(decoding: body, as: UTF8.self)
    }

    /// The extension a binary body is saved under: the image and PDF types by name, anything else `bin`.
    static func fileExtension(for mediaType: String?) -> String {
        switch mediaType {
        case "image/png": "png"
        case "image/jpeg", "image/jpg": "jpg"
        case "image/gif": "gif"
        case "image/webp": "webp"
        case "application/pdf": "pdf"
        default: "bin"
        }
    }
}
