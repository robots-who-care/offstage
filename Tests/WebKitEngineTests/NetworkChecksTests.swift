import AppKit
import CryptoKit
import Foundation
import SPIGuard
import Synchronization
import Testing
import WebKit
@testable import WebKitEngine

/// Spike 7's network checks (ofs-1t4.18; spikes/07-persistence/README.md, "Network checks (ofs-1t4.18)"):
/// - fetch through a session's login: page-context `fetch` on the same origin, page-context `fetch` across origins, and
///   `URLSession` with the cookies copied from the web view's `WKHTTPCookieStore`;
/// - self-signed HTTPS hosts behind a per-host trust exception pinned to (host, port, SHA-256 of the leaf certificate's
///   DER), in the web view's navigation delegate and in an ephemeral `URLSession`'s delegate.
///
/// Loopback only: 127.0.0.1 and localhost stand in for LAN hosts (a real LAN host raises the Local Network prompt,
/// ofs-5mq.5). Opt-in and runner-driven: spikes/07-persistence/run-network-checks.zsh starts
/// spikes/07-persistence/network_server.py, makes the certificates under build/, picks random cookie values and runs
/// `OFFSTAGE_SPIKE_NETWORK=1 scripts/swiftpm.zsh test --filter NetworkChecksTests` with the origins, certificate paths and
/// values in the environment (`Config`). Each check prints one `network-check:` JSON line; the runner collects them into
/// spikes/07-persistence/results/network-checks.json.
///
/// No cookie value is printed, interpolated, put in a URL or handed to an expectation macro (which would print it on a
/// failure). The values reach the server in a POST body from page script; the server compares what comes back and answers
/// with cookie names and booleans (`/spike/whoami`); the copies taken from the store are compared in memory here and only
/// whether they match is recorded. `record` refuses a line that holds a value. The runner then counts each value in this
/// process's output, the server's log, the results and the unified log.
///
/// The trust exceptions live only in this file: the product keeps WebKit's default server-trust handling
/// (docs/decisions.md; `HTTPAuthenticationPolicy`). Stores are `WKWebsiteDataStore.nonPersistent()` and
/// `URLSessionConfiguration.ephemeral` with its own cookie storage and no credential storage or cache.
@MainActor
@Suite("Network checks (spike 7, ofs-1t4.18)", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_SPIKE_NETWORK"] == "1"), .registryIsolated, .timeLimit(.hangBackstop))
struct NetworkChecksTests {
    /// The cookie names: one session cookie on origin A, two on origin B (SameSite Lax and None). Names are not secret.
    static let cookieA = "fx_a_session"
    static let cookieBLax = "fx_b_lax"
    static let cookieBNone = "fx_b_none"

    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    // MARK: Fetch through the session's login

    @Test("fetch through the session's login: page same-origin, page cross-origin, URLSession with cookies copied from the store",
          .runLimit(.minutes(2)))
    func sessionFetch() async throws {
        let config = try Config.load()
        let page = try await SpikePage.make(exceptions: .none)

        // a. Page-context fetch on origin A: a login sets an HttpOnly session cookie, then a fetch to an A endpoint.
        let loadA = try await page.load(Self.url(config.httpA, "/spike/page?title=A"))
        try #require(loadA.finished, "origin A's page did not load: \(Self.describe(loadA.error))")
        let loginA = try await page.script(Self.loginScript, ["name": Self.cookieA, "value": config.cookieA, "sameSite": "Lax"])
        let sameOrigin = try await page.script(Self.sameOriginScript, ["tag": "a-same-origin", "name": Self.cookieA])
        let sameOriginFields = Self.fields(sameOrigin.value)
        let sameOriginAuthenticated = sameOriginFields["authenticated"] as? Bool == true
        Self.record("fetch-page-same-origin", [
            "route": "page-context fetch('/spike/whoami') on origin A after a login set an HttpOnly cookie",
            "origin": config.httpA.absoluteString, "loginStatus": loginA.value ?? NSNull(),
            "status": sameOriginFields["status"] ?? NSNull(), "authenticated": sameOriginAuthenticated,
            "cookieNamesSent": sameOriginFields["names"] ?? NSNull(), "validForServer": sameOriginFields["valid"] ?? NSNull(),
            "httpOnlyHiddenFromDocumentCookie": sameOriginFields["nameVisibleToScript"] as? Bool == false,
        ], config)
        #expect(sameOriginAuthenticated, "the same-origin page fetch was not authenticated: \(sameOriginFields)")

        // B gets its own login in the same web view: an HttpOnly Lax cookie and an HttpOnly SameSite=None cookie.
        let loadB = try await page.load(Self.url(config.httpB, "/spike/page?title=B"))
        try #require(loadB.finished, "origin B's page did not load: \(Self.describe(loadB.error))")
        let loginBLax = try await page.script(Self.loginScript, ["name": Self.cookieBLax, "value": config.cookieBLax, "sameSite": "Lax"])
        let loginBNone = try await page.script(Self.loginScript, ["name": Self.cookieBNone, "value": config.cookieBNone, "sameSite": "None"])
        let bSelf = Self.fields(try await page.script(Self.sameOriginScript, ["tag": "b-same-origin", "name": Self.cookieBLax]).value)
        Self.record("fetch-page-b-same-origin", [
            "route": "page-context fetch('/spike/whoami') on origin B after its own logins (the cross-origin cases' baseline)",
            "origin": config.httpB.absoluteString, "loginStatus": [loginBLax.value ?? NSNull(), loginBNone.value ?? NSNull()],
            "status": bSelf["status"] ?? NSNull(), "authenticated": bSelf["authenticated"] as? Bool == true,
            "cookieNamesSent": bSelf["names"] ?? NSNull(), "validForServer": bSelf["valid"] ?? NSNull(),
        ], config)
        #expect(bSelf["authenticated"] as? Bool == true, "B's own page fetch was not authenticated: \(bSelf)")

        // b. Page-context fetch from A to B with credentials 'include': without CORS headers, with CORS that allows A's
        // origin with credentials, and in no-cors mode. The server's own view of each request (names only) is recorded.
        let loadAAgain = try await page.load(Self.url(config.httpA, "/spike/page?title=A2"))
        try #require(loadAAgain.finished, "origin A's page did not load again: \(Self.describe(loadAAgain.error))")
        var crossOrigin: [String: Any] = ["route": "page-context fetch from origin A to origin B with credentials: 'include'",
                                          "from": config.httpA.absoluteString, "to": config.httpB.absoluteString]
        for (label, path, mode) in [("corsWithoutAllowHeaders", "/spike/whoami?tag=x-plain", "cors"),
                                    ("corsAllowingOriginWithCredentials", "/spike/whoami?tag=x-cors&cors=1", "cors"),
                                    ("noCors", "/spike/whoami?tag=x-nocors", "no-cors")] {
            let tag = URLComponents(string: path)?.queryItems?.first(where: { $0.name == "tag" })?.value ?? ""
            let result = Self.fields(try await page.script(Self.crossOriginScript,
                                                           ["url": Self.url(config.httpB, path).absoluteString, "mode": mode, "tag": tag]).value)
            var entry = result
            let seen = result["serverSaw"] as? [[String: Any]] ?? []
            entry["requestReachedServer"] = !seen.isEmpty
            entry["cookieNamesServerSaw"] = seen.first?["names"] ?? [String]()
            entry["authenticatedAtServer"] = !((seen.first?["valid"] as? [String]) ?? []).isEmpty
            entry.removeValue(forKey: "serverSaw")
            if let first = seen.first {
                entry["serverRequest"] = ["origin": first["origin"] ?? NSNull(), "secFetchSite": first["secFetchSite"] ?? NSNull()]
            }
            crossOrigin[label] = entry
        }
        Self.record("fetch-page-cross-origin", crossOrigin, config)

        // c. URLSession across origins with the cookies for B's URL copied from the web view's store.
        let all = await page.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let target = Self.url(config.httpB, "/spike/whoami?tag=c-copied")
        let copied = Self.cookies(all, for: target)
        let copiedNames = copied.map(\.name).sorted()
        let excludedNames = all.filter { cookie in !copied.contains { $0 === cookie } }.map(\.name).sorted()
        // In memory only; only the booleans leave this scope.
        let copiedLaxMatches = copied.contains { $0.name == Self.cookieBLax && $0.value == config.cookieBLax }
        let copiedNoneMatches = copied.contains { $0.name == Self.cookieBNone && $0.value == config.cookieBNone }
        let storeCookies: [[String: Any]] = all.sorted { $0.name < $1.name }.map { cookie in
            ["name": cookie.name, "domain": cookie.domain, "path": cookie.path, "httpOnly": cookie.isHTTPOnly, "secure": cookie.isSecure,
             "sameSite": cookie.sameSitePolicy?.rawValue ?? NSNull(), "sessionOnly": cookie.isSessionOnly, "valueLength": cookie.value.count]
        }
        let ours = [Self.cookieA, Self.cookieBLax, Self.cookieBNone]
        let httpOnlyThroughStore = ours.allSatisfy { name in all.contains { $0.name == name && $0.isHTTPOnly } }

        let copySession = Self.ephemeralSession(delegate: nil)
        defer { copySession.session.invalidateAndCancel() }
        let withoutCookies = await Self.fetchJSON(copySession.session, Self.url(config.httpB, "/spike/whoami?tag=c-none"))
        for cookie in copied { copySession.storage?.setCookie(cookie) }
        let storageHoldsCopies = (copySession.storage?.cookies(for: target) ?? []).map(\.name).sorted() == copiedNames
        let withCopies = await Self.fetchJSON(copySession.session, target)
        let namesAtB = withCopies.body["names"] as? [String] ?? []
        let copiedAuthenticated = withCopies.body["authenticated"] as? Bool == true

        // The same, with every cookie of the store copied unfiltered: what the session's own storage sends to B.
        let allSession = Self.ephemeralSession(delegate: nil)
        defer { allSession.session.invalidateAndCancel() }
        for cookie in all { allSession.storage?.setCookie(cookie) }
        let unfiltered = await Self.fetchJSON(allSession.session, Self.url(config.httpB, "/spike/whoami?tag=c-unfiltered"))

        Self.record("fetch-urlsession-copied", [
            "route": "URLSession (ephemeral, own cookie storage) to origin B with the cookies for B's URL copied from WKHTTPCookieStore",
            "to": target.absoluteString,
            "storeCookieCount": all.count, "storeCookies": storeCookies,
            "httpOnlyCookiesThroughGetAllCookies": httpOnlyThroughStore,
            "filter": "domain match, path prefix, secure only for https, not expired",
            "copiedNames": copiedNames, "excludedNames": excludedNames,
            "copiedValuesMatchStoreInMemory": copiedLaxMatches && copiedNoneMatches,
            "sessionStorageIsPrivate": copySession.isPrivate, "sessionStorageHoldsCopies": storageHoldsCopies,
            "withoutCookies": Self.summary(withoutCookies),
            "withCopiedCookies": Self.summary(withCopies),
            "originACookieSentToB": namesAtB.contains(Self.cookieA),
            "allStoreCookiesCopiedUnfiltered": Self.summary(unfiltered),
        ], config)
        #expect(copiedAuthenticated, "URLSession with the copied cookies was not authenticated: \(Self.summary(withCopies))")
        #expect(withoutCookies.body["authenticated"] as? Bool == false, "B answered authenticated without cookies")
        #expect(!namesAtB.contains(Self.cookieA), "origin A's cookie reached B")
        #expect(!copiedNames.contains(Self.cookieA), "the filter copied origin A's cookie for B")
        #expect(httpOnlyThroughStore, "getAllCookies did not return the HttpOnly cookies: \(storeCookies)")
        #expect(copiedLaxMatches, "the copied Lax cookie does not match the value the page logged in with")

        Self.expectQuiet(page)
    }

    // MARK: Self-signed hosts

    @Test("self-signed hosts in the web view: only the pinned (host, port, leaf SHA-256) exception loads", .runLimit(.minutes(2)))
    func webViewTrust() async throws {
        let config = try Config.load()
        let pins = try Pins(config)
        Self.record("tls-pins", ["a": pins.a, "b": pins.b, "c": pins.c,
                                 "exception": ["host": "127.0.0.1", "port": config.tlsA.port ?? 0, "sha256": pins.a]], config)
        let exceptions = TrustExceptions(entries: [TrustException(host: "127.0.0.1", port: config.tlsA.port ?? 0, sha256: pins.a)])
        let e = try #require(URL(string: "https://localhost:\(config.tlsA.port ?? 0)"))

        // Default handling (no exception) first, in a store of its own: A fails, so the exception is what makes it load.
        let plain = try await SpikePage.make(exceptions: .none)
        let defaultA = try await plain.load(Self.url(config.tlsA, "/spike/page?title=default-a"))
        Self.recordLoad("tls-webview/default-a", defaultA, url: config.tlsA, pins: pins, config: config)
        #expect(!defaultA.finished, "A loaded without an exception")
        Self.expectDecisions("default-a", defaultA.challenges, accepted: false)
        Self.expectQuiet(plain)

        let page = try await SpikePage.make(exceptions: exceptions)
        let a = try await page.load(Self.url(config.tlsA, "/spike/page?title=A"))
        Self.recordLoad("tls-webview/a", a, url: config.tlsA, pins: pins, config: config)
        #expect(a.finished, "A did not load with its exception: \(Self.describe(a.error))")
        Self.expectDecisions("a", a.challenges, accepted: true)

        // A's page: its subresource, a same-origin fetch, and no-cors fetches to B, C and D (a network failure rejects
        // a no-cors fetch; anything else resolves opaque), each with the challenges it raised.
        let subresource = try await page.script("return window.__spikeSub || 0")
        var fetches: [String: Any] = ["subresourceLoads": subresource.value ?? NSNull()]
        for (label, url, mode) in [("sameOrigin", Self.url(config.tlsA, "/spike/whoami?tag=tls-a"), "same-origin"),
                                   ("b", Self.url(config.tlsB, "/spike/sub.js"), "no-cors"),
                                   ("c", Self.url(config.tlsC, "/spike/sub.js"), "no-cors"),
                                   ("d", Self.url(config.tlsD, "/spike/sub.js"), "no-cors")] {
            let result = try await page.script(Self.plainFetchScript, ["url": url.absoluteString, "mode": mode])
            var entry = Self.fields(result.value)
            entry["url"] = url.absoluteString
            entry["challenges"] = result.challenges.map { $0.json(pins) }
            fetches[label] = entry
        }
        Self.record("tls-webview/a-page-fetches", fetches, config)
        #expect((subresource.value as? Int ?? 0) >= 1, "A's subresource did not load")
        #expect(Self.fields(fetches["sameOrigin"])["outcome"] as? String == "resolved", "A's same-origin fetch failed: \(fetches)")
        for label in ["b", "c", "d"] {
            #expect(Self.fields(fetches[label])["outcome"] as? String == "rejected", "the fetch from A's page to \(label) did not fail: \(fetches)")
        }

        // B after A succeeded, C (A's host, another port and certificate), D (A's host and certificate, another port),
        // E (A's server and certificate reached as localhost), A again after those failed, then B again.
        for (step, url, expectLoad) in [("b", config.tlsB, false), ("c", config.tlsC, false), ("d", config.tlsD, false),
                                        ("e", e, false), ("a-again", config.tlsA, true), ("b-again", config.tlsB, false)] {
            let load = try await page.load(Self.url(url, "/spike/page?title=\(step)"))
            Self.recordLoad("tls-webview/\(step)", load, url: url, pins: pins, config: config)
            #expect(load.finished == expectLoad, "\(step): loaded \(load.finished), expected \(expectLoad): \(Self.describe(load.error))")
            Self.expectDecisions(step, load.challenges, accepted: expectLoad)
        }
        Self.expectQuiet(page)
    }

    @Test("self-signed hosts through an ephemeral URLSession: the same pinned exception in its delegate", .runLimit(.minutes(1)))
    func sessionTrust() async throws {
        let config = try Config.load()
        let pins = try Pins(config)
        let exceptions = TrustExceptions(entries: [TrustException(host: "127.0.0.1", port: config.tlsA.port ?? 0, sha256: pins.a)])
        let e = try #require(URL(string: "https://localhost:\(config.tlsA.port ?? 0)"))

        let plainDelegate = SessionTrustDelegate(exceptions: .none)
        let plain = Self.ephemeralSession(delegate: plainDelegate)
        defer { plain.session.invalidateAndCancel() }
        let defaultA = await Self.fetchJSON(plain.session, Self.url(config.tlsA, "/spike/page?title=default-a"))
        Self.recordFetch("tls-urlsession/default-a", defaultA, url: config.tlsA, challenges: plainDelegate.challenges, pins: pins, config: config)
        #expect(defaultA.status == nil, "A answered without an exception")
        Self.expectDecisions("default-a", plainDelegate.challenges, accepted: false)

        let delegate = SessionTrustDelegate(exceptions: exceptions)
        let pinned = Self.ephemeralSession(delegate: delegate)
        defer { pinned.session.invalidateAndCancel() }
        for (step, url, expectLoad) in [("a", config.tlsA, true), ("b", config.tlsB, false), ("c", config.tlsC, false),
                                        ("d", config.tlsD, false), ("e", e, false), ("a-again", config.tlsA, true),
                                        ("b-again", config.tlsB, false)] {
            let first = delegate.challenges.count
            let result = await Self.fetchJSON(pinned.session, Self.url(url, "/spike/page?title=\(step)"))
            Self.recordFetch("tls-urlsession/\(step)", result, url: url, challenges: Array(delegate.challenges.dropFirst(first)), pins: pins,
                             config: config)
            let error = Self.describe(result.error)
            #expect((result.status == 200) == expectLoad, "\(step): status \(String(describing: result.status)), expected load \(expectLoad): \(error)")
            Self.expectDecisions(step, Array(delegate.challenges.dropFirst(first)), accepted: expectLoad)
        }
        #expect(pinned.isPrivate && plain.isPrivate, "an ephemeral session used the shared cookie storage")
    }

    // MARK: Configuration from the runner

    /// What the runner passes. Every origin is checked to be loopback (127.0.0.1 or localhost) before any load.
    struct Config: Sendable {
        let httpA: URL, httpB: URL
        let tlsA: URL, tlsB: URL, tlsC: URL, tlsD: URL
        let certA: URL, certB: URL, certC: URL
        /// The cookie values, from the runner. Never printed, interpolated or passed to an expectation macro.
        let cookieA: String, cookieBLax: String, cookieBNone: String

        var secrets: [String] { [cookieA, cookieBLax, cookieBNone] }

        struct Missing: Error, CustomStringConvertible {
            let description: String
        }

        static func load() throws -> Config {
            let environment = ProcessInfo.processInfo.environment
            func origin(_ key: String) throws -> URL {
                guard let url = environment[key].flatMap(URL.init(string:)), let host = url.host, url.port != nil else {
                    throw Missing(description: "\(key) is not set to an origin with a port (run spikes/07-persistence/run-network-checks.zsh)")
                }
                guard host == "127.0.0.1" || host == "localhost" else { throw Missing(description: "\(key) is not a loopback origin") }
                return url
            }
            func file(_ key: String) throws -> URL {
                guard let path = environment[key], FileManager.default.fileExists(atPath: path) else {
                    throw Missing(description: "\(key) does not name a file")
                }
                return URL(fileURLWithPath: path)
            }
            // No expectation macro here: on a failure it would print the value it checked.
            func secret(_ key: String) throws -> String {
                guard let value = environment[key], value.count >= 16, value.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
                    throw Missing(description: "\(key) is not set to a lowercase hex value of 16 or more digits")
                }
                return value
            }
            let config = Config(httpA: try origin("OFFSTAGE_SPIKE_HTTP_A"), httpB: try origin("OFFSTAGE_SPIKE_HTTP_B"),
                                tlsA: try origin("OFFSTAGE_SPIKE_TLS_A"), tlsB: try origin("OFFSTAGE_SPIKE_TLS_B"),
                                tlsC: try origin("OFFSTAGE_SPIKE_TLS_C"), tlsD: try origin("OFFSTAGE_SPIKE_TLS_D"),
                                certA: try file("OFFSTAGE_SPIKE_CERT_A"), certB: try file("OFFSTAGE_SPIKE_CERT_B"),
                                certC: try file("OFFSTAGE_SPIKE_CERT_C"),
                                cookieA: try secret("OFFSTAGE_SPIKE_COOKIE_A"), cookieBLax: try secret("OFFSTAGE_SPIKE_COOKIE_B_LAX"),
                                cookieBNone: try secret("OFFSTAGE_SPIKE_COOKIE_B_NONE"))
            guard Set(config.secrets).count == 3 else { throw Missing(description: "the three cookie values are not distinct") }
            return config
        }
    }

    /// The SHA-256 of each certificate's DER, read from the runner's PEM files (certificates only; the keys are never read).
    struct Pins: Sendable {
        let a: String, b: String, c: String

        init(_ config: Config) throws {
            a = try Self.fingerprint(ofPEM: config.certA)
            b = try Self.fingerprint(ofPEM: config.certB)
            c = try Self.fingerprint(ofPEM: config.certC)
        }

        /// "a", "b" or "c" for a leaf fingerprint seen in a challenge.
        func name(of leaf: String?) -> String {
            guard let leaf else { return "none" }
            switch leaf {
            case a: return "a"
            case b: return "b"
            case c: return "c"
            default: return "unknown"
            }
        }

        static func fingerprint(ofPEM url: URL) throws -> String {
            let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: .newlines)
            guard let begin = lines.firstIndex(of: "-----BEGIN CERTIFICATE-----"),
                  let end = lines[begin...].firstIndex(of: "-----END CERTIFICATE-----"),
                  let der = Data(base64Encoded: lines[(begin + 1)..<end].joined()) else {
                throw Config.Missing(description: "\(url.lastPathComponent) holds no PEM certificate")
            }
            return NetworkChecksTests.sha256Hex(der)
        }
    }

    // MARK: Page scripts (page world)

    static let loginScript = """
        const response = await fetch('/spike/login', {method: 'POST', headers: {'Content-Type': 'application/json'},
                                                      body: JSON.stringify({name, value, sameSite})});
        return response.status;
        """

    static let sameOriginScript = """
        const response = await fetch('/spike/whoami?tag=' + encodeURIComponent(tag));
        const body = await response.json();
        const visible = document.cookie.split(';').map(part => part.trim().split('=')[0]);
        return {status: response.status, authenticated: body.authenticated, valid: body.valid, names: body.names,
                nameVisibleToScript: visible.includes(name)};
        """

    /// A cross-origin fetch with credentials, then the server's record of it, read from the page's own origin.
    static let crossOriginScript = """
        let result;
        try {
            const response = await fetch(url, {mode, credentials: 'include', cache: 'no-store'});
            let body = null;
            if (response.type !== 'opaque') { try { body = await response.json(); } catch (error) { body = null; } }
            result = {outcome: 'resolved', type: response.type, status: response.status,
                      authenticatedInBody: body ? body.authenticated : null, cookieNamesInBody: body ? body.names : null};
        } catch (error) {
            result = {outcome: 'rejected', errorName: String(error && error.name), errorMessage: String(error && error.message)};
        }
        const seen = await fetch('/spike/seen?tag=' + encodeURIComponent(tag), {cache: 'no-store'});
        result.serverSaw = await seen.json();
        return result;
        """

    static let plainFetchScript = """
        try {
            const response = await fetch(url, {mode, cache: 'no-store'});
            return {outcome: 'resolved', type: response.type, status: response.status};
        } catch (error) {
            return {outcome: 'rejected', errorName: String(error && error.name), errorMessage: String(error && error.message)};
        }
        """

    // MARK: Helpers

    static func url(_ origin: URL, _ pathAndQuery: String) -> URL {
        URL(string: pathAndQuery, relativeTo: origin)!.absoluteURL
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func fields(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }

    /// The cookies a fetch tool would send to `url`, from a store's full list: domain match (exact host, or a leading-dot
    /// domain the host ends with), path prefix (RFC 6265 path-match), secure cookies only over https, not expired.
    static func cookies(_ all: [HTTPCookie], for url: URL, now: Date = Date()) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let path = url.path.isEmpty ? "/" : url.path
        let secure = url.scheme?.lowercased() == "https"
        return all.filter { cookie in
            let domain = cookie.domain.lowercased()
            let domainMatches = host == domain || (domain.hasPrefix(".") && (host == String(domain.dropFirst()) || host.hasSuffix(domain)))
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            let pathMatches = path == cookiePath
                || (path.hasPrefix(cookiePath) && (cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).hasPrefix("/")))
            let live = cookie.expiresDate.map { $0 > now } ?? true
            return domainMatches && pathMatches && (secure || !cookie.isSecure) && live
        }
    }

    /// An ephemeral session with its own cookie storage, no credential storage and no cache.
    static func ephemeralSession(delegate: (any URLSessionDelegate)?) -> (session: URLSession, storage: HTTPCookieStorage?, isPrivate: Bool) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let storage = session.configuration.httpCookieStorage
        return (session, storage, storage != nil && storage !== HTTPCookieStorage.shared)
    }

    struct Fetched: @unchecked Sendable {
        let status: Int?
        let body: [String: Any]
        let bodyHasMarker: Bool
        let error: NSError?
    }

    static func fetchJSON(_ session: URLSession, _ url: URL) async -> Fetched {
        do {
            let (data, response) = try await session.data(from: url)
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            let marker = String(data: data, encoding: .utf8)?.contains("id=marker") ?? false
            return Fetched(status: (response as? HTTPURLResponse)?.statusCode, body: body, bodyHasMarker: marker, error: nil)
        } catch {
            return Fetched(status: nil, body: [:], bodyHasMarker: false, error: error as NSError)
        }
    }

    static func summary(_ fetched: Fetched) -> [String: Any] {
        var fields: [String: Any] = ["status": fetched.status ?? NSNull()]
        if let error = fetched.error { fields["error"] = describe(error) }
        for key in ["authenticated", "names", "valid"] where fetched.body[key] != nil { fields[key] = fetched.body[key] }
        return fields
    }

    nonisolated static func describe(_ error: (any Error)?) -> [String: Any] {
        guard let error = error as NSError? else { return [:] }
        var fields: [String: Any] = ["domain": error.domain, "code": error.code, "message": error.localizedDescription]
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            fields["underlyingDomain"] = underlying.domain
            fields["underlyingCode"] = underlying.code
        }
        if let code = error.userInfo["_kCFStreamErrorCodeKey"] as? Int { fields["streamErrorCode"] = code }
        if let domain = error.userInfo["_kCFStreamErrorDomainKey"] as? Int { fields["streamErrorDomain"] = domain }
        fields["peerTrustInError"] = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey] != nil
        return fields
    }

    static func recordLoad(_ check: String, _ load: SpikePage.Load, url: URL, pins: Pins, config: Config) {
        var fields: [String: Any] = ["url": url.absoluteString, "loaded": load.finished,
                                     "challenges": load.challenges.map { $0.json(pins) }]
        if let error = load.error { fields["error"] = describe(error) }
        record(check, fields, config)
    }

    static func recordFetch(_ check: String, _ fetched: Fetched, url: URL, challenges: [ChallengeRecord], pins: Pins, config: Config) {
        var fields: [String: Any] = ["url": url.absoluteString, "loaded": fetched.status == 200, "status": fetched.status ?? NSNull(),
                                     "bodyIsSpikePage": fetched.bodyHasMarker, "challenges": challenges.map { $0.json(pins) }]
        if let error = fetched.error { fields["error"] = describe(error) }
        record(check, fields, config)
    }

    /// One `network-check:` line. A line that holds a cookie value is not printed; the test fails instead.
    static func record(_ check: String, _ fields: [String: Any], _ config: Config) {
        var line = fields
        line["check"] = check
        guard JSONSerialization.isValidJSONObject(line),
              let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else {
            Issue.record("the \(check) line is not JSON")
            return
        }
        if config.secrets.contains(where: { text.contains($0) }) {
            Issue.record("the \(check) line held a cookie value; it was not printed")
            return
        }
        print("network-check: \(text)")
        fflush(stdout)
    }

    /// The mechanism behind a step's outcome: a load asked the delegate (the server closes every HTTPS connection, so no
    /// decision rides on an earlier one), and every answer was the exception for a load that worked and default handling
    /// for one that failed.
    static func expectDecisions(_ step: String, _ challenges: [ChallengeRecord], accepted: Bool) {
        let decisions = challenges.map(\.decision)
        #expect(!decisions.isEmpty, "\(step): no server-trust challenge reached the delegate")
        #expect(decisions.allSatisfy { $0 == (accepted ? "exception" : "default") }, "\(step): decisions \(decisions)")
    }

    static func expectQuiet(_ page: SpikePage) {
        #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
        #expect(!NSApp.isActive, "the test process became active")
        #expect(BeepAttribution.suppressedBeepCount(for: page.webView) == 0, "the page beeped")
        #expect(page.refusedNavigations == 0, "a navigation left loopback")
    }
}

