import Foundation
import MCP
import OffstageEngine

/// The `requests` tool (ofs-xqd.3; docs/architecture.md, "The requests tool"): the requests a tab's pages made, from the
/// engine's request log, and the detail of one.
///
/// - **List** (the default): the requests since the tab's mark (every request the tab holds when no mark is set, or with
///   `since: "all"`), one line each: number, method, status (or state), type, duration, start, the document and frame that
///   sent it, and the address. Filters, all optional and combined: `method`, `type` (a request type, or `api` for fetch
///   and xhr) and `url` (a case-insensitive substring of the address as the reply shows it: with the redaction set's
///   secrets and the token parameters already hidden, so a hidden value cannot be guessed through it one character at a
///   time). A read: it runs while sessions are paused; the engine refuses it while a fill lock is held.
/// - **Mark** (`mark: true`): sets the tab's mark after its newest request, so the next list shows only later ones. It
///   reads nothing of the page, so a fill lock does not refuse it.
/// - **Detail** (`detail: <number>`): the request's line and the headers it was sent with (a secret one's value shown as
///   redacted, `RequestHeaders`). A GET is sent again through the fetch tool's routes (from the page for the page's own
///   origin, otherwise on Offstage's own connection with the session's cookies for the target), with the request's own
///   headers as `RequestHeaders.replay` picks them (its Authorization header included; never Cookie, which the session's
///   store supplies, nor a header the browser sets), and answered as fetch answers: status and headers inline, the body in
///   a 0600 file with a redacted preview. Any other method is never sent again, since that could repeat an action: the
///   reply says the bodies are not available. Refused while paused (it can send a request) and under a fill lock;
///   read-only allows it, since only a GET is sent.
/// - **Contract.** Addresses and headers sit in the untrusted block, where the response contract redacts registered
///   secrets and token parameters, and saves a long list to a file with as many whole lines inline as fit. Every reply
///   also redacts the values of the secret headers the tab's requests carried, wherever they appear (an address, an echo
///   in a fetched body), as a fill redacts its own secret (`ToolReply.redacting`). A request sent while a fill lock held
///   is listed without its query, fragment or credentials, and so is its redirect's target, its headers are shown by name
///   only, and it is never sent again: its address or headers may carry what was filled.
public struct RequestsTool: ToolRunning {
    /// How long the request log may take: the fill lock's check of a page is the only wait.
    public static let timeout: Duration = .seconds(10)
    static let argumentNames: Set<String> = ["since", "mark", "method", "type", "url", "detail", "tab"]
    /// Past this many characters of lines the list is also saved to a file, and the reply keeps as many whole lines as fit.
    static let inlineListLimit = 6_000
    /// The `type` filter that stands for fetch and xhr: the requests a page's script makes to its API.
    static let apiType = "api"

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let timeout: Duration
    private let fetchTimeout: Duration
    /// The set the response contract redacts with, so the `url` filter matches the addresses as the reply shows them.
    private let redaction: RedactionSet

    /// `redaction` must be the set the response contract that renders this tool's replies uses.
    public init(engine: any BrowserEngine, tabs: any TabResolving, redaction: RedactionSet = .shared,
                timeout: Duration = RequestsTool.timeout, fetchTimeout: Duration = FetchTool.timeout) {
        self.engine = engine
        self.tabs = tabs
        self.redaction = redaction
        self.timeout = timeout
        self.fetchTimeout = fetchTimeout
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let arguments = try Self.parse(call.arguments)
        let tab = try await tabs.resolveTab(for: call.caller, requested: arguments.tab)
        let reply: ToolReply
        var secrets: [String] = []
        do throws(EngineError) {
            switch arguments.action {
            case .mark:
                reply = Self.markReply(latest: try await engine.markRequests(in: tab.tab))
            case .list(let since, let filter):
                let log = try await engine.requestLog(in: tab.tab, timeout: timeout)
                secrets = Self.headerSecrets(in: log)
                // The url filter matches the address as the reply shows it, with those values hidden too.
                let shown = secrets.isEmpty ? redaction : RedactionSet(adding: secrets.flatMap(ToolReply.spellings(of:)), to: redaction)
                reply = Self.listReply(for: log, since: since, filter: filter, redaction: shown)
            case .detail(let id):
                let log = try await engine.requestLog(in: tab.tab, timeout: timeout)
                secrets = Self.headerSecrets(in: log)
                reply = try await detail(id, in: tab.tab, log: log)
            }
        } catch {
            reply = .failure(EngineToolCall.message(for: error))
        }
        // The secret header values the tab's requests carried are redacted wherever they show: an address, a fetched body
        // that echoes one, a page notice.
        return await reply.withPageNotices(from: engine, for: tab).redacting(secrets)
    }

