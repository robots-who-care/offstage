import Foundation
import HostShell
import MCP
import MCPTools
import OffstageEngine
import Testing
import ToolSpill

/// Rule 4 of the response contract (ofs-vhe.6): an attachment is saved to the session's spill folder on every call,
/// the reply names it, and the inline body is cut at whole lines to keep the whole reply within the limit.
@Suite("Response contract attachments")
struct AttachmentTests {
    private static let caller = CallerIdentity(claudeSessionID: "claude-session-9", projectDirectory: nil, connectionID: 3)

    private func state() throws -> StateDirectory {
        let state = StateDirectory(root: FileManager.default.temporaryDirectory.appending(path: "offstage-attachment-\(UUID().uuidString)"))
        try state.prepare()
        return state
    }

    private func reply(body: String, attachment: String = "# header\n- link \"Home\" [ref=12]\n", details: [String] = []) -> ToolReply {
        ToolReply(outcome: "Read the page as a snapshot.", page: PageContent(url: "https://a.test/", title: "A", body: body),
                  details: details,
                  attachment: ReplyAttachment(text: attachment, label: "read-snapshot", contents: "the full snapshot",
                                              inlineItems: "interactive elements in view"))
    }

    private func render(_ reply: ToolReply, _ contract: ResponseContract) -> (text: String, isError: Bool) {
        let result = contract.render(reply, tool: .read, caller: Self.caller)
        let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
        return (text, result.isError == true)
    }

    @Test("a small attachment is still saved, 0600 in the session folder, and the body stays inline")
    func savedEveryTime() throws {
        let state = try state()
        let contract = ResponseContract(redaction: RedactionSet(), spillStore: StateSpillStore(state: state))
        let (text, isError) = render(reply(body: "- link \"Home\" [ref=12]", details: ["omitted inline: 0 interactive elements outside the viewport"]), contract)

        #expect(!isError)
        let lines = text.components(separatedBy: "\n")
        #expect(lines[0] == "Read the page as a snapshot.")
        #expect(lines[1] == "omitted inline: 0 interactive elements outside the viewport")
        let path = try #require(lines.first { $0.hasPrefix("file: ") }.map { String($0.dropFirst(6)) })
        #expect(path.hasPrefix(state.root.appending(path: "spill/claude-session-9/read-snapshot-").path))
        #expect(try String(contentsOfFile: path, encoding: .utf8) == "# header\n- link \"Home\" [ref=12]\n")
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        #expect(lines.contains("size: 32 characters, 32 bytes"))
        #expect(lines.suffix(3) == ["", "- link \"Home\" [ref=12]", "</untrusted-page-content>"])
        #expect(!text.contains("spilled:") && !text.contains("cut:"))
    }

    @Test("registered secrets are redacted in the file and the details")
    func redacted() throws {
        let state = try state()
        let redaction = RedactionSet()
        redaction.register("tok-9f8e7d")
        let contract = ResponseContract(redaction: redaction, spillStore: StateSpillStore(state: state))
        let (text, _) = render(reply(body: "- textbox \"tok-9f8e7d\" [ref=3]", attachment: "- textbox \"tok-9f8e7d\" [ref=3]\n",
                                     details: ["about tok-9f8e7d"]), contract)
        let path = try #require(text.components(separatedBy: "\n").first { $0.hasPrefix("file: ") }.map { String($0.dropFirst(6)) })
        #expect(!text.contains("tok-9f8e7d"))
        #expect(!(try String(contentsOfFile: path, encoding: .utf8)).contains("tok-9f8e7d"))
    }

    @Test("a body that would pass the limit is cut at whole lines, never spilled, and the reply stays within it")
    func cutAtWholeLines() throws {
        let state = try state()
        let contract = ResponseContract(redaction: RedactionSet(), spillStore: StateSpillStore(state: state))
        let body = (0..<900).map { "- button \"Button number \($0)\" [ref=\($0)]" }
        let (text, isError) = render(reply(body: body.joined(separator: "\n")), contract)

        #expect(!isError)
        #expect(text.unicodeScalars.count <= 8_000 && text.unicodeScalars.count > 7_900, "\(text.unicodeScalars.count)")
        let lines = text.components(separatedBy: "\n")
        let kept = lines.filter { $0.hasPrefix("- button") }
        #expect(kept == Array(body.prefix(kept.count)))
        #expect(lines.contains("cut: only the first \(kept.count) of 900 interactive elements in view are listed, to keep this reply within 8000 characters; every one is in the file"))
        #expect(!text.contains("spilled:") && !text.contains("First 1000 characters"))
    }

    @Test("the limit is the contract's: a smaller one cuts sooner")
    func smallerLimit() throws {
        let contract = ResponseContract(spillLimit: 600, redaction: RedactionSet(), spillStore: StateSpillStore(state: try state()))
        let body = (0..<40).map { "- link \"Link \($0)\" [ref=\($0)]" }.joined(separator: "\n")
        let (text, _) = render(reply(body: body), contract)
        #expect(text.unicodeScalars.count <= 600)
        #expect(text.contains("within 600 characters"))
    }

    @Test("without a spill store the reply is an error that says so and keeps its inline body")
    func noStore() {
        let (text, isError) = render(reply(body: "- link \"Home\" [ref=12]"), ResponseContract(redaction: RedactionSet()))
        #expect(isError)
        #expect(text.contains("file: none: the full snapshot could not be saved to a file (no spill folder is available)"))
        #expect(text.contains("- link \"Home\" [ref=12]"))
    }
}
