import Foundation
import MCP
import MCPTools
import OffstageEngine
import Synchronization
import Testing
@testable import MCPHost

/// The upload tool (ofs-xqd.6) through the router and the response contract, over a scripted engine: which files it hands
/// the held chooser, what it refuses before anything reaches the page, and what the reply says.
@Suite("the upload tool")
struct UploadToolTests {
    private static let origin = "http://127.0.0.1:18462"
    private let start = PageEngine.Page(url: URL(string: "\(Self.origin)/upload.html")!, title: "Fixture upload", text: "upload")

    struct Rig {
        let engine = PageEngine()
        let registry: SessionRegistry
        let caller: CallerIdentity
        let router: ToolRouter
        let handler: ContractToolHandler
        let folder: URL

        init(extraUploadRoots: @escaping @Sendable (SessionID) -> [String] = { _ in [] }) throws {
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            folder = try URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "offstage-upload-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let attachment = ledger.attach(.fake(session: "claude-upload", reconnect: false))
            caller = CallerIdentity(claudeSessionID: "claude-upload", projectDirectory: folder.path, connectionID: attachment.connectionID)
            router = ToolRouter.standard(engine: engine, tabs: registry, extraUploadRoots: extraUploadRoots)
            handler = ContractToolHandler(runner: router, contract: ResponseContract(redaction: RedactionSet()))
        }

        func call(_ arguments: [String: Value]) async throws -> ToolReply {
            try await router.run(ToolCall(tool: .upload, arguments: arguments, caller: caller))
        }

        func rendered(_ arguments: [String: Value]) async throws -> (text: String, isError: Bool) {
            let result = try await handler.handle(ToolCall(tool: .upload, arguments: arguments, caller: caller))
            let text = result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
            return (text, result.isError ?? false)
        }

        func tab() async throws -> TabID { try await registry.resolveTab(for: caller, requested: nil).tab }

        func file(_ name: String, _ text: String = "evidence") throws -> String {
            let url = folder.appending(path: name)
            try Data(text.utf8).write(to: url)
            return url.path
        }
    }

    private func chooser(_ id: Int, on tab: TabID, multiple: Bool = false, folder: Bool = false) -> HeldFileChooser {
        HeldFileChooser(id: id, tab: tab, request: FileChooserRequest(allowsMultipleSelection: multiple, allowsDirectories: folder,
                                                                      acceptedTypes: [".pdf"]),
                        origin: Self.origin, isMainFrame: true)
    }

    private func makeRig(holding make: ((TabID) -> HeldFileChooser)? = nil,
                         extraUploadRoots: @escaping @Sendable (SessionID) -> [String] = { _ in [] }) async throws -> (Rig, TabID) {
        let rig = try Rig(extraUploadRoots: extraUploadRoots)
        await rig.engine.serve(start)
        _ = try await rig.call_navigate(start.url)
        let tab = try await rig.tab()
        if let make { await rig.engine.hold(make(tab)) }
        return (rig, tab)
    }

    @Test("a held chooser is answered with the files, settles like every action, and the reply names the files, not the page's words")
    func answersHeldChooser() async throws {
        let (rig, tab) = try await makeRig { chooser(1, on: $0) }
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let path = try rig.file("statement.pdf")
        let settlesBefore = await rig.engine.settles.count
        let reply = try await rig.call(["paths": [.string(path)]])
        #expect(!reply.isError, "\(reply)")
        #expect(reply.outcome.contains("Gave the page's file chooser 1 file: statement.pdf."), "\(reply.outcome)")
        let answers = await rig.engine.chooserAnswers
        #expect(answers.count == 1 && answers[0].files.map(\.lastPathComponent) == ["statement.pdf"])
        let settles = await rig.engine.settles.count
        #expect(settles == settlesBefore + 1, "settled once")
        #expect(try await rig.engine.openFileChoosers(in: tab).isEmpty)
    }

