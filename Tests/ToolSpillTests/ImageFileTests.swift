import Darwin
import Foundation
import HostShell
import MCP
import MCPTools
import OffstageEngine
import Testing
import ToolSpill

/// The response contract's image rule (ofs-5uz.11, the screenshot) over the state folder's spill store: the image goes to
/// `spill/<session>/screenshot-<ms>-<random>.png` with mode 0600, the reply names it with its sizes and holds nothing of
/// it, names never collide, and a folder that cannot be written fails the reply plainly.
@Suite("Response contract: image files")
struct ImageFileTests {
    private struct FixedRunner: ToolRunning {
        var reply: ToolReply
        func run(_ call: ToolCall) async throws -> ToolReply { reply }
    }

    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0xFF, 0x10, 0x7F, 0x80]) + Data(repeating: 0x5A, count: 3_000)

    private static func scratchState() throws -> StateDirectory {
        let state = StateDirectory(root: FileManager.default.temporaryDirectory.appending(path: "offstage-image-\(UUID().uuidString)"))
        try state.prepare()
        return state
    }

    private static func call(session: String? = "claude-image-1") -> ToolCall {
        ToolCall(tool: .screenshot, arguments: [:], caller: CallerIdentity(claudeSessionID: session, projectDirectory: nil, connectionID: 9))
    }

    private static func text(of result: CallTool.Result) -> String {
        result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
    }

    private static func reply(secret: String? = nil) -> ToolReply {
        ToolReply(outcome: "Took a screenshot of the viewport (1280x800 CSS pixels) and saved it as a PNG." + (secret.map { " \($0)" } ?? ""),
                  image: ReplyImage(data: png, label: "screenshot", contents: "the screenshot", fileExtension: "png",
                                    pixelWidth: 1280, pixelHeight: 800))
    }

    @Test("the image is saved 0600 under spill/<session>/ as screenshot-*.png and the reply holds only its path and sizes")
    func savedAndNamed() async throws {
        let state = try Self.scratchState()
        defer { try? FileManager.default.removeItem(at: state.root) }
        let secret = "s3cret-token"
        let redaction = RedactionSet()
        redaction.register(secret)
        let contract = ResponseContract(redaction: redaction, spillStore: StateSpillStore(state: state))

        let result = try await ContractToolHandler(runner: FixedRunner(reply: Self.reply(secret: secret)), contract: contract).handle(Self.call())
        let lines = Self.text(of: result).components(separatedBy: "\n")
        #expect(result.isError != true)
        #expect(lines.count == 3, "\(lines)")
        #expect(lines[0] == "Took a screenshot of the viewport (1280x800 CSS pixels) and saved it as a PNG. \(RedactionSet.replacement)")
        let path = try #require(lines[1].hasPrefix("file: ") ? String(lines[1].dropFirst(6)) : nil)
        let folder = state.root.appending(path: StateSpillStore.folderName).appending(path: "claude-image-1").path
        #expect(path.hasPrefix(folder + "/screenshot-") && path.hasSuffix(".png"), "\(path)")
        #expect(lines[2] == "size: 1280x800 pixels, \(Self.png.count) bytes")
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Self.png)
        var status = stat()
        #expect(lstat(path, &status) == 0)
        #expect(status.st_mode & 0o777 == 0o600)
        #expect(lstat(folder, &status) == 0)
        #expect(status.st_mode & 0o777 == 0o700)
        #expect(result.content.count == 1, "one text item, no image block")
        #expect(!Self.text(of: result).contains(Self.png.base64EncodedString().prefix(16)))
    }

    @Test("repeated saves and other sessions never share a name; an extension cannot name a path")
    func namesNeverCollide() async throws {
        let state = try Self.scratchState()
        defer { try? FileManager.default.removeItem(at: state.root) }
        let store = StateSpillStore(state: state)
        let contract = ResponseContract(redaction: RedactionSet(), spillStore: store)
        let handler = ContractToolHandler(runner: FixedRunner(reply: Self.reply()), contract: contract)

        var paths: Set<String> = []
        for index in 0..<40 {
            let session = index.isMultiple(of: 2) ? "claude-image-1" : "claude-image-2"
            let text = Self.text(of: try await handler.handle(Self.call(session: session)))
            paths.insert(try #require(text.components(separatedBy: "\n").first { $0.hasPrefix("file: ") }))
        }
        #expect(paths.count == 40)
        #expect(paths.filter { $0.contains("/claude-image-2/screenshot-") }.count == 20)
        let odd = try store.saveFile(Self.png, session: "../x", label: "../screenshot", fileExtension: "../../y/png")
        #expect(odd.path.hasPrefix(state.root.appending(path: "spill/x/screenshot-").path), "\(odd.path)")
        #expect(odd.path.hasSuffix(".ypng"))
    }

    @Test("a spill folder that is not a plain folder fails the reply plainly, with nothing of the image")
    func unwritableFolder() async throws {
        let state = try Self.scratchState()
        defer { try? FileManager.default.removeItem(at: state.root) }
        let spill = state.root.appending(path: StateSpillStore.folderName)
        try FileManager.default.createDirectory(at: spill, withIntermediateDirectories: true)
        let session = spill.appending(path: "claude-image-1")
        try Data("not a folder".utf8).write(to: session)
        let contract = ResponseContract(redaction: RedactionSet(), spillStore: StateSpillStore(state: state))

        let result = try await ContractToolHandler(runner: FixedRunner(reply: Self.reply()), contract: contract).handle(Self.call())
        let lines = Self.text(of: result).components(separatedBy: "\n")
        #expect(result.isError == true)
        #expect(lines == ["The screenshot was taken but could not be saved to a file (\(session.path) is not a plain folder, so nothing "
            + "was written there), so nothing of it is in this reply. Try again once the state folder can be written.", "file: none"],
            "\(lines)")
    }
}
