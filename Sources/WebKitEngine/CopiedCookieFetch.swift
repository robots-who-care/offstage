import Foundation
import OffstageEngine
import Synchronization

/// The fetch tool's route to another origin than the tab's page (ofs-5uz.9, `FetchRoute.copiedCookies`): one request on an
/// ephemeral `URLSession` of its own, whose own in-memory cookie storage holds copies of the session's cookies for the
/// target's address. Spike 7 measured that a page cannot carry another site's login (WebKit withholds the cookies even when
/// CORS allows credentials), and that this route carries it, HttpOnly cookies included.
///
/// - **Cookies.** Only the cookies `FetchRules.cookies` matches for the target's host and scheme (any path, so a same-host
///   redirect to another path keeps its path-scoped cookies; the storage matches paths per hop) are copied, so no other site's value is in
///   the request path at all. They live in this session's memory and go with it: never in a log, a URL, a reply or a
///   process argument. Cookies the response sets stay in that storage only (they reach a later redirect on the same host)
///   and are not written back to the session's store.
/// - **Redirects** are followed on the target's host only (http or https), at most `maximumRedirects`. A redirect to
///   another host is not followed: the reply is the redirect itself, with its location, so the copied cookies never reach
///   a host they were not copied for. A request that carries a page's Authorization header again (the requests tool's
///   re-fetch) follows one only on the target's origin (scheme, host and port), with that header set on each hop, as a
///   browser's fetch keeps it within one origin: one to http after https, or to another port, is not followed either
///   (`FetchRules.redirectStop`), so the header never goes in cleartext or to another service on the host, whatever
///   `URLSession` does with the headers of a redirected request (measured on macOS 27.3: it drops Authorization).
/// - **Challenges** get the navigation delegate's answers (`HTTPAuthenticationPolicy`): server trust WebKit's own
///   evaluation (default handling), a client certificate refused, an HTTP sign-in canceled. No stored credential is used:
///   the configuration has no credential storage, cache or cookie storage shared with anything.
/// - **Body.** Kept up to the request's limit; past it the task is canceled and the response says the body was cut.
final class CopiedCookieFetch: NSObject, URLSessionDataDelegate, Sendable {
    /// The most redirects followed on the target's host.
    static let maximumRedirects = 20

    private struct State {
        var response: HTTPURLResponse?
        var body = Data()
        var isCut = false
        var redirects = 0
        var stoppedRedirect: FetchStoppedRedirect?
        var tooManyRedirects = false
        var continuation: CheckedContinuation<Result<FetchResponse, EngineError>, Never>?
        var finished: Result<FetchResponse, EngineError>?
    }

    private let state = Mutex(State())
    private let original: URL
    private let limit: Int
    private let copiedCookieCount: Int
    /// The replayed Authorization header the request carries (`FetchRequest.replayedAuthorization`): a redirect is then
    /// followed on its origin only, with the header set again. Memory only, for the call.
    private let authorization: String?

    /// Internal, not private, so a test can drive the delegate with no network; `run` is the one product caller.
    init(original: URL, limit: Int, copiedCookieCount: Int, authorization: String?) {
        self.original = original
        self.limit = limit
        self.copiedCookieCount = copiedCookieCount
        self.authorization = authorization
    }