    @Test("the extra folders are asked for the caller's own engine session, the one its tab is in, so the app can give that session's downloads folder and no other")
    func extraRootsForOwnSession() async throws {
        let asked = AskedSessions()
        let (rig, _) = try await makeRig(holding: { chooser(1, on: $0) }, extraUploadRoots: { asked.add($0) })
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let reply = try await rig.call(["paths": [.string(try rig.file("a.txt"))]])
        #expect(!reply.isError, "\(reply)")
        let own = try await rig.registry.engineSession(for: rig.caller)
        #expect(asked.sessions == [own])
    }

    @Test("a target clicks the element first and answers the chooser the click opened, in one call")
    func targetOpensChooser() async throws {
        let (rig, tab) = try await makeRig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        await rig.engine.script([.init(result: .success(ActionOutcome(summary: nil)), opensChooser: chooser(4, on: tab))])
        let path = try rig.file("a.txt")
        let reply = try await rig.call(["text": "Choose file", "paths": [.string(path)]])
        #expect(!reply.isError, "\(reply)")
        let performs = await rig.engine.performs.count, answered = await rig.engine.chooserAnswers.count
        #expect(performs == 1 && answered == 1)
        #expect(reply.outcome.contains("Gave the page's file chooser 1 file: a.txt."), "\(reply.outcome)")
    }

    @Test("a target cancels a chooser still held first, so the files go to the input that was clicked")
    func targetCancelsOldChooser() async throws {
        let (rig, tab) = try await makeRig { chooser(1, on: $0) }
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        await rig.engine.script([.init(result: .success(ActionOutcome(summary: nil)), opensChooser: chooser(2, on: tab, multiple: true))])
        let reply = try await rig.call(["text": "Other input", "paths": [.string(try rig.file("a.txt")), .string(try rig.file("b.txt"))]])
        #expect(!reply.isError && reply.outcome.contains("2 files"), "\(reply.outcome)")
        let answers = await rig.engine.chooserAnswers
        #expect(answers.count == 2 && answers[0].files.isEmpty && answers[1].files.count == 2, "the old chooser was canceled, the new one answered: \(answers)")
    }

    @Test("a target that opens no chooser says so and sends nothing")
    func targetOpensNothing() async throws {
        let (rig, _) = try await makeRig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        await rig.engine.script([.init(result: .success(ActionOutcome(summary: nil)))])
        let path = try rig.file("a.txt")
        let reply = try await rig.call(["text": "Not an input", "paths": [.string(path)]])
        #expect(reply.isError && reply.outcome.contains("opened no file chooser"), "\(reply.outcome)")
        let answered = await rig.engine.chooserAnswers
        #expect(answered.isEmpty)
    }

    @Test("with no chooser held and no target, the call is an error that says how to open one")
    func nothingHeld() async throws {
        let (rig, _) = try await makeRig()
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let reply = try await rig.call(["paths": [.string(try rig.file("a.txt"))]])
        #expect(reply.isError && reply.outcome.hasPrefix("No file chooser is open on this tab"), "\(reply.outcome)")
    }

    @Test("refused files leave the chooser held: several files for a single input, a folder for a file input, a hidden name, a missing file, a path outside the allowed folders")
    func refusals() async throws {
        let (rig, tab) = try await makeRig { chooser(1, on: $0) }
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        let one = try rig.file("one.txt"), two = try rig.file("two.txt"), hidden = try rig.file(".env", "SECRET=1")
        try FileManager.default.createDirectory(at: rig.folder.appending(path: "sub"), withIntermediateDirectories: true)
        let cases: [(paths: [String], says: String)] = [
            ([one, two], "this chooser takes one file, not 2"),
            ([rig.folder.appending(path: "sub").path], "is a folder, and this chooser takes files"),
            ([hidden], "has a hidden part"),
            ([rig.folder.appending(path: "gone.txt").path], "does not exist"),
            (["/etc/hosts"], "outside the folders uploads may come from"),
            ([NSHomeDirectory() + "/Library/Keychains/login.keychain-db"], "Library"),
            ([], "give at least one path"),
        ]
        for (paths, says) in cases {
            let rendered = try await rig.rendered(["paths": .array(paths.map(Value.string))])
            #expect(rendered.isError && rendered.text.contains(says), "\(paths): \(rendered.text)")
        }
        let answered = await rig.engine.chooserAnswers
        #expect(answered.isEmpty, "nothing reached the page")
        #expect(try await rig.engine.openFileChoosers(in: tab).count == 1, "the chooser is still held")
    }

