import Foundation
import OffstageEngine
import WebKit

/// A main-frame response that WebKit would turn into a file download: it is marked as an
/// attachment, or its type is one the web view cannot show. v1 saves no downloads
/// (docs/feature-priorities.md, downloads are v1.x), so the navigation is refused with a typed
/// error instead of waiting for a load that never finishes.
struct BlockedDownload {
    let url: URL?
    let filename: String?
    let mimeType: String?

    /// Nil when the response is an ordinary page.
    @MainActor
    init?(_ navigationResponse: WKNavigationResponse) {
        let response = navigationResponse.response
        let isAttachment = Self.isAttachment(response as? HTTPURLResponse)
        guard isAttachment || !navigationResponse.canShowMIMEType else { return nil }
        url = response.url
        filename = response.suggestedFilename
        mimeType = response.mimeType
    }

    var error: EngineError { .downloadBlocked(url: url, filename: filename, mimeType: mimeType) }

    private static func isAttachment(_ response: HTTPURLResponse?) -> Bool {
        guard let disposition = response?.value(forHTTPHeaderField: "Content-Disposition") else { return false }
        return disposition.lowercased().hasPrefix("attachment")
    }
}
