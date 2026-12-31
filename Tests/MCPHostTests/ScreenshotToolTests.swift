import Foundation
import MCP
@testable import MCPTools
import OffstageEngine
import Synchronization
import Testing
@testable import MCPHost

/// The screenshot tool (ofs-5uz.11) through the real registry over a scripted engine: the arguments, the reply (a path
/// and sizes only, never image data), the file in the session's spill folder, a missing or failing spill folder, and the
/// failures in the tool's words.
@Suite("screenshot tool")
struct ScreenshotToolTests {
    private static let address = URL(string: "https://a.test/shot")!
    private let page = PageEngine.Page(url: ScreenshotToolTests.address, title: "Shot", text: "hello")

    /// A small PNG-like payload: the contract writes bytes as given, so any bytes do; these start with PNG's signature
    /// and hold a NUL and bytes over 0x7F, so any trace of them in the text would show.
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0xFF, 0x10, 0x7F, 0x80, 0x41, 0x42, 0x43])

    static func shot(_ change: (inout Screenshot) -> Void = { _ in }) -> Screenshot {
        var shot = Screenshot(png: png, pixelWidth: 1280, pixelHeight: 800, area: ScreenshotRect(x: 0, y: 0, width: 1280, height: 800),
                              viewport: ScreenshotRect(x: 0, y: 0, width: 1280, height: 800))
        change(&shot)
        return shot
    }

    private struct Rig {
        let engine = PageEngine()
        let registry: SessionRegistry
        let caller: CallerIdentity

        init() {
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            let attachment = ledger.attach(.fake(session: "claude-shot", reconnect: false, profile: "default"))
            caller = CallerIdentity(claudeSessionID: "claude-shot", projectDirectory: "/work", connectionID: attachment.connectionID)
        }

        func screenshot(_ arguments: [String: Value]) async throws -> ToolReply {
            try await ScreenshotTool(engine: engine, tabs: registry).run(ToolCall(tool: .screenshot, arguments: arguments, caller: caller))
        }

        /// The call as the agent sees it: through the router and the contract handler.
        func rendered(_ arguments: [String: Value], store: (any SpillStoring)?) async throws -> CallTool.Result {
            let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                              contract: ResponseContract(redaction: RedactionSet(), spillStore: store))
            return try await handler.handle(ToolCall(tool: .screenshot, arguments: arguments, caller: caller))
        }

        func open() async throws {
            _ = try await NavigateTool(engine: engine, tabs: registry)
                .run(ToolCall(tool: .navigate, arguments: ["url": .string(ScreenshotToolTests.address.absoluteString)], caller: caller))
        }
    }

    /// Files kept in memory, named as the state folder's store names them (its own tests are in ToolSpillTests).
    final class KeptFiles: SpillStoring, Sendable {
        struct File: Equatable { var data: Data; var session: String; var label: String; var fileExtension: String }
        private let saved = Mutex<[File]>([])
        var files: [File] { saved.withLock { $0 } }

        func spill(_ text: String, session: String, label: String) throws -> SpillRecord {
            SpillRecord(path: "/spill/\(session)/\(label).txt", characters: text.unicodeScalars.count, bytes: text.utf8.count)
        }

        func saveFile(_ data: Data, session: String, label: String, fileExtension: String) throws -> SpillRecord {
            let count = saved.withLock { files in
                files.append(File(data: data, session: session, label: label, fileExtension: fileExtension))
                return files.count
            }
            return SpillRecord(path: "/state/spill/\(session)/\(label)-\(count).\(fileExtension)", characters: 0, bytes: data.count)
        }
    }

    /// A spill store whose file writes fail, as a full or read-only state folder would.
    private struct FailingFiles: SpillStoring {
        struct Full: Error, CustomStringConvertible { var description: String { "the disk is full" } }
        func spill(_ text: String, session: String, label: String) throws -> SpillRecord { throw Full() }
        func saveFile(_ data: Data, session: String, label: String, fileExtension: String) throws -> SpillRecord { throw Full() }
    }

    /// A store that keeps text only: the protocol's default `saveFile`.
    private struct TextOnly: SpillStoring {
        func spill(_ text: String, session: String, label: String) throws -> SpillRecord {
            SpillRecord(path: "/spill/x.txt", characters: text.count, bytes: text.utf8.count)
        }
    }

    private static func text(of result: CallTool.Result) -> String {
        result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
    }

    /// Every content item is text (no image block), and none carries the PNG as base64.
    private static func expectNoImageData(_ result: CallTool.Result, sourceLocation: SourceLocation = #_sourceLocation) {
        for item in result.content {
            guard case .text(let text, _, _) = item else {
                Issue.record("a content item that is not text: \(item)", sourceLocation: sourceLocation)
                continue
            }
            #expect(!text.contains(png.base64EncodedString()), sourceLocation: sourceLocation)
            #expect(!text.contains("iVBORw0KGgo"), "PNG base64 signature", sourceLocation: sourceLocation)
            #expect(!text.contains("data:image"), sourceLocation: sourceLocation)
            #expect(!text.unicodeScalars.contains("\u{0}"), sourceLocation: sourceLocation)
        }
    }

    // MARK: The reply

    @Test("the viewport reply is the outcome, the file in the session's spill folder and the sizes: no image data; the store gets the bytes")
    func viewportReply() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        await rig.engine.answerScreenshot(with: .success(Self.shot()))
        let store = KeptFiles()

        let result = try await rig.rendered([:], store: store)
        let text = Self.text(of: result)
        let lines = text.components(separatedBy: "\n")

        #expect(result.isError != true)
        #expect(lines == ["Took a screenshot of the viewport (1280x800 CSS pixels) and saved it as a PNG.",
                          "file: /state/spill/claude-shot/screenshot-1.png",
                          "size: 1280x800 pixels, \(Self.png.count) bytes"], "\(lines)")
        #expect(store.files == [KeptFiles.File(data: Self.png, session: "claude-shot", label: "screenshot", fileExtension: "png")])
        #expect(!text.contains("<untrusted-page-content>"), "nothing from the page")
        Self.expectNoImageData(result)
        let call = try #require(await rig.engine.screenshots.last)
        #expect(call.target == .viewport)
        #expect(call.timeout == ScreenshotTool.timeout)
    }

    @Test("an element reply names the ref and place, the scroll, the cut, the rendering detour and what may be blank")
    func elementReply() async throws {
        let shot = Self.shot {
            $0.pixelWidth = 160
            $0.pixelHeight = 60
            $0.area = ScreenshotRect(x: 300, y: 370, width: 160, height: 60)
            $0.scrolledIntoView = true
            $0.cutToViewport = true
            $0.possiblyBlank = [ScreenshotGap(kind: .videoWithoutFrame, box: ScreenshotRect(x: 0, y: 0, width: 80, height: 60)),
                                ScreenshotGap(kind: .flatCanvas, box: ScreenshotRect(x: 80, y: 0, width: 80, height: 60))]
            $0.rendering = ScreenshotRendering(videos: 1, capturedLive: true, pageReloaded: true, elapsedMilliseconds: 2_345)
        }
        let reply = ScreenshotTool.reply(for: shot, target: .element(ref: "5_1_361"))
        #expect(reply.outcome == "Took a screenshot of ref 5_1_361 (160x60 CSS pixels at 300,370 in the viewport) and saved it as a PNG.")
        #expect(reply.details.count == 4)
        #expect(reply.details[0] == "Scrolled the element into view first: no part of it was in the viewport. The page can see that scroll.")
        #expect(reply.details[1].hasPrefix("Cut to the viewport: "))
        let renderedLine: String = [
            "The hidden capture held 1 video with no frame (a hidden page loads no video), so the page rendered for ",
            "this capture (in its hidden window, off every display; 2.3 s). Its page was loaded again (the same address; the session's ",
            "logins are kept) to return it to hidden: what it held only in memory is gone, and refs from before are stale, so read the ",
            "page again.",
        ].joined()
        #expect(reply.details[2] == renderedLine)
        let gapsStart: String = [
            "May be blank in the image (CSS pixels from its top-left corner): a video at 0,0 (80x60) had no ",
            "frame to show; a canvas at 80,0 (80x60) came out one flat color.",
        ].joined()
        #expect(reply.details[3].hasPrefix(gapsStart))
        #expect(reply.image?.pixelWidth == 160 && reply.image?.label == "screenshot" && reply.image?.fileExtension == "png")
        #expect(reply.page == nil)

        let kept = ScreenshotTool.renderingLine(ScreenshotRendering(videos: 2, canvases: 1, capturedLive: false,
                                                                    notRenderedReason: "it could not go live (x)",
                                                                    keptViewReason: "the page holds form changes", elapsedMilliseconds: 900))
        let keptLine: String = [
            "The hidden capture held 2 videos with no frame (a hidden page loads no video) and 1 canvas that came out one ",
            "flat color (a hidden page runs no animation frames), and the page could not render for this capture (it could not go ",
            "live (x)), so the image is the hidden one. It is hidden again but kept the view it rendered in, so it will not be ",
            "suspended: the page holds form changes.",
        ].joined()
        #expect(kept == keptLine)
        let many = (0..<10).map { ScreenshotGap(kind: .videoWithoutFrame, box: ScreenshotRect(x: Double($0), y: 0, width: 1, height: 1)) }
        #expect(ScreenshotTool.gapsLine(many)?.contains("; and 2 more.") == true)
        #expect(ScreenshotTool.gapsLine([]) == nil)
    }

    // MARK: Arguments

    @Test("target element needs a ref; a ref with the viewport, an unknown target and a wrong type are refused before the engine")
    func arguments() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        await rig.engine.answerScreenshot(with: .success(Self.shot()))

        _ = try await rig.screenshot(["target": "element", "ref": " 177 "])
        #expect(await rig.engine.screenshots.last?.target == .element(ref: "177"))
        _ = try await rig.screenshot(["target": "viewport"])
        #expect(await rig.engine.screenshots.last?.target == .viewport)

        do {
            _ = try await rig.screenshot(["target": "element"])
            Issue.record("an element screenshot without a ref was not refused")
        } catch let error as EngineError {
            #expect(error == .invalidRequest("an element screenshot needs ref: the element's ref from a snapshot read of the page"))
        }
        for arguments: [String: Value] in [["target": "element", "ref": "  "], ["ref": "177"], ["target": "viewport", "ref": "177"],
                                           ["target": "page"], ["target": 3], ["target": "element", "ref": 5]] {
            await #expect(throws: EngineError.self, "\(arguments)") { try await rig.screenshot(arguments) }
        }
        #expect(await rig.engine.screenshots.count == 2, "a refused call reached the engine")

        let rendered = try await rig.rendered(["target": "element"], store: nil)
        #expect(rendered.isError == true)
        #expect(Self.text(of: rendered).hasPrefix("invalid request: an element screenshot needs ref"))
    }

    // MARK: The spill folder

    @Test("with no spill folder, or a failing one, the reply fails plainly and carries nothing of the image")
    func missingSpillFolder() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        await rig.engine.answerScreenshot(with: .success(Self.shot()))

        for (store, reason) in [(nil, "no spill folder is available"), (FailingFiles() as (any SpillStoring)?, "the disk is full"),
                                (TextOnly(), "this spill store keeps text only")] as [((any SpillStoring)?, String)] {
            let result = try await rig.rendered([:], store: store)
            let lines = Self.text(of: result).components(separatedBy: "\n")
            #expect(result.isError == true)
            #expect(lines == ["The screenshot was taken but could not be saved to a file (\(reason)), so nothing of it is in this reply. "
                + "Try again once the state folder can be written.", "file: none"], "\(lines)")
            Self.expectNoImageData(result)
        }
    }

    // MARK: Failures

    @Test("engine failures in the tool's words: stale and unknown refs as click has them, no box, out of view, the fill lock, a timeout")
    func failures() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        let tab = try #require(try await rig.registry.openTabs(of: rig.caller).first)
        let cases: [(EngineError, String)] = [
            (.staleRef("177", reason: .documentChanged), EngineToolCall.message(for: .staleRef("177", reason: .documentChanged))),
            (.staleRef("999", reason: .unknown), EngineToolCall.message(for: .staleRef("999", reason: .unknown))),
            (.targetRefused("178", reason: .noBox), "No screenshot of ref 178: the element has no visible box (it is not rendered, collapsed, "
                + "or empty), so there is nothing to capture. " + EngineToolCall.hint(forRefusal: .noBox)),
            (.targetRefused("179", reason: .outOfView), "No screenshot of ref 179: no part of the element could be brought into the viewport, "
                + "even after scrolling it into view. " + EngineToolCall.hint(forRefusal: .outOfView)),
            // A fill lock reads exactly as it does for read (ofs-5uz.12).
            (.fillLocked(FillLock(tab: tab)), EngineToolCall.message(for: .fillLocked(FillLock(tab: tab)))),
            (.timedOut(operation: "taking the screenshot"), "The screenshot did not finish within 20 seconds, so nothing was saved. The page "
                + "may be busy; read it to see its state, then try again."),
        ]
        for (error, expected) in cases {
            await rig.engine.answerScreenshot(with: .failure(error))
            let reply = try await rig.screenshot(["target": "element", "ref": "177"])
            #expect(reply.isError)
            #expect(reply.outcome == expected)
            #expect(reply.image == nil)
        }
        #expect(EngineToolCall.message(for: .staleRef("177", reason: .documentChanged)).contains("Read the page again"))
    }
}