    @Test("a chooser with multiple takes several files; a folder chooser takes one folder")
    func multipleAndFolder() async throws {
        let (multipleRig, _) = try await makeRig { chooser(1, on: $0, multiple: true) }
        defer { try? FileManager.default.removeItem(at: multipleRig.folder) }
        let reply = try await multipleRig.call(["paths": [.string(try multipleRig.file("a.txt")), .string(try multipleRig.file("b.txt"))]])
        #expect(reply.outcome.contains("2 files: a.txt, b.txt"), "\(reply.outcome)")

        let (folderRig, _) = try await makeRig { chooser(2, on: $0, folder: true) }
        defer { try? FileManager.default.removeItem(at: folderRig.folder) }
        let folder = folderRig.folder.appending(path: "photos")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appending(path: "p.png"))
        let ok = try await folderRig.call(["paths": [.string(folder.path)]])
        #expect(ok.outcome.contains("the folder photos"), "\(ok.outcome)")
    }

    @Test("a malformed paths argument is an invalid request that names the fix")
    func malformedPaths() async throws {
        let (rig, _) = try await makeRig { chooser(1, on: $0) }
        defer { try? FileManager.default.removeItem(at: rig.folder) }
        await #expect(throws: EngineError.self) { try await rig.call([:]) }
        await #expect(throws: EngineError.self) { try await rig.call(["paths": "a.txt"]) }
        await #expect(throws: EngineError.self) { try await rig.call(["paths": [1]]) }
    }

    @Test("held choosers and ones that ended are said in the next reply, with the page's origin and accepted types only in the untrusted block")
    func noticeWording() {
        let held = HeldFileChooser(id: 3, tab: TabID("tab-1"), request: FileChooserRequest(allowsMultipleSelection: true, acceptedTypes: ["image/png", ".pdf"]),
                                   origin: "https://a.test", isMainFrame: false)
        let lines = PageNoticeText.notices(for: PageNotices(openFileChoosers: [held], events: [.fileChooserDismissed(held, .navigated)]),
                                           actingOn: TabID("tab-1"))
        #expect(lines.count == 2)
        #expect(lines[0].line.hasPrefix("File chooser 3: the page on this tab is asking to choose files (several at once) (from a frame inside the page). Offstage shows no panel"), "\(lines[0].line)")
        #expect(lines[0].line.contains("upload tool") && !lines[0].line.contains("a.test") && !lines[0].line.contains("png"))
        #expect(lines[0].pageText == "file chooser 3 from https://a.test, accepts image/png, .pdf")
        #expect(lines[1].line == "File chooser 3: the page's request to choose files (several at once) was canceled because the page loaded a new page; the page got no file.")
    }
}

/// The sessions the upload tool asked its extra folders for.
private final class AskedSessions: Sendable {
    private let asked = Mutex<[SessionID]>([])
    var sessions: [SessionID] { asked.withLock { $0 } }
    func add(_ session: SessionID) -> [String] {
        asked.withLock { $0.append(session) }
        return []
    }
}

extension UploadToolTests.Rig {
    func call_navigate(_ url: URL) async throws -> ToolReply {
        try await router.run(ToolCall(tool: .navigate, arguments: ["url": .string(url.absoluteString)], caller: caller))
    }
}
