import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// A key press with no target, when the focus is inside a frame (ofs-285.1).
///
/// WebKit's key press interaction with no node id goes to the main frame's document, whatever has the focus: after a click
/// focused a field inside a frame (same-origin or cross-origin), a key sent that way reached no element of the frame and
/// WebKit still reported it pressed (measured on macOS 27.3, as in spike 9). With the field's node id the same key is a
/// trusted `keydown` in the field, and Enter there submits its form. So before a targetless press on the SPI route,
/// `focusedSubframeNode` follows the focus from the main frame down through each focused frame element (the frame's window
/// as a JS handle, its `WKFrameInfo`, the same public route the reader takes), and when it ends inside a frame, the press
/// goes to the focused element's node id from the read (`pressAtFocus`).
///
/// - The main frame costs one call in Offstage's private world, and nothing else happens when the focus is not on a frame
///   element there: a page with no frames, or whose focus is in its own document, keeps the old path.
/// - The node id comes from the held read when it has the element (its frame's document and its script ref), else from a
///   new read, which becomes the held read as a role or text target's does.
/// - A focus inside a frame that cannot be followed (the frame gives no handle, or its script call fails), or that rests
///   on the frame's page itself or on an element with no node id, is a route gap (`InputAttempt.routeCannot`), never a key
///   sent to the main frame: the router then tries the NSEvent route, whose keys WebKit gives to the focused frame on a
///   live tab, and otherwise fails before anything is sent. A frame's body that is an editing host (a `contenteditable`
///   body, or a document in `designMode`, as iframe-based rich text editors have) counts as an element, not as the page
///   (a `designMode` body's line has no script ref, so its node id comes from the document's one body line).
/// - After a click that already went through (a press at an orphan's script ref clicks it first, `afterClicking`), the
///   same cases are the action's answer, and the error says that the click went through but the key was not sent: an
///   agent told that nothing was sent would click a second time.
/// - A focused menu-style `<select>` inside the frame is the menu gate's refusal while `popups.menu-gate` is missing, as the
///   input actor's own probe refuses one in the main frame (which cannot look into a cross-origin frame).
extension ReaderBridge {
    /// What the focus probe found in one frame.
    private struct FocusStep {
        /// The focused frame element's window, when the focus is on a frame element in this frame.
        var child: WKJSHandle?
        /// The frame's document id, and the focused element's script ref there (nil on the page itself).
        var documentId: String?
        var scriptRef: String?
        /// The focused element is the frame's body, as an editing host.
        var isBody = false
        /// The focused element is a menu-style `<select>`.
        var opensMenu = false
    }

    /// The focused element inside a frame, when the focus is in one.
    struct SubframeFocus: Equatable {
        /// WebKit's node id for the element, from the read.
        let uid: String
        let opensMenu: Bool
    }

    /// Why a key press with no target cannot follow the focus into a frame; the detail of the route gap.
    static let subframeFocusUnreachable = "the focus is inside a frame, and WebKit's key press reaches an element in a frame only by its "
        + "node id"

    private static let focusProbe = """
        (() => {
          let el = document.activeElement;
          while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
          const tag = el ? String(el.localName || '') : '';
          if ((tag === 'iframe' || tag === 'frame' || tag === 'object') && el.contentWindow) {
            return { child: window.webkit.createJSHandle(el.contentWindow) };
          }
          // The page itself, unless its body is an editing host (an iframe-based rich text editor keeps the focus there).
          const page = el === document.body || el === document.documentElement;
          const none = !el || (page && !el.isContentEditable && document.designMode !== 'on');
          return { documentId: offstageReader.documentId, ref: none ? null : offstageReader.refFor(el),
                   body: !none && el === document.body, menu: !none && offstageReader.isMenuList(el) };
        })()
        """

    private func focusStep(in frame: WKFrameInfo?, timeout: Duration) async throws(EngineError) -> FocusStep {
        let reply = try await ReaderScript.call(Self.focusProbe, in: webView, frame: frame, world: world, timeout: timeout)
        guard let object = reply as? [String: Any] else { throw .scriptFailed("the reader script's focus probe returned nothing") }
        if let child = object["child"] as? WKJSHandle { return FocusStep(child: child) }
        return FocusStep(documentId: object["documentId"] as? String, scriptRef: object["ref"] as? String,
                         isBody: object["body"] as? Bool ?? false, opensMenu: object["menu"] as? Bool ?? false)
    }

