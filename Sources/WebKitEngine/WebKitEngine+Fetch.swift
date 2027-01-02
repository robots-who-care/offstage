import Foundation
import OffstageEngine
import SPIGuard
import WebKit

// MARK: The fetch tool's engine half (ofs-5uz.9; docs/architecture.md, "The fetch tool")

extension WebKitEngine {
    /// One HTTP request through the session's login (`BrowserEngine.fetch`). A target with the tab's page's origin goes out
    /// from that page, in `WebViewFactory.agentWorld`, which the page cannot see or change, so the browser attaches the
    /// page's cookies (HttpOnly ones included) and no value passes through Offstage (`PageFetch`). Any other target, or a
    /// tab with no page, goes out on an ephemeral `URLSession` with copies of the session's cookies for the target's address,
    /// read from the store and filtered by `FetchRules.cookies` (`CopiedCookieFetch`), following redirects on that host only.
    ///
    /// The fill lock is applied as a screenshot applies it: checked before, and again against an engagement mark taken at
    /// the start, so a response that came back while a lock engaged is dropped before it leaves the engine. A read-only
    /// session refuses a method that writes before anything is sent: neither route is one the page's read-only layers reach.
    public func fetch(_ request: FetchRequest, in tab: TabID, timeout: Duration) async throws(EngineError) -> FetchResponse {
        try FetchRules.check(request)
        let (session, page) = try lookup(tab)
        if session.readOnly.isOn, WriteRefusal.isWrite(request.method) { throw .readOnly(.writeFetch) }
        // Fetch sends a request with the person's login: an action, refused while the person uses the session's window.
        if await session.isHeldByPersonAfterLease() { throw .humanActive }
        if let lock = await session.fillLock(blocking: page, liftingSpentWithin: min(timeout, Self.filledFieldCheckLimit)) {
            throw .fillLocked(lock)
        }
        let mark = session.fillLockMark(for: page)
        let outcome: Result<FetchResponse, EngineError>
        do {
            if let pageURL = page.webView.url, FetchRules.isSameOrigin(pageURL, request.url) {
                outcome = .success(try await session.whileUnblocked(page) { () async throws(EngineError) in
                    try await page.fetchFromPage(request, timeout: timeout)
                })
            } else {
                let cookies = try await Self.cookies(in: session.dataStore, for: request.url)
                outcome = .success(try await CopiedCookieFetch.run(request, cookies: cookies.cookies, userAgent: SafariIdentity.userAgent,
                                                                   timeout: timeout))
            }
        } catch {
            outcome = .failure(error)
        }
        if let lock = session.fillLock(blocking: page, engagedSince: mark) { throw .fillLocked(lock) }
        return try outcome.get()
    }

    /// The store's cookies for `url`'s host and scheme, any path (`FetchRules.cookies` with `anyPath`; the request's storage matches paths per hop), read with `getAllCookies`, which returns
    /// HttpOnly cookies too. They stay in memory: no name or value is logged or returned.
    static func cookies(in store: WKWebsiteDataStore, for url: URL) async throws(EngineError) -> CopiedCookies {
        let cookieStore = store.httpCookieStore
        do {
            return try await awaitCallback("cookie read", timeout: .seconds(5)) { done in
                cookieStore.getAllCookies { all in done(CopiedCookies(cookies: FetchRules.cookies(all, for: url, anyPath: true))) }
            }
        } catch {
            throw EngineError(error)
        }
    }
}

/// Copies of a session's cookies for one address, carried from the cookie store's callback to the request.
struct CopiedCookies: @unchecked Sendable {
    let cookies: [HTTPCookie]
}

extension SafariIdentity {
    /// The user agent the copied-cookie route sends, as the session's web views send it: WebKit's frozen Mac prefix and the
    /// installed Safari's application name.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) " + applicationName
}

// MARK: The page route

extension WebKitTab {
    /// The request as the page's own `fetch` would make it, from `WebViewFactory.agentWorld` (`PageFetch.source`): the
    /// page's cookies go with it (`credentials: 'same-origin'`, so none follow a redirect to another origin), redirects are
    /// followed as a browser follows them, and the body is read up to the request's limit. The page's script cannot see
    /// the call or replace that world's `fetch`. A replayed `Authorization` header goes with the other headers.
    func fetchFromPage(_ request: FetchRequest, timeout: Duration) async throws(EngineError) -> FetchResponse {
        let deadline = max(1_000, Int(timeout.components.seconds) * 1_000 - 1_000)
        // A replayed Authorization header (the requests tool's re-fetch, ofs-5uz.35) goes as an argument, never in the source.
        let authorization = request.replayedAuthorization.map { [["Authorization", $0]] } ?? []
        let arguments: [String: Any] = [
            "url": request.url.absoluteString,
            "method": request.method,
            "headers": request.headers.map { [$0.name, $0.value] } + authorization,
            "body": request.body.map { $0.base64EncodedString() as Any } ?? NSNull(),
            "limit": request.maximumBodyBytes,
            "deadline": deadline,
        ]
        // The request log marks this load as Offstage's own, not the page's (the requests tool, ofs-xqd.3).
        let ownFetch = settle.requests.expectOwnFetch(method: request.method, url: request.url)
        defer { settle.requests.endOwnFetch(ownFetch) }
        let answer: PageFetch.Answer
        do {
            answer = try await awaitCallback("fetch", timeout: timeout) { done in
                webView.callAsyncJavaScript(ScriptSourceTap.sent(PageFetch.source), arguments: arguments, in: nil,
                                            in: WebViewFactory.agentWorld) { result in
                    done(PageFetch.answer(from: result))
                }
            }
        } catch {
            throw EngineError(error)
        }
        return try answer.result.get()
    }
}

