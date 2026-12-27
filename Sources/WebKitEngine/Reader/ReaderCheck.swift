import CoreGraphics
import Foundation
import OffstageEngine
import WebKit

/// A read as dev-only checks see it (`@_spi(Check)`). The ref-click oracle (`offstage-refs`, `harness/refs.zsh`,
/// ofs-vhe.5) and the reader-bar comparison (`offstage-reader-bar`) read through the engine's snapshot read with it,
/// the same call the read tool's snapshot mode makes (ofs-vhe.6), and judge in Offstage's world. It adds what the
/// snapshot does not hand out (script refs, frame keys, tags) and is not part of the engine protocol.
@_spi(Check)
public struct CheckedRead: Sendable {
    /// One frame the read reached.
    public struct Frame: Sendable, Equatable {
        /// The frame's document id (`ReaderFrame.key`): `checkedScript` runs in the frame while it holds this document.
        public let key: String
        public let url: URL?
        /// The frame's place in the frame tree: empty for the main frame, else its parent's path plus its index among
        /// the parent's `iframe`, `frame` and `object` elements, document first, then each author shadow root in tree
        /// order (`ReaderFrames.enumerate`).
        public let path: [Int]
        public let isMainFrame: Bool
        public let isCrossOrigin: Bool
    }

    /// One line that carries a ref, as the read shows it.
    public struct Ref: Sendable, Equatable {
        /// The ref the read shows: a WebKit uid, or a script ref for a widget WebKit gave no uid.
        public let ref: String
        public let uid: String?
        /// The reader script's ref for the same element (equal to `ref` for an orphan); nil when the join missed it.
        public let scriptRef: String?
        /// The key of the frame the element is in, when the read could tell.
        public let frameKey: String?
        public let role: String
        public let name: String
        /// The extraction's tag name, lowercased; "" without the tag-name switch.
        public let nodeName: String
        /// A uid-less widget, reachable by its script ref only.
        public let isOrphan: Bool
        /// The extraction's box, in the main frame's viewport at read time (CSS pixels).
        public let rect: CGRect?
    }

    /// The read's number in its tab.
    public let sequence: Int
    public let url: URL?
    /// Main frame first.
    public let frames: [Frame]
    /// Frames the read could not list (zero: every frame is in).
    public let omittedFrames: Int
    /// What a missing feature took away from the read.
    public let degraded: [String]
    public let lineCount: Int
    /// Every line with a ref, in read order.
    public let refs: [Ref]
    /// `extraction`, or `dom-reader` when Offstage's own DOM reader took the read because the extraction could not be used
    /// or read (ofs-xqd.23).
    public let reader: String
}

extension CheckedRead {
    init(_ read: ReaderRead) {
        sequence = read.sequence
        url = read.url
        frames = read.frames.map { Frame(key: $0.key, url: $0.url, path: $0.path, isMainFrame: $0.isMainFrame, isCrossOrigin: $0.isCrossOrigin) }
        omittedFrames = read.omittedFrames
        degraded = read.degraded
        lineCount = read.lines.count
        refs = read.lines.compactMap { line in line.ref.map { Ref(ref: $0, line: line) } }
        reader = read.source.isDOMReader ? "dom-reader" : "extraction"
    }
}

extension CheckedRead.Ref {
    init(ref: String, line: ReaderLine) {
        self.init(ref: ref, uid: line.uid, scriptRef: line.scriptRef, frameKey: line.frameKey, role: line.role, name: line.name,
                  nodeName: line.element?.nodeName ?? "", isOrphan: line.isOrphan, rect: line.rect)
    }
}

extension WebKitEngine {
    /// Offstage's private content world (`WebViewFactory.agentWorld`), for a check's own document-start script. Page
    /// script cannot see it.
    @_spi(Check)
    public static var agentWorld: WKContentWorld { WebViewFactory.agentWorld }

    /// Reads the tab through the engine's snapshot read, exactly as the read tool's snapshot mode does
    /// (`read(_:as: .snapshot, timeout:)`: the reader bridge, default name policy), and returns the read it now holds,
    /// so `checkedResolve` and `checkedScript` work on it. `snapshot` is what the tool was handed. Throws as the read
    /// does, and `blockedByDialog` while a held dialog pauses the page.
    @_spi(Check)
    public func checkedSnapshotRead(_ tab: TabID, timeout: Duration = .seconds(20)) async throws(EngineError)
        -> (snapshot: PageSnapshot, read: CheckedRead) {
        let content = try await read(tab, as: .snapshot, timeout: timeout)
        guard let snapshot = content.snapshot, let held = try readerBridge(for: tab).held else {
            throw .scriptFailed("the snapshot read returned no snapshot")
        }
        return (snapshot, CheckedRead(held))
    }

    /// `checkedSnapshotRead`'s held read alone: the refs the agent's snapshot of this tab carries.
    @_spi(Check)
    public func checkedRead(_ tab: TabID, timeout: Duration = .seconds(20)) async throws(EngineError) -> CheckedRead {
        try await checkedSnapshotRead(tab, timeout: timeout).read
    }

    /// Resolves `ref` against the held read with the bridge's stale checks (`ReaderBridge.resolve`): the same
    /// `staleRef` and `invalidRequest` errors an action on the ref would meet.
    @_spi(Check)
    public func checkedResolve(_ ref: String, in tab: TabID, timeout: Duration = .seconds(5)) async throws(EngineError) -> CheckedRead.Ref {
        let target = try await readerBridge(for: tab).resolve(ref, timeout: timeout)
        return CheckedRead.Ref(ref: ref, line: target.line)
    }

    /// Runs WebKit's identity check of the point route (ofs-vhe.8, `NodeIdentity`) on `ref`'s element alone, as a click
    /// at the ref runs it before anything is sent, and times it: whether it ran and passed (false: WebKit could not
    /// confirm or the SPI is missing), and its milliseconds. Nil when the line has no uid or no script ref. Throws
    /// what the click would: `staleRef`, or `targetRefused(ref, reason: .identityMismatch)`.
    @_spi(Check)
    public func checkedIdentity(_ ref: String, in tab: TabID, timeout: Duration = .seconds(10)) async throws(EngineError)
        -> (checked: Bool, milliseconds: Double)? {
        guard let timed = try await readerBridge(for: tab).timedIdentity(ref, timeout: timeout) else { return nil }
        let parts = timed.duration.components
        return (timed.checked, Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15)
    }

    /// Runs `expression` in Offstage's world in the held read's frame `key`, with `offstageReader` in scope (installed
    /// first if missing) and `arguments` bound as variables, and returns its value. Throws
    /// `staleRef(key, reason: .documentChanged)` when the frame holds another document now or is gone, and
    /// `invalidRequest` for a key the held read does not have.
    @_spi(Check)
    public func checkedScript(_ expression: String, arguments: [String: Any] = [:], inFrame key: String, of tab: TabID,
                              timeout: Duration = .seconds(10)) async throws(EngineError) -> Any? {
        let bridge = try readerBridge(for: tab)
        guard let frame = bridge.held?.frame(key: key) else { throw .invalidRequest("the held read has no frame \(key)") }
        do {
            return try await ReaderScript.call(expression, arguments: arguments, in: bridge.webView, frame: frame.info,
                                               world: bridge.world, documentId: frame.key, timeout: timeout)
        } catch {
            if ReaderFrames.isStaleDocument(error) || ReaderFrames.isFrameGone(error) { throw .staleRef(key, reason: .documentChanged) }
            throw error
        }
    }
}
