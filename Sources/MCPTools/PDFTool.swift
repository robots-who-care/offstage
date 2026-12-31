import Foundation
import MCP
import OffstageEngine

/// The `pdf` tool (ofs-xqd.12; docs/architecture.md, "The pdf tool"): the current tab's page as a PDF file in the session's
/// spill folder.
///
/// - **To a file only.** The reply is one outcome line, then the file's path and its size in points, pages and bytes
///   (`ReplyImage`, which the response contract saves, as for the screenshot). No bytes are in the reply. Names never
///   collide: `pdf-<milliseconds>-<random>.pdf` in the session's own folder, written with `O_EXCL`.
/// - **Area.** `page` (the default) is the whole document as one page as wide and tall as its content, so text, links and
///   layout stay together and the text can be extracted; content taller than 14,000 CSS pixels is cut there, and the
///   reply says so. `viewport` is what the tab's view shows now.
/// - **Rendering.** WebKit's `createPDF` with the screen style sheets, not the page's print rules; text stays text. Made on
///   the hidden view with no window.
/// - **Guards.** The engine refuses it while a fill lock is held (the PDF would carry a filled secret as text) and drops
///   one made while a lock engaged. A held dialog fails it at once. A read: it runs while sessions are paused.
public struct PDFTool: ToolRunning {
    public static let timeout: Duration = .seconds(30)
    static let argumentNames: Set<String> = ["area", "tab"]

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let timeout: Duration

    public init(engine: any BrowserEngine, tabs: any TabResolving, timeout: Duration = PDFTool.timeout) {
        self.engine = engine
        self.tabs = tabs
        self.timeout = timeout
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let area = try Self.area(from: call.arguments)
        let tab = try await tabs.resolveTab(for: call.caller, requested: ToolArguments(call.arguments).string("tab"))
        let reply: ToolReply
        do throws(EngineError) {
            reply = Self.reply(for: try await engine.pdf(area, in: tab.tab, timeout: timeout))
        } catch {
            reply = Self.reply(for: error, timeout: timeout)
        }
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Arguments

    static func area(from values: [String: Value]) throws(EngineError) -> PDFArea {
        if let unknown = values.keys.filter({ !argumentNames.contains($0) }).sorted().first {
            throw .invalidRequest("pdf takes area and tab, not \(unknown)")
        }
        switch try ToolArguments(values).string("area") {
        case nil, "page": return .page
        case "viewport": return .viewport
        case let other?: throw .invalidRequest("area must be page or viewport, not \"\(other.count > 40 ? String(other.prefix(40)) + "…" : other)\"")
        }
    }

    // MARK: Reply

    static func reply(for pdf: PDFCapture) -> ToolReply {
        let width = Int(pdf.pageWidth.rounded()), height = Int(pdf.pageHeight.rounded())
        let what = pdf.area == .page ? "the page" : "the viewport"
        let pages = "\(pdf.pageCount) page\(pdf.pageCount == 1 ? "" : "s")"
        var details: [String] = []
        if let full = pdf.cutFromHeight {
            details.append("The page is \(full) CSS pixels tall; the PDF holds its first \(PDFCapture.maximumHeight). Scroll or read the "
                + "rest, or use area viewport after scrolling.")
        }
        if let full = pdf.cutFromWidth {
            details.append("The page is \(full) CSS pixels wide; the PDF holds its first \(PDFCapture.maximumHeight) across. Use area viewport "
                + "for the rest.")
        }
        let image = ReplyImage(data: pdf.data, label: "pdf", contents: "the PDF", fileExtension: "pdf", pixelWidth: width, pixelHeight: height,
                               sizeText: "\(width)x\(height) points, \(pages)")
        return ToolReply(outcome: "Made a PDF of \(what) (\(pages), \(width)x\(height) points) and saved it as a file.", details: details,
                         image: image)
    }

    /// A fill lock's refusal reads exactly as read's and evaluate's (`EngineToolCall.message`), so every tool the lock refuses
    /// answers with the same words (ofs-5uz.12).
    static func reply(for error: EngineError, timeout: Duration) -> ToolReply {
        switch error {
        case .timedOut:
            return .failure("The PDF did not finish within \(Int(timeout.components.seconds)) seconds, so nothing was saved. The page may be "
                + "busy or very large; read it to see its state, then try again, or try area viewport.")
        default:
            return .failure(EngineToolCall.message(for: error))
        }
    }
}