    /// The shortest secret header value (or credential after its scheme) a reply redacts wherever it appears, whatever the
    /// header's name. A real key or token is longer; a shorter value in a secret-named header is mostly a flag, a version or
    /// a number, and replacing it everywhere would turn ordinary text into the placeholder and show the value by where the
    /// placeholder lands. A shorter value is still never shown as the header's value; an echo of it elsewhere stays.
    static let minimumRedactedLength = 8

    /// The values of the secret headers `log`'s requests carried, for the reply's redaction: each whole value and, after an
    /// authorization scheme (`Bearer abc...`), the credential alone, when at least `minimumRedactedLength` characters.
    static func headerSecrets(in log: RequestLog) -> [String] {
        var seen: Set<String> = []
        var secrets: [String] = []
        for header in log.requests.flatMap({ $0.headers ?? [] }) where header.isSecret {
            let value = header.value.trimmingCharacters(in: .whitespaces)
            var parts = [value]
            if let space = value.firstIndex(of: " ") {
                parts.append(value[space...].trimmingCharacters(in: .whitespaces))
            }
            for part in parts where part.count >= minimumRedactedLength && seen.insert(part).inserted { secrets.append(part) }
        }
        return secrets
    }

    // MARK: Arguments

    enum Since: String, Equatable {
        case mark, all
    }

    struct Filter: Equatable {
        var method: String?
        /// The types kept: one, or fetch and xhr for `api`.
        var types: Set<RequestType>?
        var typeName: String?
        /// Lowercased.
        var url: String?

        var isEmpty: Bool { method == nil && types == nil && url == nil }

        /// Whether the list keeps `request`. The address is matched as the reply shows it, after the same redaction the
        /// response contract applies (`redaction`'s values, then `TokenRedactor`), so text that only a hidden value holds
        /// never matches.
        func keeps(_ request: LoggedRequest, redaction: RedactionSet) -> Bool {
            if let method, request.method.uppercased() != method { return false }
            if let types, !types.contains(request.type) { return false }
            if let url {
                let shown = TokenRedactor.redact(redaction.redact(RequestsTool.shownAddress(of: request)))
                if !shown.lowercased().contains(url) { return false }
            }
            return true
        }

        /// `method POST, type api, url "items"`.
        var words: String {
            var parts: [String] = []
            if let method { parts.append("method \(method)") }
            if let typeName { parts.append("type \(typeName)") }
            if let url { parts.append("url \"\(url)\"") }
            return parts.joined(separator: ", ")
        }
    }

    enum Action: Equatable {
        case list(Since, Filter)
        case mark
        case detail(Int)
    }

    struct Arguments: Equatable {
        var action: Action
        var tab: String?
    }