/// The page route's script and the reading of its answer.
enum PageFetch {
    /// The body of an async function with `url`, `method`, `headers` (name and value pairs), `body` (base64, or null),
    /// `limit` (bytes) and `deadline` (milliseconds) bound. It never throws: every failure comes back as `{failed, name,
    /// message}`. The body comes back base64-encoded, cut at `limit`.
    static let source = """
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), deadline);
        const failure = (kind, error) => ({ failed: controller.signal.aborted ? 'timeout' : kind,
            name: String((error && error.name) || ''), message: String((error && error.message) || error || '') });
        try {
            const init = { method, headers: new Headers(headers), credentials: 'same-origin', redirect: 'follow', cache: 'no-store',
                signal: controller.signal };
            if (body !== null) {
                const raw = atob(body);
                const bytes = new Uint8Array(raw.length);
                for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
                init.body = bytes;
            }
            let response;
            try { response = await fetch(url, init); } catch (error) { return failure('request', error); }
            const headerList = [];
            response.headers.forEach((value, name) => headerList.push([name, value]));
            const chunks = [];
            let total = 0, cut = false;
            if (response.body) {
                const reader = response.body.getReader();
                for (;;) {
                    const { done, value } = await reader.read();
                    if (done) break;
                    const room = limit - total;
                    if (value.length > room) {
                        if (room > 0) chunks.push(value.subarray(0, room));
                        total = limit;
                        cut = true;
                        reader.cancel().catch(() => {});
                        break;
                    }
                    chunks.push(value);
                    total += value.length;
                }
            }
            let binary = '';
            for (const chunk of chunks) {
                for (let i = 0; i < chunk.length; i += 0x8000) binary += String.fromCharCode.apply(null, chunk.subarray(i, i + 0x8000));
            }
            return { status: response.status, statusText: response.statusText, url: response.url, redirected: response.redirected,
                headers: headerList, body: btoa(binary), cut };
        } catch (error) {
            return failure('read', error);
        } finally {
            clearTimeout(timer);
        }
        """

    /// What the script answered, made `Sendable` inside WebKit's callback.
    struct Answer: Sendable {
        let result: Result<FetchResponse, EngineError>
    }

    /// The longest system message a failure quotes.
    static let maximumMessageLength = 300

    static func answer(from result: Result<Any, any Error>) -> Answer {
        switch result {
        case .failure(let error):
            return Answer(result: .failure(.requestFailed("the page could not run the request (\(limited(error.localizedDescription)))")))
        case .success(let value):
            return Answer(result: response(from: value as? [String: Any] ?? [:]))
        }
    }

    static func response(from fields: [String: Any]) -> Result<FetchResponse, EngineError> {
        if let failed = fields["failed"] as? String {
            let name = fields["name"] as? String ?? "", message = limited(fields["message"] as? String ?? "")
            let reason = [name, message].filter { !$0.isEmpty }.joined(separator: ": ")
            switch failed {
            case "timeout": return .failure(.timedOut(operation: "fetch"))
            case "request":
                return .failure(.requestFailed("the page's fetch got no response (\(reason.isEmpty ? "no reason given" : reason)): the "
                    + "server did not answer or refused the connection, or a redirect led to another origin that does not allow this one"))
            default: return .failure(.requestFailed("the response could not be read (\(reason.isEmpty ? "no reason given" : reason))"))
            }
        }
        guard let status = (fields["status"] as? NSNumber)?.intValue,
              let encoded = fields["body"] as? String, let body = Data(base64Encoded: encoded) else {
            return .failure(.requestFailed("the page's fetch answered in a form Offstage does not know"))
        }
        let finalURL = (fields["url"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
        let raw = (fields["headers"] as? [[String]] ?? []).compactMap { pair in
            pair.count == 2 ? FetchHeader(name: pair[0].lowercased(), value: pair[1]) : nil
        }
        let statusText = (fields["statusText"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return .success(FetchResponse(route: .page, status: status, statusText: statusText, finalURL: finalURL,
                                      redirected: (fields["redirected"] as? NSNumber)?.boolValue ?? false,
                                      headers: FetchRules.shownHeaders(raw, from: finalURL), body: body,
                                      isBodyCut: (fields["cut"] as? NSNumber)?.boolValue ?? false))
    }

    static func limited(_ text: String) -> String {
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return line.count > maximumMessageLength ? String(line.prefix(maximumMessageLength)) + "…" : line
    }
}
