import Foundation
import OffstageEngine
import Testing

/// The requests tool's header rules at the seam (ofs-5uz.35, `RequestHeaders`): which captured headers are secret, how many
/// are kept, which a GET re-fetch sends again, that the descriptions of a header or a request never print a secret value,
/// and that `FetchRules` lets a replayed Authorization header through on a GET only.
@Suite("Request headers")
struct RequestHeadersTests {
    private static let token = "fx-Bearer-Token-0123456789"

    @Test("secret: Authorization, Proxy-Authorization, names with a credential word, and values that read as credentials")
    func secrets() {
        for name in ["Authorization", "proxy-authorization", "X-API-Key", "Ocp-Apim-Subscription-Key", "X-CSRF-Token", "X-XSRF-TOKEN",
                     "X-Session-Id", "X-Goog-AuthUser", "X-Client-Secret", "X-Amz-Security-Token", "X-Password", "X-Credential",
                     "X-Signature", "X-Cookie-Consent", "X-JWT", "X-Bearer"] {
            #expect(RequestHeaders.isSecret(name: name, value: "v"), "\(name)")
        }
        for name in ["Accept", "Accept-Language", "Content-Type", "X-Client-Version", "X-Requested-With", "Referer", "User-Agent"] {
            #expect(!RequestHeaders.isSecret(name: name, value: "application/json"), "\(name)")
        }
        // A value that reads as a credential is secret under any name.
        for value in ["Bearer \(Self.token)", "basic Zng6Zng=", "Token abc123", "NTLM TlRMTVNTUAAB", "AWS4-HMAC-SHA256 Credential=x",
                      "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig"] {
            #expect(RequestHeaders.isSecret(name: "X-Forwarded-Thing", value: value), "\(value)")
        }
        for value in ["Bearer", "text/html, application/json", "en-US,en;q=0.9", "Mozilla/5.0 (Macintosh)", "1.2.3"] {
            #expect(!RequestHeaders.isSecret(name: "X-Forwarded-Thing", value: value), "\(value)")
        }
    }

    @Test("a header's and a request's descriptions and mirrors never print a secret value")
    func descriptions() {
        let secret = RequestHeader(name: "Authorization", value: "Bearer \(Self.token)")
        let plain = RequestHeader(name: "X-Client-Version", value: "1.2.3")
        #expect(secret.isSecret && !plain.isSecret)
        #expect("\(secret)" == "Authorization: [redacted]" && "\(plain)" == "X-Client-Version: 1.2.3")
        for text in [String(describing: secret), String(reflecting: secret), String(describing: [secret]), "\(Mirror(reflecting: secret).children.map(\.value))"] {
            #expect(!text.contains(Self.token), "\(text)")
        }
        let request = FetchRequest(url: URL(string: "https://a.test/api")!, replayedAuthorization: "Bearer \(Self.token)")
        for text in [String(describing: request), String(reflecting: request), String(describing: [request])] {
            #expect(!text.contains(Self.token) && text.contains("[redacted]"), "\(text)")
        }
        #expect(!String(describing: FetchRequest(url: URL(string: "https://a.test/api")!)).contains("[redacted]"))
    }

    @Test("kept: at most 50 headers and 16384 bytes of names and values, in order; the rest are cut")
    func kept() {
        let many = (1...60).map { (name: "X-H\($0)", value: "v") }
        let count = RequestHeaders.kept(many)
        #expect(count.headers.count == 50 && count.cut && count.headers.last?.name == "X-H50")
        let big = [(name: "X-A", value: String(repeating: "a", count: 10_000)), (name: "X-B", value: String(repeating: "b", count: 10_000)),
                   (name: "X-C", value: "c")]
        let bytes = RequestHeaders.kept(big)
        #expect(bytes.headers.map(\.name) == ["X-A", "X-C"] && bytes.cut)
        let few = RequestHeaders.kept([(name: "Accept", value: "*/*")])
        #expect(few.headers == [RequestHeader(name: "Accept", value: "*/*")] && !few.cut)
    }

