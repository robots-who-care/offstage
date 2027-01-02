import OffstageEngine
import SPIGuard
import WebKit

/// Refuses the actions that would open a `<select>` menu while `popups.menu-gate` is missing
/// (bug ofs-b29). The public fallback, canceling the menu as it begins tracking, left a menu
/// window on the user's screen, so without the gate a hidden session never clicks a select: the
/// action returns a capability error and nothing reaches the page.
///
/// With the gate in place `check` costs one registry read and no script.
@MainActor
enum PickerRefusal {
    /// Throws `capabilityUnavailable` (`gap: .menuGate`) when `action` would open a `<select>` menu
    /// and the menu gate is unavailable. Hover, fill and keys with nothing focused on a select pass.
    /// The refusal is an answer: the input router never retries it on another route (ofs-vhe.10).
    static func check(_ action: PageAction, in webView: WKWebView) async throws(EngineError) {
        guard let detail = NativePopupSuppression.menuRefusalDetail(for: webView) else { return }
        guard let probe = probe(for: action) else { return }
        guard await opensSelectMenu(probe, in: webView) else { return }
        throw .capabilityUnavailable(detail, gap: .menuGate)
    }

    /// Whether a click at `point` (web view coordinates) lands on a menu-style `<select>`, or in a frame this world cannot
    /// read, whatever the menu gate: the NSEvent route never clicks one (ofs-5uz.3).
    static func opensMenu(at point: CGPoint, in webView: WKWebView) async -> Bool {
        await opensSelectMenu(.point(x: point.x, y: point.y), in: webView)
    }

    /// Whether the focus is on a menu-style `<select>`, or in a frame this world cannot read, whatever the menu gate: the
    /// NSEvent route then presses no key (Space or an arrow on a focused select can open its menu).
    static func focusIsOnMenu(in webView: WKWebView) async -> Bool {
        await opensSelectMenu(.focusedElement, in: webView)
    }

    // MARK: Which actions can open a menu

    /// What the page must be asked about: the clicked target, or the focused element.
    private enum Probe {
        case point(x: Double, y: Double)
        case node(String)
        case focusedElement
    }

    private static func probe(for action: PageAction) -> Probe? {
        switch action {
        case .click(let target): probe(for: target)
        case .press(_, let target?): probe(for: target)
        case .press(_, nil): .focusedElement
        case .hover, .fill, .select, .scroll: nil
        }
    }

    private static func probe(for target: ElementTarget) -> Probe {
        switch target {
        case .point(let x, let y): .point(x: x, y: y)
        case .node(let node): .node(node)
        // Resolved before the input actor sees it; an unresolved one cannot be checked, so it counts as a select.
        case .ref, .role, .text: .node("")
        }
    }

    // MARK: Asking the page

    /// True when the probe lands on a menu-style select. A node that cannot be resolved counts as
    /// a select: with no gate, an unknown target is not worth a menu on the user's screen.
    private static func opensSelectMenu(_ probe: Probe, in webView: WKWebView) async -> Bool {
        switch probe {
        case .point(let x, let y):
            return await ask(Script.atPoint, arguments: ["x": x, "y": y], in: webView) ?? true
        case .focusedElement:
            return await ask(Script.focused, arguments: [:], in: webView) ?? true
        case .node(let node):
            return await askAboutNode(node, in: webView)
        }
    }

    /// Marks the node's element the way the input actor does, because the extraction's handle
    /// arrives as null in the agent world, and asks the agent world about the marked element.
    private static func askAboutNode(_ node: String, in webView: WKWebView) async -> Bool {
        guard let marker = try? await ElementMarker.mark(node: node, in: webView, unresolved: "") else { return true }
        let answer = try? await ElementMarker.run(Script.onElement, marker: marker, in: webView) as? Bool
        await ElementMarker.removeMarker(marker, in: webView)
        return answer ?? true
    }

    private static func ask(_ script: String, arguments: [String: Any], in webView: WKWebView) async -> Bool? {
        let result = try? await webView.callAsyncJavaScript(ScriptSourceTap.sent(
            script), arguments: arguments, in: nil, contentWorld: WebViewFactory.agentWorld)
        return result as? Bool
    }

    /// Each script walks up from the element (through shadow roots, closed ones included in the agent
    /// world, and slots) to a select. A point or focus inside a frame is followed into the frame when this
    /// world can read its document (same origin); a frame it cannot read (cross-origin) counts as a select,
    /// as an unresolved node does. A click or a key press at a ref is judged in the element's own frame instead
    /// (`ReaderBridge.pointer`, `ReaderBridge.checkMenuForPress`), as is a targetless press whose focus is inside a frame
    /// (`ReaderBridge.pressAtFocus`), so this decides raw points, node ids and the rest of the key presses.
    private enum Script {
        private static let helpers = """
            const isMenuList = el => el.tagName === 'SELECT' && !el.multiple && el.size <= 1;
            const hasMenuList = el => {
              for (let node = el; node; node = node.assignedSlot || node.parentElement || node.getRootNode().host) {
                if (isMenuList(node)) return true;
              }
              return false;
            };
            const isFrame = el => el.localName === 'iframe' || el.localName === 'frame';
            const frameDocument = el => { try { return el.contentDocument || null; } catch (error) { return null; } };
            """

        static let atPoint = helpers + """
            let doc = document, px = x, py = y, el = null;
            for (let depth = 0; depth < 16; depth++) {
              el = doc.elementFromPoint(px, py);
              while (el && el.shadowRoot) {
                const inner = el.shadowRoot.elementFromPoint(px, py);
                if (!inner || inner === el) break;
                el = inner;
              }
              if (!el || !isFrame(el)) break;
              const inner = frameDocument(el);
              if (!inner) return true;
              const box = el.getBoundingClientRect();
              const style = el.ownerDocument.defaultView.getComputedStyle(el);
              px -= box.left + el.clientLeft + (parseFloat(style.paddingLeft) || 0);
              py -= box.top + el.clientTop + (parseFloat(style.paddingTop) || 0);
              doc = inner;
            }
            return !!el && (isFrame(el) || hasMenuList(el));
            """

        static let focused = helpers + """
            let doc = document, el = null;
            for (let depth = 0; depth < 16; depth++) {
              el = doc.activeElement;
              while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
              if (!el || !isFrame(el)) break;
              const inner = frameDocument(el);
              if (!inner) return true;
              doc = inner;
            }
            return !!el && (isFrame(el) || hasMenuList(el));
            """

        static let onElement = helpers + "return !!element && hasMenuList(element);"
    }
}