    static func parse(_ values: [String: Value]) throws(EngineError) -> Arguments {
        if let unknown = values.keys.filter({ !argumentNames.contains($0) }).sorted().first {
            throw .invalidRequest("requests takes since, mark, method, type, url, detail and tab, not \(unknown)")
        }
        let arguments = ToolArguments(values)
        let tab = try arguments.string("tab")
        let given = values.filter { $0.value != .null }.keys.filter { $0 != "tab" }
        if try arguments.bool("mark") == true {
            if let other = given.filter({ $0 != "mark" }).sorted().first {
                throw .invalidRequest("mark takes no other argument but tab, not \(other): set the mark in a call of its own")
            }
            return Arguments(action: .mark, tab: tab)
        }
        if let detail = values["detail"], detail != .null {
            if let other = given.filter({ $0 != "detail" && $0 != "mark" }).sorted().first {
                throw .invalidRequest("detail takes no other argument but tab, not \(other)")
            }
            return Arguments(action: .detail(try requestNumber(detail)), tab: tab)
        }
        let since: Since
        switch try arguments.string("since") {
        case nil: since = .mark
        case let text?:
            guard let parsed = Since(rawValue: text) else {
                throw .invalidRequest("since must be mark or all, not \"\(clipped(text))\"")
            }
            since = parsed
        }
        var filter = Filter()
        if let method = try arguments.string("method")?.trimmingCharacters(in: .whitespaces), !method.isEmpty {
            guard method.count <= 20, method.allSatisfy({ $0.isASCII && $0.isLetter }) else {
                throw .invalidRequest("method must be a method name such as GET or POST, not \"\(clipped(method))\"")
            }
            filter.method = method.uppercased()
        }
        if let type = try arguments.string("type")?.trimmingCharacters(in: .whitespaces).lowercased(), !type.isEmpty {
            if type == apiType {
                filter.types = [.fetch, .xhr]
            } else if let parsed = RequestType(rawValue: type) {
                filter.types = [parsed]
            } else {
                throw .invalidRequest("type must be \(apiType) (fetch and xhr) or one of \(RequestType.allCases.map(\.rawValue).joined(separator: ", ")), "
                    + "not \"\(clipped(type))\"")
            }
            filter.typeName = type
        }
        if let url = try arguments.string("url"), !url.isEmpty {
            filter.url = url.lowercased()
        }
        return Arguments(action: .list(since, filter), tab: tab)
    }

    /// `detail`: a request's number as the list shows it, as a whole number or a string such as "#12".
    static func requestNumber(_ value: Value) throws(EngineError) -> Int {
        let number: Int?
        switch value {
        case .int(let int): number = int
        case .double(let double) where double == double.rounded(): number = Int(exactly: double)
        case .string(let text):
            let digits = text.trimmingCharacters(in: .whitespaces)
            number = Int(digits.hasPrefix("#") ? String(digits.dropFirst()) : digits)
        default: number = nil
        }
        guard let number, number >= 1 else {
            throw .invalidRequest("detail must be a request's number from the list, such as 12")
        }
        return number
    }

    private static func clipped(_ text: String) -> String {
        text.count > 40 ? String(text.prefix(40)) + "…" : text
    }

    // MARK: Mark

    static func markReply(latest: Int) -> ToolReply {
        guard latest > 0 else {
            return .note("Marked: this tab has made no request yet, so the next requests call lists every request from now on.")
        }
        return .note("Marked after request #\(latest): the next requests call on this tab lists only the requests after it.")
    }

    // MARK: List

    static func listReply(for log: RequestLog, since: Since, filter: Filter, redaction: RedactionSet) -> ToolReply {
        let after = since == .mark ? (log.mark ?? 0) : 0
        let range = log.requests.filter { $0.id > after }
        let kept = range.filter { filter.keeps($0, redaction: redaction) }
        let scope: String
        switch (since, log.mark) {
        case (.mark, let mark?): scope = "since the mark (after #\(mark))"
        case (.mark, nil): scope = "since the tab opened (no mark is set)"
        case (.all, _): scope = "that the tab holds"
        }
        var outcome: String
        if kept.isEmpty {
            outcome = filter.isEmpty ? "No requests \(scope)." : "No requests \(scope) match \(filter.words)."
        } else if filter.isEmpty {
            outcome = "\(kept.count) request\(kept.count == 1 ? "" : "s") \(scope)\(summary(of: kept))."
        } else {
            outcome = "\(kept.count) of \(range.count) request\(range.count == 1 ? "" : "s") \(scope) match \(filter.words)\(summary(of: kept))."
        }
        var details: [String] = []
        let dropped = log.dropped(after: after)
        if dropped > 0 {
            details.append("dropped: \(dropped) earlier request\(dropped == 1 ? " is" : "s are") no longer held: a tab keeps its open requests "
                + "and its newest \(RequestLog.maximumFinished) finished ones. Set a mark (mark: true) before the action you want to see.")
        }
        var body: String?
        if let first = kept.first {
            details.append("format: #number method status type duration start document address. The start is after #\(first.id)'s, "
                + "which began \(seconds(first.startedAgo)) ago; d<n> numbers the tab's documents (main: the main frame's, frame: a "
                + "frame's)" + (log.currentDocument.map { "; the tab's page is d\($0)" } ?? "") + ".")
            details.append("detail: give detail with a number to see one request; a GET is fetched again into a file, other methods are "
                + "never sent again.")
            body = kept.map { line(for: $0, start: "+" + seconds(first.startedAgo - $0.startedAgo, places: 3)) }.joined(separator: "\n")
        }
        var reply = ToolReply(outcome: outcome, page: PageContent(url: log.url, title: log.title, body: body), details: details)
        if let body, body.unicodeScalars.count > inlineListLimit {
            reply.attachment = ReplyAttachment(text: body, label: "requests", contents: "the request list", inlineItems: "requests")
        }
        return reply
    }

