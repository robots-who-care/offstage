import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The pdf tool's capture (ofs-xqd.12; docs/architecture.md, "The pdf tool"): `WKWebView.createPDF`, public API, on the
/// tab's view as it is hosted (hidden by default, no window). WebKit lays the area out as one page of the area's size, with
/// the screen's style sheets (not the page's print rules) and its text kept as text.
///
/// - **Whole page** (the default) measures the document's scroll width and height first (a script in Offstage's private
///   world, never the page's) and asks for exactly that area, at least the viewport's size and at most
///   `PDFCapture.maximumHeight` CSS pixels tall and wide; larger content is cut there and the capture says so.
/// - **Viewport** asks for the view's bounds.
extension WebKitTab {
    /// The PDF of `area` now. Runs inside `WebKitSession.whileUnblocked`, like every call that needs the page.
    func makePDF(_ area: PDFArea, timeout: Duration) async throws(EngineError) -> PDFCapture {
        let deadline = ContinuousClock.now + timeout
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "making the PDF") }
            return left
        }
        let scale = max(webView.pageZoom * webView.magnification, 0.01)
        let viewport = CGSize(width: webView.bounds.width / scale, height: webView.bounds.height / scale)
        var rect = CGRect(origin: .zero, size: viewport)
        var cutFrom: Int?
        var cutWidth: Int?
        if area == .page {
            let content = await contentSize(timeout: min(try remaining(), .seconds(5)))
            let height = max(viewport.height, content.height.rounded(.up))
            if height > CGFloat(PDFCapture.maximumHeight) { cutFrom = Int(height) }
            let width = max(viewport.width, content.width.rounded(.up))
            if width > CGFloat(PDFCapture.maximumHeight) { cutWidth = Int(width) }
            rect = CGRect(x: 0, y: 0, width: min(width, CGFloat(PDFCapture.maximumHeight)),
                          height: min(height, CGFloat(PDFCapture.maximumHeight)))
        }
        let configuration = WKPDFConfiguration()
        configuration.rect = rect
        let left = try remaining()
        let result: Result<Data, EngineError>
        do {
            result = try await awaitCallback("PDF", timeout: left) { [webView] (done: @escaping @Sendable (Result<Data, EngineError>) -> Void) in
                webView.createPDF(configuration: configuration) { outcome in
                    switch outcome {
                    case .success(let data): done(.success(data))
                    case .failure(let error): done(.failure(.scriptFailed("WebKit made no PDF: \(error.localizedDescription)")))
                    }
                }
            }
        } catch {
            throw EngineError(error)
        }
        let data = try result.get()
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider), document.numberOfPages > 0,
              let first = document.page(at: 1) else {
            throw .scriptFailed("WebKit's PDF could not be read back, so nothing was saved")
        }
        let box = first.getBoxRect(.mediaBox)
        return PDFCapture(data: data, pageCount: document.numberOfPages, pageWidth: Double(box.width), pageHeight: Double(box.height),
                          area: area, cutFromHeight: cutFrom, cutFromWidth: cutWidth)
    }

    /// The document's scroll size in CSS pixels, from a script in the agent world; zero where it cannot be read (the view's
    /// own size then stands).
    private func contentSize(timeout: Duration) async -> CGSize {
        let script = "const e = document.documentElement, b = document.body; "
            + "return [Math.max(e ? e.scrollWidth : 0, b ? b.scrollWidth : 0), Math.max(e ? e.scrollHeight : 0, b ? b.scrollHeight : 0)];"
        let outcome: ContentSizeOutcome? = try? await awaitCallback("PDF size", timeout: timeout) { [webView] (done: @escaping @Sendable (ContentSizeOutcome) -> Void) in
            webView.callAsyncJavaScript(ScriptSourceTap.sent(script), arguments: [:], in: nil, in: WebViewFactory.agentWorld) { result in
                done(ContentSizeOutcome(result))
            }
        }
        return outcome?.size ?? .zero
    }
}

/// A script result across the completion-handler boundary: the two numbers, or nothing.
private struct ContentSizeOutcome: @unchecked Sendable {
    let size: CGSize

    init(_ result: Result<Any, any Error>) {
        if case .success(let value) = result, let numbers = value as? [NSNumber], numbers.count == 2,
           numbers[0].doubleValue.isFinite, numbers[1].doubleValue.isFinite {
            size = CGSize(width: max(0, numbers[0].doubleValue), height: max(0, numbers[1].doubleValue))
        } else {
            size = .zero
        }
    }
}
