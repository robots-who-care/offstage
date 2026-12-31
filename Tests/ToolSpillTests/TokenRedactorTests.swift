import Foundation
import HostShell
import MCP
import MCPTools
import OffstageEngine
import Testing
import ToolSpill

/// ofs-5uz.8: token values in URLs and JSON fields become placeholders in replies and spill files, and nothing else changes.
@Suite("Token redaction")
struct TokenRedactorTests {
    private static let p = RedactionSet.replacement
    private static let caller = CallerIdentity(claudeSessionID: "claude-session-5", projectDirectory: nil, connectionID: 4)

    /// (input, expected) pairs: every token value is replaced, every other character is kept.
    private static let corpus: [(String, String)] = [
        ("https://app.test/cb?code=4%2F0AbCd&state=xyz123&client_id=app&lang=en", "https://app.test/cb?code=\(p)&state=\(p)&client_id=app&lang=en"),
        ("https://app.test/cb#access_token=eyJhbGciOi.abc.def&token_type=bearer&expires_in=3600&id_token=aa.bb.cc",
         "https://app.test/cb#access_token=\(p)&token_type=bearer&expires_in=3600&id_token=\(p)"),
        ("https://s3.test/f?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIA%2F2026%2Fus%2Fs3&X-Amz-Date=20261230T000000Z&X-Amz-Signature=0123abcd",
         "https://s3.test/f?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=\(p)&X-Amz-Date=20261230T000000Z&X-Amz-Signature=\(p)"),
        ("https://x.test/a?SIG=abc&api_key=k-1&client_secret=s&password=hunter2&refresh_token=r&session=s1&token=t&client_id=c",
         "https://x.test/a?SIG=\(p)&api_key=\(p)&client_secret=\(p)&password=\(p)&refresh_token=\(p)&session=\(p)&token=\(p)&client_id=c"),
        ("https://x.test/a?x=1&amp;code=abcdefghijklmnop&amp;y=2", "https://x.test/a?x=1&amp;code=\(p)&amp;y=2"),
        ("[Sign in](https://x.test/o?code=abcdefghijklmnopq&page=2) and [more](https://x.test/?q=1)", "[Sign in](https://x.test/o?code=\(p)&page=2) and [more](https://x.test/?q=1)"),
        ("{\"access_token\":\"abc.def\",\"token_type\":\"Bearer\",\"expires_in\":3600,\"refresh_token\":\"r-1\"}",
         "{\"access_token\":\"\(p)\",\"token_type\":\"Bearer\",\"expires_in\":3600,\"refresh_token\":\"\(p)\"}"),
        ("{\n  \"id_token\": \"a.b.c\",\n  \"client_secret\" : \"q\\\"uote\",\n  \"password\": 12345,\n  \"api_key\": \"\"\n}",
         "{\n  \"id_token\": \"\(p)\",\n  \"client_secret\" : \"\(p)\",\n  \"password\": \"\(p)\",\n  \"api_key\": \"\"\n}"),
        ("{\"accessToken\":\"x\",\"Authorization\":\"Bearer abcdefghijkl\",\"apiKey\":\"k\"}",
         "{\"accessToken\":\"\(p)\",\"Authorization\":\"\(p)\",\"apiKey\":\"\(p)\"}"),
        ("{\"body\":\"{\\\"access_token\\\":\\\"abc\\\",\\\"ok\\\":true}\"}", "{\"body\":\"{\\\"access_token\\\":\\\"\(p)\\\",\\\"ok\\\":true}\"}"),
        ("https://u:pw0rd@host.test/path", "https://u:\(p)@host.test/path"),
        ("Authorization: Bearer abc.def.ghi", "Authorization: Bearer \(p)"),
        ("sent Bearer eyJhbGciOiJIUzI1NiJ9 to the server", "sent Bearer \(p) to the server"),
    ]

    /// Text that must come through unchanged.
    private static let untouched = [
        "https://news.test/story?id=7&page=2&sort=new#comments",
        "https://x.test/a?codes=1&mystate=2&tokenizer=3&code=",
        "https://x.test/a?state=open&code=US&session=docs", "offstage://reveal?session=docs",
        "Bearer authentication is described below", "Authorization: required for this endpoint",
        "{\"error\":{\"code\":401,\"state\":\"open\"},\"status\":\"ok\",\"user\":\"ann\"}",
        "{\"token\":\"\",\"password\":null,\"keyboard\":\"k\"}",
        "Basic configuration of the router is on the next page; the code= sign is plain prose, state=fine",
        "email me at ann@host.test; https://host.test:8080/x",
    ]

    @Test("every token value in the corpus is replaced and nothing else changes")
    func corpus() {
        for (input, expected) in Self.corpus {
            #expect(TokenRedactor.redact(input) == expected, "input: \(input)")
            #expect(TokenRedactor.redact(expected) == expected, "twice: \(input)")
        }
    }

    @Test("text without tokens is unchanged")
    func untouched() {
        for text in Self.untouched { #expect(TokenRedactor.redact(text) == text, "text: \(text)") }
    }

    @Test("the real values appear nowhere in a rendered reply or its spill file")
    func replyAndSpill() throws {
        let state = StateDirectory(root: FileManager.default.temporaryDirectory.appending(path: "offstage-token-\(UUID().uuidString)"))
        try state.prepare()
        let contract = ResponseContract(redaction: RedactionSet(), spillStore: StateSpillStore(state: state))
        let secrets = ["4%2F0AbCd", "eyJhbGciOi.abc.def", "hunter2-body", "SIGVALUE9", "link-code-77-longer-value"]
        let longBody = "{\"access_token\":\"eyJhbGciOi.abc.def\",\"filler\":\"" + String(repeating: "x", count: 9_000) + "\"}"
        let reply = ToolReply(
            outcome: "Opened https://app.test/cb?code=4%2F0AbCd&state=s1&client_id=app.",
            page: PageContent(url: "https://app.test/cb?code=4%2F0AbCd&state=s1#access_token=eyJhbGciOi.abc.def", title: "Signed in",
                              body: longBody),
            details: ["link https://app.test/l?code=link-code-77-longer-value&sig=SIGVALUE9", "{\"password\":\"hunter2-body\"}"],
            attachment: ReplyAttachment(text: "- link \"Go\" /url: https://app.test/l?code=link-code-77-longer-value [ref=2]\n", label: "read-snapshot",
                                        contents: "the full snapshot", inlineItems: "interactive elements in view"))
        let result = contract.render(reply, tool: .read, caller: Self.caller)
        var seen = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
        let spill = state.root.appending(path: "spill/claude-session-5")
        for file in try FileManager.default.contentsOfDirectory(atPath: spill.path) {
            seen += try String(contentsOfFile: spill.appending(path: file).path, encoding: .utf8)
        }
        for secret in secrets { #expect(!seen.contains(secret), "leaked: \(secret)") }
        #expect(seen.contains("code=\(Self.p)") && seen.contains("state=\(Self.p)") && seen.contains("access_token=\(Self.p)"))
        #expect(seen.contains("https://app.test/l?code=\(Self.p)"))
    }
}
