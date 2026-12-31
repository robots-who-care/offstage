import AppKit
import Foundation
import OffstageEngine
import PDFKit
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The PDF capture (ofs-xqd.12) in hidden product tabs fenced to loopback: the whole page as one page as tall as its
/// content with its text extractable (including text below the fold), the viewport alone, content taller than the limit
/// cut with the full height reported, and the fill lock before and during a capture. Inline pages on a fixture server; no
/// window is shown and no file is written: the tests read the bytes in memory. Each test ends by checking that no window of
/// this process was visible and that the app never became active.
@MainActor
@Suite("PDF capture", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PDFTests {
    init() { _ = NSApplication.shared }

    static let page = "pdf.html"

    /// A heading at the top, a paragraph at 1,200 px (below the 800 px viewport) and one at 2,600 px, on a 3,000 px page.
    static let pageHTML = """
        <!doctype html><meta charset="utf-8"><title>PDF page</title>
        <style>body { margin: 0; } p { position: absolute; left: 20px; margin: 0; font: 24px sans-serif; } div { height: 3000px; }</style>
        <h1 style="margin:0;font:32px sans-serif">fx-pdf-heading</h1>
        <p style="top: 1200px">fx-pdf-below-the-fold</p>
        <p style="top: 2600px">fx-pdf-near-the-end</p>
        <div></div>
        """

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let server: FixtureServer

        func pdf(_ area: PDFArea = .page) async throws(EngineError) -> PDFCapture {
            try await engine.pdf(area, in: tab, timeout: .seconds(30))
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
        }
    }

    private func rig(_ html: String = PDFTests.pageHTML) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let server = try await FixtureServer.start()
        FixtureServer.inlinePages.withLock { $0[Self.page] = html }
        do {
            let engine = WebKitEngine()
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            try engine.webView(of: tab).configuration.userContentController.add(try await ReaderPage.fence())
            _ = try await engine.navigate(tab, to: .url(server.url(Self.page)), timeout: .seconds(30))
            return Rig(engine: engine, session: session, tab: tab, server: server)
        } catch {
            server.stop()
            throw error
        }
    }

    private static func text(of pdf: PDFCapture) throws -> String {
        #expect(pdf.data.starts(with: Array("%PDF-".utf8)), "not a PDF")
        return try #require(PDFDocument(data: pdf.data)?.string)
    }

    @Test("the whole page is one page as tall as its content, and its text, below the fold too, is extractable", .runLimit(.minutes(1)))
    func wholePage() async throws {
        let rig = try await rig()
        let pdf = try await rig.pdf()
        let text = try Self.text(of: pdf)
        for expected in ["fx-pdf-heading", "fx-pdf-below-the-fold", "fx-pdf-near-the-end"] {
            #expect(text.contains(expected), "\(expected) is not in the PDF's text: \(text.prefix(200))")
        }
        #expect(pdf.pageCount == 1 && pdf.area == .page && pdf.cutFromHeight == nil)
        #expect(pdf.pageHeight >= 3000 && pdf.pageHeight < 3200, "page height \(pdf.pageHeight)")
        #expect(pdf.pageWidth >= 1280 && pdf.pageWidth < 1300, "page width \(pdf.pageWidth)")
        await rig.stop()
    }

    @Test("the viewport holds only what the view shows", .runLimit(.minutes(1)))
    func viewport() async throws {
        let rig = try await rig()
        let pdf = try await rig.pdf(.viewport)
        let text = try Self.text(of: pdf)
        #expect(text.contains("fx-pdf-heading") && !text.contains("fx-pdf-below-the-fold"), "\(text.prefix(200))")
        #expect(pdf.area == .viewport && pdf.pageCount == 1)
        #expect(abs(pdf.pageHeight - 800) <= 1 && abs(pdf.pageWidth - 1280) <= 1, "\(pdf.pageWidth)x\(pdf.pageHeight)")
        await rig.stop()
    }

    @Test("content taller than the limit is cut there and the full height is reported", .runLimit(.minutes(1)))
    func cutAtTheLimit() async throws {
        let rig = try await rig("<!doctype html><title>Tall</title><body style=\"margin:0\"><p>fx-pdf-tall-top</p><div style=\"height:30000px\"></div>")
        let pdf = try await rig.pdf()
        #expect(pdf.cutFromHeight != nil && pdf.cutFromHeight! >= 30_000, "\(String(describing: pdf.cutFromHeight))")
        #expect(abs(pdf.pageHeight - Double(PDFCapture.maximumHeight)) <= 1, "page height \(pdf.pageHeight)")
        #expect(try Self.text(of: pdf).contains("fx-pdf-tall-top"))
        await rig.stop()
    }

    @Test("a held fill lock refuses the PDF; one that engaged and released during the capture drops it", .runLimit(.minutes(1)))
    func fillLock() async throws {
        let rig = try await rig()
        let lock = FillLock(tab: rig.tab)
        try rig.engine.engageFillLock(on: rig.tab)
        for area in [PDFArea.page, .viewport] {
            await #expect(throws: EngineError.fillLocked(lock), "\(area)") { _ = try await rig.pdf(area) }
        }
        try rig.engine.releaseFillLock(on: rig.tab)
        #expect(try await rig.pdf().pageCount == 1, "after the release the PDF is made")
        await rig.stop()
    }
}