    /// ` (2 open, 1 failed, 3 with status 400 or above)`, or nothing.
    static func summary(of requests: [LoggedRequest]) -> String {
        var parts: [String] = []
        let open = requests.filter { $0.state == .open }.count
        let failed = requests.filter { $0.state == .failed || $0.state == .canceled }.count
        let errors = requests.filter { ($0.status ?? 0) >= 400 }.count
        if open > 0 { parts.append("\(open) open") }
        if failed > 0 { parts.append("\(failed) failed or canceled") }
        if errors > 0 { parts.append("\(errors) with status 400 or above") }
        return parts.isEmpty ? "" : " (" + parts.joined(separator: ", ") + ")"
    }

    /// `#12 GET 200 fetch 15ms +0.120s d3 main https://a.test/api/items?page=2 (cache)`.
    static func line(for request: LoggedRequest, start: String) -> String {
        let status = request.status.map(String.init) ?? request.state.rawValue
        let duration = request.duration.map(milliseconds) ?? (seconds(request.startedAgo) + "+")
        let document: String
        switch (request.document, request.isMainFrame) {
        case (let number?, let main?): document = "d\(number) \(main ? "main" : "frame")"
        case (nil, let main?): document = "d? \(main ? "main" : "frame")"
        case (let number?, nil): document = "d\(number)"
        case (nil, nil): document = "-"
        }
        var line = "#\(request.id) \(request.method) \(status) \(request.type.rawValue) \(duration) \(start) \(document) \(shownAddress(of: request))"
        if let redirects = request.redirects {
            let status = redirects.lastStatus.map { " \($0)" } ?? ""
            // The target is shown as the address is: a redirect can carry the query a fill-locked request had.
            let location = redirects.location.map { " to \(shown($0, hidingQuery: request.sentWhileFillLocked))" } ?? ""
            line += redirects.count == 1 ? " (redirected\(status)\(location))"
                : " (\(redirects.count) redirects, the last\(status)\(location))"
        }
        if request.fromCache { line += " (cache)" }
        if request.sentByOffstage { line += " (sent by Offstage's fetch)" }
        if request.sentWhileFillLocked { line += " (sent while a secret was filled: query hidden)" }
        return line
    }

    /// The address as a reply shows it, before the contract's redaction: the whole address, or without its query,
    /// fragment and credentials for a request sent under a fill lock; a `data:` address by its length.
    static func shownAddress(of request: LoggedRequest) -> String {
        shown(request.url, hidingQuery: request.sentWhileFillLocked)
    }

