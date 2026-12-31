import Foundation

// The pdf tool's engine types (ofs-xqd.12; docs/architecture.md, "The pdf tool").

/// What `BrowserEngine.pdf` captures.
public enum PDFArea: String, Sendable, Equatable {
    /// The page's whole content, as one page as wide and as tall as the content (up to `PDFCapture.maximumHeight`).
    case page
    /// What the tab's view shows now: the viewport, at one point per CSS pixel.
    case viewport
}

/// One PDF of a tab. The bytes are never logged. The response contract saves them to a file; they are never in a reply.
public struct PDFCapture: Sendable, Equatable {
    public var data: Data
    /// Pages in the document. WebKit's `createPDF` makes one page of the captured area, so this is 1 unless WebKit
    /// changes that; it is counted from the file, not assumed.
    public var pageCount: Int
    /// The first page's size in points (one point per CSS pixel at Offstage's page zoom of 1).
    public var pageWidth: Double
    public var pageHeight: Double
    public var area: PDFArea
    /// For `.page`: the content was taller than `maximumHeight`, so the PDF holds its first `maximumHeight` CSS pixels. The
    /// content's whole height is here.
    public var cutFromHeight: Int?
    /// Likewise for the width: the content was wider than `maximumHeight` (the limit applies to both sides), so the PDF holds its
    /// first `maximumHeight` CSS pixels across. The content's whole width is here.
    public var cutFromWidth: Int?

    /// The tallest area a PDF holds, in CSS pixels, (PDF viewers hold a page to 14,400 points; measured: a taller request came back as 14,400), so a page that grows without end (an infinite scroll) cannot make a
    /// PDF of unbounded size.
    public static let maximumHeight = 14_000

    public init(data: Data, pageCount: Int, pageWidth: Double, pageHeight: Double, area: PDFArea, cutFromHeight: Int? = nil, cutFromWidth: Int? = nil) {
        self.data = data
        self.pageCount = pageCount
        self.pageWidth = pageWidth
        self.pageHeight = pageHeight
        self.area = area
        self.cutFromHeight = cutFromHeight
        self.cutFromWidth = cutFromWidth
    }
}