    /// Sends `request` with `cookies` (already filtered for its host) and waits for the response, at most `timeout`.
    static func run(_ request: FetchRequest, cookies: [HTTPCookie], userAgent: String,
                    timeout: Duration) async throws(EngineError) -> FetchResponse {
        let seconds = max(1, Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = true
        configuration.httpCookieAcceptPolicy = .always
        configuration.timeoutIntervalForRequest = seconds
        configuration.timeoutIntervalForResource = seconds
        configuration.waitsForConnectivity = false
        let delegate = CopiedCookieFetch(original: request.url, limit: request.maximumBodyBytes, copiedCookieCount: cookies.count,
                                         authorization: request.replayedAuthorization)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        // Invalidating releases the delegate, which the session holds strongly, and drops the copied cookies with it.
        defer { session.invalidateAndCancel() }
        guard let storage = session.configuration.httpCookieStorage, storage !== HTTPCookieStorage.shared else {
            throw .capabilityUnavailable("an ephemeral URL session came without a cookie storage of its own")
        }
        for cookie in cookies { storage.setCookie(cookie) }

        var urlRequest = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: seconds)
        urlRequest.httpMethod = request.method
        urlRequest.httpShouldHandleCookies = true
        for header in request.headers { urlRequest.addValue(header.value, forHTTPHeaderField: header.name) }
        // The page's own Authorization header, sent again by the requests tool's re-fetch (ofs-5uz.35): only a GET carries
        // one, to the address the page sent it to, and no redirect leaves that address's origin (the delegate stops it).
        if let authorization = request.replayedAuthorization { urlRequest.setValue(authorization, forHTTPHeaderField: "Authorization") }
        if urlRequest.value(forHTTPHeaderField: "User-Agent") == nil { urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        urlRequest.httpBody = request.body
        let task = session.dataTask(with: urlRequest)
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                delegate.arm(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
        return try result.get()
    }

    /// Hands over the result once the task finishes, or at once when it has.
    func arm(_ continuation: CheckedContinuation<Result<FetchResponse, EngineError>, Never>) {
        let ready: Result<FetchResponse, EngineError>? = state.withLock { state in
            if let finished = state.finished { return finished }
            state.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(returning: ready) }
    }

    private func finish(_ result: Result<FetchResponse, EngineError>) {
        let continuation = state.withLock { state -> CheckedContinuation<Result<FetchResponse, EngineError>, Never>? in
            guard state.finished == nil else { return nil }
            state.finished = result
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(returning: result)
    }

    // MARK: Delegate

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let stop = FetchRules.redirectStop(from: original, to: request.url, carryingAuthorization: authorization != nil)
        let follow = state.withLock { state -> Bool in
            if let stop {
                state.stoppedRedirect = FetchStoppedRedirect(location: request.url, reason: stop)
                return false
            }
            guard state.redirects < Self.maximumRedirects else {
                state.tooManyRedirects = true
                return false
            }
            state.redirects += 1
            return true
        }
        guard follow else { return completionHandler(nil) }
        // The hop is on the original's origin (`redirectStop`), where the page's header may go, as a browser keeps it.
        var next = request
        if let authorization { next.setValue(authorization, forHTTPHeaderField: "Authorization") }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        state.withLock { $0.response = response as? HTTPURLResponse }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let limit = limit
        let over = state.withLock { state -> Bool in
            let room = limit - state.body.count
            guard data.count > room else {
                state.body.append(data)
                return false
            }
            if room > 0 { state.body.append(data.prefix(room)) }
            state.isCut = true
            return true
        }
        if over { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let snapshot = state.withLock { $0 }
        if snapshot.tooManyRedirects {
            return finish(.failure(.requestFailed("the server redirected more than \(Self.maximumRedirects) times on one host")))
        }
        if let error = error as NSError?, !(snapshot.isCut && error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) {
            return finish(.failure(Self.failure(for: error)))
        }
        guard let response = snapshot.response else {
            return finish(.failure(.requestFailed("the server sent no HTTP response")))
        }
        let raw = response.allHeaderFields.compactMap { key, value -> FetchHeader? in
            guard let name = key as? String else { return nil }
            return FetchHeader(name: name.lowercased(), value: "\(value)")
        }.sorted { $0.name < $1.name }
        finish(.success(FetchResponse(
            route: .copiedCookies, status: response.statusCode, finalURL: response.url, redirected: snapshot.redirects > 0,
            redirectCount: snapshot.redirects, stoppedRedirect: snapshot.stoppedRedirect,
            headers: FetchRules.shownHeaders(raw, from: response.url ?? original), body: snapshot.body, isBodyCut: snapshot.isCut,
            copiedCookieCount: copiedCookieCount)))
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.answer(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        Self.answer(challenge, completionHandler)
    }

    /// The navigation delegate's answer, with no credential.
    private static func answer(_ challenge: URLAuthenticationChallenge,
                               _ completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        Task { @MainActor in
            completionHandler(HTTPAuthenticationPolicy.decide(method: method, realm: nil, host: nil).disposition, nil)
        }
    }

    /// The engine error for a failed task, in Offstage's words with the system's reason.
    static func failure(for error: NSError) -> EngineError {
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorTimedOut { return .timedOut(operation: "fetch") }
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return .requestFailed("the request was canceled") }
        return .requestFailed("no response: \(PageFetch.limited(error.localizedDescription)) (\(error.domain) \(error.code))")
    }
}