    @Test("replay: ordinary headers and Authorization; never Cookie, Proxy-Authorization, browser, hop-by-hop, conditional or cache headers")
    func replay() {
        let headers = [
            ("Accept", "application/json"), ("Authorization", "Bearer \(Self.token)"), ("Cookie", "sid=1"), ("Proxy-Authorization", "Basic x"),
            ("User-Agent", "Mozilla/5.0"), ("Referer", "https://a.test/"), ("Origin", "https://a.test"), ("Sec-Fetch-Mode", "cors"),
            ("Priority", "u=3"), ("Upgrade-Insecure-Requests", "1"), ("Connection", "keep-alive, X-Hop"), ("X-Hop", "1"), ("Keep-Alive", "5"),
            ("TE", "trailers"), ("If-None-Match", "\"e1\""), ("If-Modified-Since", "Tue, 01 Dec 2026 00:00:00 GMT"), ("Range", "bytes=0-9"),
            ("Cache-Control", "no-cache"), ("Pragma", "no-cache"), ("Accept-Encoding", "gzip"), ("X-Api-Key", "fx-Api-Key-0123456789"),
            ("X-Client-Version", "1.2.3"), ("Accept-Language", "en-US"), ("X-Bad", "a\nb"), ("Bad Name", "x"),
        ].map { RequestHeader(name: $0.0, value: $0.1) }
        let replay = RequestHeaders.replay(headers)
        #expect(replay.authorization == "Bearer \(Self.token)")
        #expect(replay.headers == [FetchHeader(name: "Accept", value: "application/json"), FetchHeader(name: "X-Api-Key", value: "fx-Api-Key-0123456789"),
                                   FetchHeader(name: "X-Client-Version", value: "1.2.3"), FetchHeader(name: "Accept-Language", value: "en-US")])
        #expect(replay.sent == ["Accept", "Authorization", "X-Api-Key", "X-Client-Version", "Accept-Language"])
        #expect(replay.unsent == ["Cookie", "Proxy-Authorization", "User-Agent", "Referer", "Origin", "Sec-Fetch-Mode", "Priority",
                                  "Upgrade-Insecure-Requests", "Connection", "X-Hop", "Keep-Alive", "TE", "If-None-Match", "If-Modified-Since",
                                  "Range", "Cache-Control", "Pragma", "Accept-Encoding", "X-Bad", "Bad Name"])
        // What is sent passes the fetch rules as one GET.
        #expect(throws: Never.self) {
            try FetchRules.check(FetchRequest(url: URL(string: "https://a.test/api")!, headers: replay.headers,
                                              replayedAuthorization: replay.authorization))
        }
        // A second Authorization header, or none, is not sent.
        let twice = RequestHeaders.replay([RequestHeader(name: "Authorization", value: "Bearer a1234567"),
                                           RequestHeader(name: "authorization", value: "Bearer b1234567")])
        #expect(twice.authorization == "Bearer a1234567" && twice.unsent == ["authorization"])
        #expect(RequestHeaders.replay([]) == RequestHeaders.Replay())
    }

    @Test("replay stays within the fetch rules' byte limit, Authorization counted")
    func replayLimit() {
        let headers = [RequestHeader(name: "Authorization", value: "Bearer " + String(repeating: "t", count: 9_000)),
                       RequestHeader(name: "X-Big", value: String(repeating: "b", count: 9_000)),
                       RequestHeader(name: "X-Small", value: "s")]
        let replay = RequestHeaders.replay(headers)
        #expect(replay.authorization != nil && replay.headers.map(\.name) == ["X-Small"] && replay.unsent == ["X-Big"])
    }

    @Test("FetchRules: a replayed Authorization header goes with a GET only, on one line; an agent's Authorization header is still refused")
    func fetchRules() {
        let url = URL(string: "https://a.test/api")!
        func refusal(_ request: FetchRequest) -> String? {
            do throws(EngineError) {
                try FetchRules.check(request)
                return nil
            } catch {
                guard case .invalidRequest(let message) = error else { return "\(error)" }
                return message
            }
        }
        #expect(refusal(FetchRequest(url: url, replayedAuthorization: "Bearer \(Self.token)")) == nil)
        #expect(refusal(FetchRequest(method: "POST", url: url, replayedAuthorization: "Bearer x"))
            == "only a GET sends a page's Authorization header again, not a POST")
        #expect(refusal(FetchRequest(url: url, replayedAuthorization: "Bearer a\r\nX-Injected: 1"))
            == "the page's Authorization header must be one line to be sent again")
        #expect(refusal(FetchRequest(url: url, replayedAuthorization: "")) == "the page's Authorization header must be one line to be sent again")
        #expect(refusal(FetchRequest(url: url, headers: [FetchHeader(name: "Authorization", value: "Bearer x")]))
            == "the Authorization header is refused: the login comes from the session's cookies, never from the agent")
        let big = FetchRequest(url: url, headers: [FetchHeader(name: "X-Big", value: String(repeating: "b", count: 10_000))],
                               replayedAuthorization: "Bearer " + String(repeating: "t", count: 7_000))
        #expect(refusal(big)?.hasPrefix("the headers are ") == true && refusal(big)?.hasSuffix("over the 16384-byte limit") == true)
    }
}