// MARK: - Trust exceptions

/// One approved exception: this host, this port, this leaf certificate (SHA-256 of its DER, lowercase hex).
struct TrustException: Sendable, Equatable {
    let host: String
    let port: Int
    let sha256: String
}

/// What a challenge was answered with, for the record. Fingerprints only, never key material.
struct ChallengeRecord: Sendable {
    let method: String
    let host: String
    let port: Int
    let leafSHA256: String?
    let previousFailures: Int
    /// "exception" (accepted with the server's trust), "default" (WebKit's or the URL loading system's own evaluation),
    /// or "refused" (not server trust: answered as the product answers, never default handling).
    let decision: String

    func json(_ pins: NetworkChecksTests.Pins) -> [String: Any] {
        ["method": method, "host": host, "port": port, "leafSHA256": leafSHA256 ?? NSNull(), "leafCertificate": pins.name(of: leafSHA256),
         "previousFailures": previousFailures, "decision": decision]
    }
}

/// The spike's trust policy: accept a server's trust only when the challenge's host, port and leaf fingerprint all match an
/// exception; otherwise default handling. Decided in process, in the challenge handler; nothing is stored anywhere.
struct TrustExceptions: Sendable {
    let entries: [TrustException]
    static let none = TrustExceptions(entries: [])

