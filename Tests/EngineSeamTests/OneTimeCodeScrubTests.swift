import Foundation
import OffstageEngine
import Testing

/// What a read let through a fill lock after a one-time code that did not take is scrubbed of (ofs-fwl, `OneTimeCodeScrub`):
/// every run of three or more of a code's characters, in the text, the title and a snapshot's lines, never a ref.
@Suite("One-time code scrub")
struct OneTimeCodeScrubTests {
    private static let code = "482917"

    @Test("every run of three or more of the code's characters is replaced, overlapping and touching runs as one; shorter runs stay")
    func runs() throws {
        let scrub = try #require(OneTimeCodeScrub(codes: [Self.code]))
        #expect(scrub.scrub("The code 482917 is wrong") == "The code [redacted] is wrong")
        #expect(scrub.scrub("kept 482, then 917") == "kept [redacted], then [redacted]")
        #expect(scrub.scrub("2917 and 8291") == "[redacted] and [redacted]")
        #expect(scrub.scrub("48 29 17: two at a time stay") == "48 29 17: two at a time stay")
        #expect(scrub.scrub("482917482917") == "[redacted]", "runs that touch become one span")
        #expect(scrub.scrub("no digits here") == "no digits here")
        #expect(scrub.scrub("") == "")
        #expect(!scrub.scrub("x482917y").contains("917") && !scrub.scrub("x482917y").contains("482"))
    }

    @Test("a code of three characters or fewer is scrubbed whole; no code at all gives no scrub")
    func shortCodes() throws {
        let scrub = try #require(OneTimeCodeScrub(codes: ["", "12"]))
        #expect(scrub.scrub("a 12 b 1 c") == "a [redacted] b 1 c")
        #expect(OneTimeCodeScrub(codes: []) == nil)
        #expect(OneTimeCodeScrub(codes: [""]) == nil)
    }

    @Test("several codes are scrubbed together")
    func severalCodes() throws {
        let scrub = try #require(OneTimeCodeScrub(codes: [Self.code, "105533"]))
        #expect(scrub.scrub("482 then 553") == "[redacted] then [redacted]")
    }

    @Test("a snapshot keeps its refs and states; names, text, link targets, options and the rendered text are scrubbed")
    func snapshot() throws {
        let scrub = try #require(OneTimeCodeScrub(codes: [Self.code]))
        let lines = [
            PageSnapshot.Line(depth: 0, role: "textbox", name: "Code 482", ref: "829", states: ["level=917"]),
            PageSnapshot.Line.text("fx-code-stuck: 482 is not a whole code", depth: 0),
            PageSnapshot.Line(depth: 0, role: "link", name: "Resend", ref: "s1x2.917", url: "/resend?last=2917"),
            PageSnapshot.Line(depth: 0, role: "combobox", name: "Method", ref: "4829",
                              options: [SelectOption(label: "SMS to 917", value: "sms-482917")]),
        ]
        let body = "- textbox \"Code 482\" [ref=829] [level=917]\n- text: fx-code-stuck: 482 is not a whole code\n"
            + "- link \"Resend\" [ref=s1x2.917] -> /resend?last=2917\n- combobox \"Method\" [ref=4829]"
        let content = PageContent(url: URL(string: "http://localhost/totp?try=482"), title: "Verify 917",
                                  body: body, snapshot: PageSnapshot(lines: lines, frames: [], viewport: .init(x: 0, y: 0, width: 800, height: 600)),
                                  readAgainAfterNavigation: true)
        let scrubbed = scrub.scrub(content)
        let out = try #require(scrubbed.snapshot?.lines)
        #expect(out.map(\.ref) == ["829", nil, "s1x2.917", "4829"], "refs are Offstage's own and stay")
        #expect(out[0].name == "Code [redacted]" && out[0].states == ["level=917"])
        #expect(out[1].inline == "fx-code-stuck: [redacted] is not a whole code")
        #expect(out[2].url == "/resend?last=[redacted]")
        #expect(out[3].options == [SelectOption(label: "SMS to [redacted]", value: "sms-[redacted]")])
        #expect(scrubbed.title == "Verify [redacted]")
        #expect(scrubbed.url == content.url, "the address is left to the redaction set")
        #expect(scrubbed.readAgainAfterNavigation)
        #expect(scrubbed.body == "- textbox \"Code [redacted]\" [ref=829] [level=[redacted]]\n- text: fx-code-stuck: [redacted] is not a whole code\n"
            + "- link \"Resend\" [ref=s1x2.917] -> /resend?last=[redacted]\n- combobox \"Method\" [ref=4829]")
        let text = scrub.scrub(PageContent(url: nil, title: nil, body: "fx [ref=482917] 482917"))
        #expect(text.body == "fx [ref=[redacted]] [redacted]", "a text read has no refs, so nothing in it is kept")
    }
}
