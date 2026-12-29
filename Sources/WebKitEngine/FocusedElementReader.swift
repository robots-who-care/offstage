import Foundation
import OffstageEngine
import WebKit

/// Reads the element that has the focus in a tab's main frame, for the press tool's reply (ofs-vhe.20): one reader-script
/// call in Offstage's private world. The focus is followed into open shadow roots (`shadowRoot.activeElement`); a focused
/// frame is reported as the frame element (its document's own focus is not followed). Role and name are the reader's
/// (`offstageReader.roleOf`, `nameOf`), as a snapshot gives them. Reads only: no focus moves, no events.
@MainActor
enum FocusedElementReader {
    static let timeout: Duration = .seconds(2)

    static let expression = """
        (() => {
          let el = document.activeElement;
          while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
          if (!el || el === document.body || el === document.documentElement) return { none: true };
          const name = offstageReader.nameOf(el);
          return { role: String(offstageReader.roleOf(el) || ''), name: String((name && name.name) || ''),
                   tag: String(el.localName || ''), frame: el.localName === 'iframe' || el.localName === 'frame' };
        })()
        """

    /// The focused element, or nil when the focus is on the body or nowhere.
    static func read(in webView: WKWebView) async throws(EngineError) -> FocusedElement? {
        let value = try await ReaderScript.call(expression, in: webView, timeout: timeout)
        guard let reply = value as? [String: Any] else { throw .scriptFailed("the focus reading was not an object") }
        if reply["none"] as? Bool == true { return nil }
        return FocusedElement(role: reply["role"] as? String ?? "", name: reply["name"] as? String ?? "",
                              tag: reply["tag"] as? String ?? "", isFrame: reply["frame"] as? Bool ?? false)
    }
}