    /// An address (a request's, or its redirect's target) as a reply shows it: whole, or without its query, fragment and
    /// credentials when `hidingQuery`; a `data:` address by its length.
    static func shown(_ url: URL, hidingQuery: Bool) -> String {
        if url.scheme?.lowercased() == "data" { return "data:… (\(url.absoluteString.count) characters)" }
        guard hidingQuery else { return oneLine(url.absoluteString) }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.scheme ?? "?" }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return oneLine(components.string ?? url.scheme ?? "?")
    }

    private static func oneLine(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { ResponseContract.breaksLines($0) ? " " : $0 }))
    }

    /// `15ms`, or `1.2s` from a second up.
    static func milliseconds(_ duration: Duration) -> String {
        let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return value < 1 ? "\(Int((value * 1000).rounded()))ms" : seconds(duration)
    }

    /// `4.2s`, with `places` decimals.
    static func seconds(_ duration: Duration, places: Int = 1) -> String {
        let value = max(0, Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
        return String(format: "%.\(places)fs", value)
    }

    // MARK: Detail

    private func detail(_ id: Int, in tab: TabID, log: RequestLog) async throws(EngineError) -> ToolReply {
        guard let request = log.requests.first(where: { $0.id == id }) else { return Self.missing(id, in: log) }
        let started = "started " + Self.seconds(request.startedAgo) + " ago"
        guard request.method.uppercased() == "GET" else { return Self.notSent(request, started: started) }
        if let reason = Self.refetchRefusal(for: request) { return Self.notFetched(request, started: started, reason: reason) }
        let replay = Self.replay(of: request)
        let fetch = FetchRequest(method: "GET", url: request.url, headers: replay.headers, replayedAuthorization: replay.authorization)
        do throws(EngineError) {
            try FetchRules.check(fetch)
        } catch {
            return Self.notFetched(request, started: started, reason: Self.reason(from: error))
        }
        do throws(EngineError) {
            return Self.refetchReply(try await engine.fetch(fetch, in: tab, timeout: fetchTimeout), request: fetch, logged: request,
                                     replay: replay, started: started)
        } catch {
            return FetchTool.reply(for: error, request: fetch, timeout: fetchTimeout)
        }
    }

    /// What a GET re-fetch of `request` sends of its headers: `RequestHeaders.replay` of the captured ones, or its Accept
    /// header alone when none are held.
    static func replay(of request: LoggedRequest) -> RequestHeaders.Replay {
        if let headers = request.headers { return RequestHeaders.replay(headers) }
        var replay = RequestHeaders.Replay()
        if let accept = request.accept, !accept.isEmpty, (try? FetchRules.checkHeaders([FetchHeader(name: "Accept", value: accept)])) != nil {
            replay.headers = [FetchHeader(name: "Accept", value: accept)]
            replay.sent = ["Accept"]
        }
        return replay
    }

    // MARK: Request headers

    /// The block's lines for the headers `request` was sent with: each as `name: value`, a secret one's value redacted, a
    /// long value cut; names only for a request sent under a fill lock; a line saying why when none are held.
    static func headerLines(for request: LoggedRequest) -> [String] {
        guard let headers = request.headers else {
            if request.headersDropped {
                return ["request headers: no longer held: a tab drops them when its page goes to another site."]
            }
            return ["request headers: none captured: WebKit reported no request for it (a disk-cache hit)."
                + (request.accept.map { " Its Accept header: " + oneLine(clippedValue($0)) + "." } ?? "")]
        }
        guard !headers.isEmpty else { return ["request headers: none."] }
        var lines: [String]
        if request.sentWhileFillLocked {
            lines = ["request headers (names only: it was sent while a secret was filled):"]
            lines += headers.map { "  " + oneLine($0.name) }
        } else {
            lines = ["request headers (as the page sent them; a secret one's value is never shown):"]
            lines += headers.map { "  \(oneLine($0.name)): " + ($0.isSecret ? RequestHeaders.hiddenValue : oneLine(clippedValue($0.value))) }
        }
        if request.headersCut {
            lines.append("  (more headers not held: a request keeps at most \(RequestHeaders.maximumCount) headers and "
                + "\(RequestHeaders.maximumBytes) bytes of them)")
        }
        return lines
    }

    /// The block's line naming what a re-fetch sent: `replayed: Accept, Authorization (redacted), X-Client-Version`.
    static func replayedLine(_ replay: RequestHeaders.Replay, of request: LoggedRequest) -> String {
        guard !replay.sent.isEmpty else { return "replayed: none" }
        let secret = Set((request.headers ?? []).filter(\.isSecret).map { $0.name.lowercased() })
        return "replayed: " + replay.sent.map { name in
            oneLine(name) + (secret.contains(name.lowercased()) ? " (redacted)" : "")
        }.joined(separator: ", ")
    }

    /// A header value as the block shows it: at most `FetchTool.headerValueLimit` characters.
    private static func clippedValue(_ value: String) -> String {
        value.count > FetchTool.headerValueLimit ? String(value.prefix(FetchTool.headerValueLimit)) + "…" : value
    }

    static func missing(_ id: Int, in log: RequestLog) -> ToolReply {
        guard id <= log.latestID else {
            let range = log.latestID == 0 ? "it has made none yet" : "its numbers run from 1 to \(log.latestID)"
            return .failure("invalid request: this tab has no request #\(id): \(range). List the requests to see their numbers.")
        }
        return .failure("not held: request #\(id) is no longer held: a tab keeps its open requests and its newest "
            + "\(RequestLog.maximumFinished) finished ones. List the requests to see the numbers it holds.")
    }

    /// Why a GET is not fetched again, or nil when it may be.
    static func refetchRefusal(for request: LoggedRequest) -> String? {
        if request.sentWhileFillLocked {
            return "the page sent it while a secret filled on it was not yet submitted, so its address may carry what was filled"
        }
        if request.type == .eventSource {
            return "it is an event stream, which stays open as long as the server sends, so a fetch of it would not end"
        }
        return nil
    }

    /// An `invalidRequest`'s text without its kind, for a sentence of Offstage's own.
    static func reason(from error: EngineError) -> String {
        if case .invalidRequest(let text) = error { return text }
        return error.description
    }

    /// The outcome's start: `Request #12 (POST, status 204, 15ms, started 4.2s ago)`, or `(GET, open, started 4.2s ago)`.
    static func heading(_ request: LoggedRequest, started: String) -> String {
        let parts = [request.method, request.status.map { "status \($0)" } ?? request.state.rawValue,
                     request.duration.map(milliseconds), started].compactMap { $0 }
        return "Request #\(request.id) (\(parts.joined(separator: ", ")))"
    }

    /// A request of another method than GET: its line, and why there is nothing more.
    static func notSent(_ request: LoggedRequest, started: String) -> ToolReply {
        let method = request.method.uppercased()
        let why = WriteRefusal.isWrite(method) ? "never sends a \(method) again, since that could repeat what it did"
            : "sends only a GET again"
        let outcome = heading(request, started: started) + ": its request and response bodies are not available: Offstage records no "
            + "bodies, and \(why)."
        return ToolReply(outcome: outcome, page: PageContent(url: shownAddress(of: request), body: ownBlock(for: request, started: started)))
    }

    /// A GET that is not fetched again, and why.
    static func notFetched(_ request: LoggedRequest, started: String, reason: String) -> ToolReply {
        ToolReply(outcome: heading(request, started: started) + ": not fetched again: \(reason).",
                  page: PageContent(url: shownAddress(of: request), body: ownBlock(for: request, started: started)))
    }

    /// The block's start for a request: its line, then its headers.
    static func ownBlock(for request: LoggedRequest, started: String) -> String {
        (["request: " + line(for: request, start: started)] + headerLines(for: request)).joined(separator: "\n")
    }

    /// The re-fetch's answer, as fetch gives it, after the request's own line, its headers and what was sent again.
    static func refetchReply(_ response: FetchResponse, request: FetchRequest, logged: LoggedRequest, replay: RequestHeaders.Replay,
                             started: String) -> ToolReply {
        var reply = FetchTool.reply(for: response, request: request)
        let prefix = "Fetched with GET: "
        let rest = reply.outcome.hasPrefix(prefix) ? String(reply.outcome.dropFirst(prefix.count)) : reply.outcome
        reply.outcome = heading(logged, started: started) + " fetched again with GET: " + rest
        var notes: [String]
        if logged.headers != nil {
            notes = ["again: a new request, sent now with the session's login and the request's own headers that the block's replayed "
                + "line names (never Cookie: the session's store sends cookies). The answer can still differ from what the page got."]
        } else {
            notes = ["again: a new request, sent now with the session's login and no header of the request's but its Accept header, "
                + "since its headers are not held (the block says why). The answer can differ from what the page got."]
        }
        if response.status == 401 || response.status == 403 {
            if request.replayedAuthorization != nil {
                notes.append("The server answered \(response.status) to the request's own Authorization header, sent again: its token may "
                    + "have expired. Let the page send the request again (reload, or repeat the action), then give detail with the new "
                    + "request's number.")
            } else if logged.headers == nil {
                notes.append("The page may have sent a token in a header, such as Authorization, which was not held for this request, "
                    + "so it was not sent again.")
            }
        }
        reply.details = notes + reply.details
        let ownLines = ["request: " + line(for: logged, start: started)] + headerLines(for: logged) + [replayedLine(replay, of: logged)]
        let fetched = reply.page?.body
        reply.page?.body = (ownLines + [fetched].compactMap { $0 }).joined(separator: "\n")
        reply.attachment?.label = "requests"
        reply.image?.label = "requests"
        return reply
    }
}
