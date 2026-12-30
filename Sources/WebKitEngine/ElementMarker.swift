import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// Finds the element behind an extraction node id from the agent's isolated world.
///
/// A `WKJSHandle` from the extraction only resolves in the page's own world: passed to
/// `callAsyncJavaScript` in the agent world it arrives as null. So one line runs in the page world
/// to give the element a throwaway attribute (a random nonce), and every later script finds the
/// element again by that attribute from the agent world, through every shadow root: the agent
/// world reads closed roots too (`WebViewFactory.agentWorld`), and searching WebKit's user-agent
/// roots, which it also exposes, finds nothing. The caller removes the attribute when done. The
/// reader's uid join (`ReaderJoin`) writes nothing into the page; this mark predates it, and refs
/// never use it (actions at a ref find their element through the reader script).
///
/// **The mark is checked (ofs-vhe.8).** Page script sees the attribute write and can move or copy it
/// (a patched `setAttribute` misdirected 25 of 28 marks in the join spike). So `mark` then finds every
/// element carrying the nonce from the agent world, requires exactly one, and asks WebKit which uid that
/// element is (`NodeIdentity`); anything but the node it was asked for removes the mark and fails, before
/// any script acts on the element.
@MainActor
enum ElementMarker {
    static let attribute = "data-offstage-ref"

    /// Script prefix that defines `element`, the marked element, or null when no element or more than one
    /// carries the mark (the page copied it after the check). Needs `marker` as an argument.
    static var finder: String { collector + "const element = marked.length === 1 ? marked[0] : null;\n" }

    /// Script body that removes the attribute again, from every element carrying it; run it after `finder`.
    static let unmark = "for (const hit of marked) hit.removeAttribute(attribute); return true;"

    /// Marks the element for `node` (the page's current snapshot), checks the mark, and returns the nonce.
    /// Throws `actionFailed(unresolved)` when the node cannot be resolved or no element carries the mark,
    /// `actionFailed` when the page moved or copied it, and `capabilityUnavailable` when WebKit's identity
    /// check is missing.
    static func mark(node: String?, in webView: WKWebView, unresolved: String) async throws(EngineError) -> String {
        guard let node, let extraction = try? await SPIWebView(webView).extractText(ExtractionRequest(), timeout: .seconds(3)),
              let handle = try? await extraction.handle(forNodeIdentifier: node) else {
            throw .actionFailed(unresolved)
        }
        let marker = UUID().uuidString
        do {
            _ = try await webView.callAsyncJavaScript(ScriptSourceTap.sent("element.setAttribute('\(attribute)', marker); return true"),
                                                      arguments: ["element": handle, "marker": marker], in: nil, contentWorld: .page)
        } catch {
            throw .scriptFailed(error.localizedDescription)
        }
        do {
            try await confirm(marker, isOn: node, in: webView, unresolved: unresolved)
        } catch {
            await removeMarker(marker, in: webView)
            throw error
        }
        return marker
    }

    /// Script prefix that defines `marked`, every element carrying the nonce, through every shadow root.
    private static let collector = """
        const attribute = '\(attribute)';
        const marked = [];
        const collect = root => {
          for (const hit of root.querySelectorAll('[' + attribute + '="' + marker + '"]')) marked.push(hit);
          for (const host of root.querySelectorAll('*')) if (host.shadowRoot) collect(host.shadowRoot);
        };
        collect(document);

        """

    /// The check: exactly one element carries the mark, and WebKit says it is `node`.
    private static func confirm(_ marker: String, isOn node: String, in webView: WKWebView, unresolved: String) async throws(EngineError) {
        let reply: Any?
        do {
            reply = try await webView.callAsyncJavaScript(ScriptSourceTap.sent(
                collector + "return { count: marked.length, handle: marked.length === 1 ? window.webkit.createJSHandle(marked[0]) : null };"),
                arguments: ["marker": marker], in: nil, contentWorld: WebViewFactory.agentWorld)
        } catch {
            throw .scriptFailed(error.localizedDescription)
        }
        let object = reply as? [String: Any] ?? [:]
        let count = (object["count"] as? NSNumber)?.intValue ?? 0
        guard count > 0 else { throw .actionFailed(unresolved) }
        guard count == 1, let handle = object["handle"] as? WKJSHandle else { throw misdirected }
        switch try await NodeIdentity.check(handle, is: node, in: webView) {
        case .same: return
        case .different: throw misdirected
        case .unconfirmed: throw .actionFailed("WebKit no longer numbers the marked element, so Offstage cannot confirm it; nothing was sent to it")
        case .unavailable:
            throw .capabilityUnavailable("the page-world mark cannot be checked: \(SPIFeature.targetNode.rawValue) and \(SPIFeature.clientAttributes.rawValue) are unavailable")
        }
    }

    private static let misdirected = EngineError.actionFailed("the page moved Offstage's element mark to another element; nothing was sent to it")

    /// Runs `body` in the agent world with `element` defined, then removes the marker.
    static func run(_ body: String, marker: String, extra: [String: Any] = [:], in webView: WKWebView) async throws(EngineError) -> Any? {
        var arguments = extra
        arguments["marker"] = marker
        do {
            return try await webView.callAsyncJavaScript(ScriptSourceTap.sent(finder + body), arguments: arguments, in: nil,
                                                         contentWorld: WebViewFactory.agentWorld)
        } catch {
            throw .scriptFailed(error.localizedDescription)
        }
    }

    static func removeMarker(_ marker: String, in webView: WKWebView) async {
        _ = try? await run(unmark, marker: marker, in: webView)
    }
}
