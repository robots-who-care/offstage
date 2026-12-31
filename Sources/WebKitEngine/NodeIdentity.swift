import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// WebKit's answer to "which uid is this element" (ofs-vhe.8), for an element Offstage's private world holds: the
/// check that a ref's element, or an element the page-world mark (`ElementMarker`) points at, is the node a text
/// extraction named, made by WebKit and not by anything page script can touch. Every extraction here uses the read's
/// own configuration (`ReaderBridge.extractionRequest`): one configured otherwise can number the same node
/// differently.
///
/// 1. **Targeted extraction** (`read.target-node`, the join spike's check: 25 of 25 misdirected marks caught, 0 false
///    alarms in 1,484 honest checks, 0.1 to 0.5 ms an extraction): a handle of the private world as the extraction's
///    target node, tagged with a client attribute (`read.client-attributes`) so the element's own node is the tagged
///    one, whatever the extraction keeps of its subtree. Its uid equal to the read's: `same`; another uid: `different`.
///    A subframe element's uid comes back without its frame prefix, so only the local part is compared then. Without
///    client attributes, the first node with a uid stands for the element (the spike's rule).
/// 2. **The element has no uid now** (it no longer counts as interactive, as react.dev's code editor stops being
///    `scrollable` once it has been scrolled): one whole extraction with the element tagged. Its uid there decides;
///    if it has none, the read's uid on any other node is `different` (the ref's element is not the node the read
///    named, which still exists); the read's uid on no node at all is `unconfirmed`: WebKit no longer numbers the
///    node, so it cannot say, but it names nothing else either.
/// 3. Without the targeted extraction: step 2's whole extraction alone. Without client attributes either:
///    `unavailable`, and the caller decides (the point route goes on, its hit test still holding the click to the
///    ref's element; a page-world mark is refused).
@MainActor
enum NodeIdentity {
    enum Verdict: Equatable {
        case same
        case different(found: String?)
        /// The element has no uid now and no node carries the read's uid: WebKit cannot confirm or deny.
        case unconfirmed
        case unavailable
    }

    /// The client attribute the check tags the element with.
    static let attributeName = "ofsid"

    /// Whether the element behind `handle` (a handle of a world that may create them, made in the element's own
    /// frame) is the node `uid` names. `crossOriginFrame`: the element's frame when it is cross-origin, which the
    /// extraction reaches only through `additionalFrames`.
    static func check(_ handle: WKJSHandle, is uid: String, crossOriginFrame: WKFrameInfo? = nil, in webView: WKWebView,
                      timeout: Duration = .seconds(3)) async throws(EngineError) -> Verdict {
        let frames = crossOriginFrame.map { [$0] } ?? []
        let features = SPIFeatures.of(webView)
        if !frames.isEmpty, !features.isUsable(.frameExtraction) { return .unavailable }
        let tags = features.isUsable(.clientAttributes)
        let tag = UUID().uuidString
        let attributes = tags ? [ExtractionClientAttribute(name: attributeName, value: tag, node: handle)] : []
        let request = ReaderBridge.extractionRequest
        if features.isUsable(.targetNode) {
            let targeted = try await extract(request, frames: frames, attributes: attributes, target: handle, in: webView, timeout: timeout)
            if tags {
                if let own = node(taggedWith: tag, in: targeted)?.uid { return matches(own, uid) ? .same : .different(found: own) }
            } else {
                let found = firstUID(in: targeted)
                return matches(found, uid) ? .same : .different(found: found)
            }
        }
        guard tags else { return .unavailable }
        let whole = try await extract(request, frames: frames, attributes: attributes, target: nil, in: webView, timeout: max(timeout, .seconds(8)))
        if let own = node(taggedWith: tag, in: whole)?.uid { return own == uid ? .same : .different(found: own) }
        return contains(uid, in: whole) ? .different(found: nil) : .unconfirmed
    }

    private static func extract(_ request: ExtractionRequest, frames: [WKFrameInfo], attributes: [ExtractionClientAttribute],
                                target: WKJSHandle?, in webView: WKWebView, timeout: Duration) async throws(EngineError) -> ExtractionNode {
        let extraction: TextExtraction
        do {
            extraction = try await SPIWebView(webView).extractText(request, additionalFrames: frames, clientAttributes: attributes,
                                                                    targetNode: target, timeout: timeout)
        } catch {
            throw EngineError(error)
        }
        guard let document = ExtractionDocument.parse(extraction.text) else {
            throw .actionFailed("the text extraction for the identity check did not return JSON")
        }
        return document.root
    }

    /// True when `found` (from a check) names `wanted` (a uid as the read shows it): equal, or a bare local id equal
    /// to `wanted`'s local part (a targeted extraction of a subframe element leaves its frame prefix out).
    static func matches(_ found: String?, _ wanted: String) -> Bool {
        guard let found, let foundUID = ExtractionUID(found), let wantedUID = ExtractionUID(wanted) else { return false }
        if found == wanted { return true }
        return foundUID.prefix == nil && foundUID.local == wantedUID.local
    }

    /// The first node in document order that carries a uid.
    static func firstUID(in root: ExtractionNode) -> String? {
        var stack = [root]
        while let node = stack.popLast() {
            if let uid = node.uid { return uid }
            stack.append(contentsOf: node.children.reversed())
        }
        return nil
    }

    /// The node whose client attribute `attributeName` is `tag`.
    private static func node(taggedWith tag: String, in root: ExtractionNode) -> ExtractionNode? {
        var stack = [root]
        while let node = stack.popLast() {
            if node.fields[attributeName] == tag { return node }
            stack.append(contentsOf: node.children)
        }
        return nil
    }

    private static func contains(_ uid: String, in root: ExtractionNode) -> Bool {
        var stack = [root]
        while let node = stack.popLast() {
            if node.uid == uid { return true }
            stack.append(contentsOf: node.children)
        }
        return false
    }
}
