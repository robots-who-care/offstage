import Foundation
import MCP
@testable import MCPTools
import OffstageEngine
import Testing
@testable import MCPHost

/// The pdf tool (ofs-xqd.12) through the real registry over a scripted engine: the arguments, the reply (a path, pages and
/// sizes only, never PDF bytes), the file in the session's spill folder, a failing spill folder, and the failures in the
/// tool's words.
@Suite("pdf tool")
struct PDFToolTests {
    private static let address = URL(string: "https://a.test/doc")!
    private let page = PageEngine.Page(url: PDFToolTests.address, title: "Doc", text: "hello")

    /// Starts like a PDF and holds a NUL and bytes over 0x7F, so any trace of it in the text would show.
    static let pdfBytes = Data("%PDF-1.3\n".utf8) + Data([0x00, 0xFF, 0x10, 0x7F, 0x80, 0x41, 0x42, 0x43])

    static func capture(_ change: (inout PDFCapture) -> Void = { _ in }) -> PDFCapture {
        var capture = PDFCapture(data: pdfBytes, pageCount: 1, pageWidth: 1280, pageHeight: 3050, area: .page)
        change(&capture)
        return capture
    }

    private struct Rig {
        let engine = PageEngine()
        let registry: SessionRegistry
        let caller: CallerIdentity

        init() {
            let ledger = AttachmentLedger()
            registry = SessionRegistry(engine: engine, ledger: ledger)
            let attachment = ledger.attach(.fake(session: "claude-pdf", reconnect: false, profile: "default"))
            caller = CallerIdentity(claudeSessionID: "claude-pdf", projectDirectory: "/work", connectionID: attachment.connectionID)
        }

        func pdf(_ arguments: [String: Value]) async throws -> ToolReply {
            try await PDFTool(engine: engine, tabs: registry).run(ToolCall(tool: .pdf, arguments: arguments, caller: caller))
        }

        func rendered(_ arguments: [String: Value], store: (any SpillStoring)?) async throws -> CallTool.Result {
            let handler = ContractToolHandler(runner: ToolRouter.standard(engine: engine, tabs: registry),
                                              contract: ResponseContract(redaction: RedactionSet(), spillStore: store))
            return try await handler.handle(ToolCall(tool: .pdf, arguments: arguments, caller: caller))
        }

        func open() async throws {
            _ = try await NavigateTool(engine: engine, tabs: registry)
                .run(ToolCall(tool: .navigate, arguments: ["url": .string(PDFToolTests.address.absoluteString)], caller: caller))
        }
    }

    private static func text(of result: CallTool.Result) -> String {
        result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined(separator: "\n")
    }

    @Test("the reply is the outcome, the file in the session's spill folder, and pages, points and bytes: no PDF data")
    func reply() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        await rig.engine.answerPDF(with: .success(Self.capture()))
        let store = ScreenshotToolTests.KeptFiles()

        let result = try await rig.rendered([:], store: store)
        let lines = Self.text(of: result).components(separatedBy: "\n")
        #expect(result.isError != true)
        #expect(lines == ["Made a PDF of the page (1 page, 1280x3050 points) and saved it as a file.",
                          "file: /state/spill/claude-pdf/pdf-1.pdf",
                          "size: 1280x3050 points, 1 page, \(Self.pdfBytes.count) bytes"], "\(lines)")
        #expect(store.files == [ScreenshotToolTests.KeptFiles.File(data: Self.pdfBytes, session: "claude-pdf", label: "pdf", fileExtension: "pdf")])
        for item in result.content {
            guard case .text(let text, _, _) = item else { Issue.record("not text: \(item)"); continue }
            #expect(!text.contains("%PDF") && !text.unicodeScalars.contains("\u{0}"), "PDF bytes in the reply")
        }
        let call = try #require(await rig.engine.pdfCalls.last)
        #expect(call.area == .page && call.timeout == PDFTool.timeout)
    }

    @Test("area viewport is passed through, a cut page is explained, several pages are counted")
    func areaAndNotes() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        await rig.engine.answerPDF(with: .success(Self.capture { $0.area = .viewport; $0.pageHeight = 800; $0.pageCount = 3 }))
        let viewport = try await rig.pdf(["area": "viewport"])
        #expect(await rig.engine.pdfCalls.last?.area == .viewport)
        #expect(viewport.outcome == "Made a PDF of the viewport (3 pages, 1280x800 points) and saved it as a file.")

        let cut = PDFTool.reply(for: Self.capture { $0.cutFromHeight = 45_000; $0.pageHeight = 14_000 })
        #expect(cut.details.count == 1 && cut.details[0].hasPrefix("The page is 45000 CSS pixels tall; the PDF holds its first 14000."))
        #expect(cut.image?.sizeText == "1280x14000 points, 1 page" && cut.image?.fileExtension == "pdf" && cut.page == nil)
        let wide = PDFTool.reply(for: Self.capture { $0.cutFromWidth = 30_000 })
        #expect(wide.details.count == 1 && wide.details[0].hasPrefix("The page is 30000 CSS pixels wide; the PDF holds its first 14000"))
    }

    @Test("bad arguments are refused before the engine")
    func arguments() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        for (arguments, message) in [
            (["area": Value.string("everything")], "area must be page or viewport, not \"everything\""),
            (["area": 3], "area must be a string"),
            (["rect": "x"], "pdf takes area and tab, not rect"),
        ] as [([String: Value], String)] {
            do {
                _ = try await rig.pdf(arguments)
                Issue.record("\(arguments) was not refused")
            } catch let error as EngineError {
                #expect(error == .invalidRequest(message), "\(arguments)")
            }
        }
        #expect(await rig.engine.pdfCalls.isEmpty)
    }

    @Test("a fill lock, a timeout and a failing spill folder fail in Offstage's words; nothing of the PDF is in them")
    func failures() async throws {
        let rig = Rig()
        await rig.engine.serve(page)
        try await rig.open()
        await rig.engine.answerPDF(with: .failure(.fillLocked(FillLock(tab: TabID("t")))))
        let locked = try await rig.pdf([:])
        #expect(locked.isError && locked.outcome == EngineToolCall.message(for: .fillLocked(FillLock(tab: TabID("t")))), "\(locked.outcome)")
        await rig.engine.answerPDF(with: .failure(.timedOut(operation: "making the PDF")))
        let slow = try await rig.pdf([:])
        #expect(slow.isError && slow.outcome.hasPrefix("The PDF did not finish within 30 seconds, so nothing was saved."), "\(slow.outcome)")

        await rig.engine.answerPDF(with: .success(Self.capture()))
        let unsaved = try await rig.rendered([:], store: nil)
        #expect(unsaved.isError == true)
        #expect(Self.text(of: unsaved).contains("The PDF was taken but could not be saved to a file"), "\(Self.text(of: unsaved))")
    }

    @Test("pdf is a read while the person has paused sessions, and a read-only tool by its hints")
    func classification() {
        #expect(PauseClass.of(.pdf, arguments: [:]) == .read)
        #expect(V1Tool.pdf.definition.annotations.readOnlyHint == true)
        #expect(V1Tool.definitions.map(\.name).contains("pdf"))
    }
}