    struct Answer {
        let disposition: URLSession.AuthChallengeDisposition
        let credential: URLCredential?
        let record: ChallengeRecord
    }

    func answer(_ challenge: URLAuthenticationChallenge) -> Answer {
        let space = challenge.protectionSpace
        let host = space.host.lowercased()
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust else {
            // Not expected on these servers. Answered as HTTPAuthenticationPolicy does: no credential, no stored-credential
            // or identity lookup.
            let disposition: URLSession.AuthChallengeDisposition =
                space.authenticationMethod == NSURLAuthenticationMethodClientCertificate ? .rejectProtectionSpace : .cancelAuthenticationChallenge
            return Answer(disposition: disposition, credential: nil,
                          record: ChallengeRecord(method: space.authenticationMethod, host: host, port: space.port, leafSHA256: nil,
                                                  previousFailures: challenge.previousFailureCount, decision: "refused"))
        }
        let leaf = Self.leafFingerprint(trust)
        let matched = leaf.map { leaf in entries.contains { $0.host == host && $0.port == space.port && $0.sha256 == leaf } } ?? false
        return Answer(disposition: matched ? .useCredential : .performDefaultHandling, credential: matched ? URLCredential(trust: trust) : nil,
                      record: ChallengeRecord(method: "serverTrust", host: host, port: space.port, leafSHA256: leaf,
                                              previousFailures: challenge.previousFailureCount, decision: matched ? "exception" : "default"))
    }

