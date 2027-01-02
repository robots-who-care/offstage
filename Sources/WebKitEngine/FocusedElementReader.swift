import Foundation
import OffstageEngine
import WebKit

/// Reads the element that has the focus in a tab, for the press tool's reply (ofs-vhe.20): one reader-script call in
/// Offstage's private world in the main frame. The focus is followed into open shadow roots (`shadowRoot.activeElement`),
/// and into a focused frame the way a targetless key press follows it (ofs-285.1, `ReaderBridge.pressAtFocus`): the frame
/// element's window as a JS handle, its `WKFrameInfo`, the same call in that frame, at most `ReaderFrames.maximumDepth + 3`
/// levels down. A frame whose focus rests on its page, or whose document cannot be asked, is reported as the frame element,
/// saying which (`FocusedElement.Frame`). Role and name are the reader's (`offstageReader.roleOf`, `nameOf`), as a snapshot
/// gives them. Reads only: no focus moves, no events.
@MainActor
enum FocusedElementReader {
    static let timeout: Duration = .seconds(2)

    static let expression = """
        (() => {
          let el = document.activeElement;
          while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
          if (!el || el === document.body || el === document.documentElement) return { none: true };
          const name = offstageReader.nameOf(el);
          const tag = String(el.localName || '');
          const frame = tag === 'iframe' || tag === 'frame';
          return { role: String(offstageReader.roleOf(el) || ''), name: String((name && name.name) || ''), tag, frame,
                   child: frame && el.contentWindow ? window.webkit.createJSHandle(el.contentWindow) : null };
        })()
        """

    /// One frame's answer: the focused element there, whether it is a frame element, and that frame's window when WebKit
    /// gave a handle to it.
    private struct Step {
        let element: FocusedElement?
        var isFrame = false
        var child: WKJSHandle?
    }

    private static func step(in webView: WKWebView, frame: WKFrameInfo?, timeout: Duration) async throws(EngineError) -> Step {
        let value = try await ReaderScript.call(expression, in: webView, frame: frame, timeout: timeout)
        guard let reply = value as? [String: Any] else { throw .scriptFailed("the focus reading was not an object") }
        if reply["none"] as? Bool == true { return Step(element: nil) }
        return Step(element: FocusedElement(role: reply["role"] as? String ?? "", name: reply["name"] as? String ?? "",
                                            tag: reply["tag"] as? String ?? ""),
                    isFrame: reply["frame"] as? Bool ?? false, child: reply["child"] as? WKJSHandle)
    }

    /// The focused element, or nil when the focus is on the main frame's body or nowhere.
    static func read(in webView: WKWebView) async throws(EngineError) -> FocusedElement? {
        let deadline = ContinuousClock.now + timeout
        var current = try await step(in: webView, frame: nil, timeout: timeout)
        guard var element = current.element else { return nil }
        var depth = 0
        while current.isFrame {
            depth += 1
            let left = ContinuousClock.now.duration(to: deadline)
            guard depth <= ReaderFrames.maximumDepth + 3, left > .zero, let child = current.child,
                  let info = await ReaderFrames.frameInfo(for: child),
                  let inner = try? await step(in: webView, frame: info, timeout: left) else {
                return element.placed(.notFollowed)
            }
            guard let next = inner.element else { return element.placed(.framePage) }
            element = next.placed(.inside)
            current = inner
        }
        return element
    }
}