    /// The element that has the focus when it is inside a frame, or nil when the focus is in the main frame's own document
    /// (or nowhere). Throws the route gap when the focus is inside a frame but no node id reaches it, or after a click at
    /// `clicked` the error that says the click went through (see the type's notes).
    func focusedSubframeNode(timeout: Duration, afterClicking clicked: String? = nil) async throws(EngineError) -> SubframeFocus? {
        let deadline = ContinuousClock.now + timeout
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "following the focus into a frame") }
            return left
        }
        var step = try await focusStep(in: nil, timeout: try remaining())
        guard step.child != nil else { return nil }
        // Frames nest at most a few levels on real pages; the reader reads 3 below the main frame, the probe follows a few more.
        var depth = 0
        while let child = step.child {
            depth += 1
            guard depth <= ReaderFrames.maximumDepth + 3, let info = await ReaderFrames.frameInfo(for: child) else {
                throw Self.subframeFocusGap(Self.frameNotReached, clicked: clicked)
            }
            let left = min(try remaining(), ReaderFrames.frameTimeout)
            do {
                step = try await focusStep(in: info, timeout: left)
            } catch {
                // The frame went away during the walk, or runs no script (a sandbox without scripts): a gap like a frame
                // with no handle, so the router may try the next route.
                throw Self.subframeFocusGap(Self.frameNotReached, clicked: clicked)
            }
        }
        guard let documentId = step.documentId, let scriptRef = step.scriptRef else {
            throw Self.subframeFocusGap(clicked == nil
                ? "the focus rests on the frame's page, not on an element; click or fill an element in the frame first"
                : "the click left the focus on the frame's page, not on an element", clicked: clicked)
        }
        if let uid = held.flatMap({ Self.uid(of: scriptRef, isBody: step.isBody, in: documentId, of: $0) }) {
            return SubframeFocus(uid: uid, opensMenu: step.opensMenu)
        }
        let read = try await read(timeout: try remaining())
        guard let uid = Self.uid(of: scriptRef, isBody: step.isBody, in: documentId, of: read) else {
            throw Self.subframeFocusGap("the read gives the focused element no node id", clicked: clicked)
        }
        return SubframeFocus(uid: uid, opensMenu: step.opensMenu)
    }

    /// The uid of the line whose element has `scriptRef` in the frame document `documentId`. For the document's body
    /// (`isBody`, an editing host), also its one body line when the join left that line no script ref, as it does for a
    /// document in `designMode` (measured): a document has one body.
    private static func uid(of scriptRef: String, isBody: Bool, in documentId: String, of read: ReaderRead) -> String? {
        if let uid = read.lines.first(where: { $0.frameKey == documentId && $0.scriptRef == scriptRef && $0.uid != nil })?.uid {
            return uid
        }
        guard isBody else { return nil }
        let bodies = Set(read.lines.filter { $0.frameKey == documentId && $0.element?.nodeName.lowercased() == "body" }.compactMap(\.uid))
        return bodies.count == 1 ? bodies.first : nil
    }

    private static let frameNotReached = "the focused frame could not be reached"

    /// The words that start the error for a press whose click at `ref` went through before the key could not be sent.
    static func clickedButNotPressed(_ ref: String) -> String {
        "the click on ref \(ref) went through, but the key was not sent"
    }

    /// The route gap for a focus the press cannot reach, with nothing sent; after a click at `clicked`, the action's answer
    /// instead, saying that the click went through (the router never sends it again by another route once it was sent).
    private static func subframeFocusGap(_ why: String, clicked: String?) -> EngineError {
        if let clicked {
            return .capabilityUnavailable("\(clickedButNotPressed(clicked)): \(subframeFocusUnreachable): \(why)", gap: .notOnRoute(.spi))
        }
        return InputAttempt.routeCannot(.targetUnaddressable, .capabilityUnavailable("\(subframeFocusUnreachable): \(why); nothing was sent",
                                                                                     gap: .notOnRoute(.spi)))
    }

    /// A key press with no target on the SPI route: at the focused element's node id when the focus is inside a frame,
    /// else as before, to the main frame's focus. `afterClicking`: the ref whose click put the focus where it is (a press at
    /// an orphan's script ref), for the error when the key cannot follow it.
    func pressAtFocus(_ keys: String, sensitivity: ActionSensitivity, redact: @escaping @Sendable (String) -> String,
                      timeout: Duration, afterClicking clicked: String? = nil) async throws(EngineError) -> ActionOutcome {
        let deadline = ContinuousClock.now + timeout
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "key press") }
            return left
        }
        guard let focus = try await focusedSubframeNode(timeout: timeout, afterClicking: clicked) else {
            return try await input.perform(.press(keys: keys, target: nil), sensitivity: sensitivity, redact: redact, timeout: try remaining())
        }
        if focus.opensMenu, let detail = NativePopupSuppression.menuRefusalDetail(for: webView) {
            throw .capabilityUnavailable(detail, gap: .menuGate)
        }
        return try await input.perform(.press(keys: keys, target: .node(focus.uid)), sensitivity: sensitivity, redact: redact,
                                       timeout: try remaining(), menuChecked: true)
    }
}