    /// The leaf is the chain's first certificate.
    static func leafFingerprint(_ trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
        return NetworkChecksTests.sha256Hex(SecCertificateCopyData(leaf) as Data)
    }
}

/// The exceptions in an ephemeral URLSession's delegate (server trust is a session-level challenge).
final class SessionTrustDelegate: NSObject, URLSessionDelegate, Sendable {
    let exceptions: TrustExceptions
    private let log = Mutex<[ChallengeRecord]>([])

    init(exceptions: TrustExceptions) {
        self.exceptions = exceptions
    }

    var challenges: [ChallengeRecord] { log.withLock { $0 } }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let answer = exceptions.answer(challenge)
        log.withLock { $0.append(answer.record) }
        completionHandler(answer.disposition, answer.credential)
    }
}

// MARK: - Hidden page

/// A hidden product web view (`WebViewFactory`: windowless, beep and native popup suppression) on a non-persistent store,
/// fenced to loopback like `ReaderPage`, whose navigation delegate answers server-trust challenges with `TrustExceptions`.
@MainActor
final class SpikePage: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    let exceptions: TrustExceptions
    private(set) var challenges: [ChallengeRecord] = []
    private(set) var refusedNavigations = 0
    private var lastError: NSError?
    private var finish: (@Sendable (Bool) -> Void)?

    struct Load {
        let finished: Bool
        let error: NSError?
        let challenges: [ChallengeRecord]
    }

    private init(webView: WKWebView, exceptions: TrustExceptions) {
        self.webView = webView
        self.exceptions = exceptions
        super.init()
        webView.navigationDelegate = self
    }

    static func make(exceptions: TrustExceptions) async throws -> SpikePage {
        let view = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        return SpikePage(webView: view, exceptions: exceptions)
    }

    func load(_ url: URL, timeout: Duration = .seconds(20)) async throws -> Load {
        lastError = nil
        let first = challenges.count
        defer { finish = nil }
        let finished = try await awaitCallback("spike page load", timeout: timeout) { (done: @escaping @Sendable (Bool) -> Void) in
            finish = done
            webView.load(URLRequest(url: url))
        }
        return Load(finished: finished, error: lastError, challenges: Array(challenges[first...]))
    }

    /// A function body in the page world, and the challenges raised while it ran.
    func script(_ body: String, _ arguments: [String: Any] = [:]) async throws -> (value: Any?, challenges: [ChallengeRecord]) {
        let first = challenges.count
        let value = try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
        return (value, Array(challenges[first...]))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish?(true) }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        lastError = error as NSError
        finish?(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        lastError = error as NSError
        finish?(false)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if ReaderPage.isLoopback(navigationAction.request.url) { return decisionHandler(.allow) }
        refusedNavigations += 1
        decisionHandler(.cancel)
    }

    @objc(webView:didReceiveAuthenticationChallenge:completionHandler:)
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let answer = exceptions.answer(challenge)
        challenges.append(answer.record)
        completionHandler(answer.disposition, answer.credential)
    }
}
