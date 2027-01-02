import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import Synchronization

/// The parts of a snapshot read that use neither the page nor the web view: the extraction JSON's parse and checks, the
/// render to lines, and the snapshot and text the read tool gets (ofs-7xb); `ReaderBridge` keeps the plan of the frame
/// calls, the parse of their replies and the merge beside the read, and `RetiredRefs` the retirement of a replaced read's
/// refs. Each runs off the main actor, on the caller's values, and gives back what the same code gave back on it.
///
/// Every session's calls go through the main actor, which WebKit also needs to deliver each script's and each
/// extraction's reply. On a page the size of Wikipedia's article these steps held it for about 240 ms of a 330 ms
/// snapshot read in one debug-build measurement, 200 ms of them in one job (the parse and the render): another session's
/// text read, about 2 ms alone, waited behind them. Off the main actor they leave it to the calls that need the page.
enum ReaderOffMain {
    /// Step 4's first half: the JSON parsed and checked, and what the frame attribution needs. `parsing` is the parse
    /// alone, in milliseconds.
    struct Analysis: Sendable {
        let document: ExtractionDocument
        let parsing: Double
        /// `ExtractionDocument.unreadableProblems`; when it is not empty the read goes to the DOM reader and the fields
        /// below are empty.
        let unreadable: [String]
        let shapeProblems: [String]
        /// `ReaderBridge.framePrefixes`.
        let framePrefixes: [String: String]
        /// `ReaderBridge.unattributedFrameNodes`.
        let unattributedFrames: [UnattributedFrame]
        /// `ReaderBridge.taggedFrameKeys`, read only when some frame node is unattributed; empty otherwise.
        let taggedFrameKeys: Set<String>
    }

    struct UnattributedFrame: Sendable {
        let uid: String
        let rect: CGRect
    }

    /// Parses and checks the extraction text: nil when it is not a JSON object (`ExtractionDocument.parse`).
    @concurrent
    static func analyze(_ text: String, appliedSwitches: [ExtractionSwitch: Bool]) async -> Analysis? {
        let started = ContinuousClock.now
        guard let document = ExtractionDocument.parse(text) else { return nil }
        let parsing = milliseconds(started.duration(to: .now))
        let unreadable = document.unreadableProblems(appliedSwitches: appliedSwitches)
        guard unreadable.isEmpty else {
            return Analysis(document: document, parsing: parsing, unreadable: unreadable, shapeProblems: [], framePrefixes: [:],
                            unattributedFrames: [], taggedFrameKeys: [])
        }
        let prefixes = ReaderBridge.framePrefixes(in: document.root)
        let unnamed = ReaderBridge.unattributedFrameNodes(in: document.root, framePrefixes: prefixes)
        return Analysis(document: document, parsing: parsing, unreadable: [],
                        shapeProblems: document.shapeProblems(appliedSwitches: appliedSwitches), framePrefixes: prefixes,
                        unattributedFrames: unnamed.map { UnattributedFrame(uid: $0.uid, rect: $0.rect) },
                        taggedFrameKeys: unnamed.isEmpty ? [] : ReaderBridge.taggedFrameKeys(in: document.root))
    }

    /// Step 4's second half: the lines (`ReaderRenderer.lines`), and for each whether the policy asks the script for its
    /// name (`ReaderMerge.isSuspect`, or every line under `.all`).
    @concurrent
    static func render(_ analysis: consuming Analysis, mainFrameKey: String?, framePrefixes: [String: String],
                       iframeKeys: [String: String], dropsEmptyRects: Bool,
                       policy: ReaderNamePolicy) async -> (lines: [ReaderLine], suspects: [Bool]) {
        let lines = ReaderRenderer.lines(of: analysis.document, mainFrameKey: mainFrameKey, framePrefixes: framePrefixes,
                                         iframeKeys: iframeKeys, dropsEmptyRects: dropsEmptyRects)
        return (lines, lines.map { policy == .all || ReaderMerge.isSuspect($0) })
    }

    /// The snapshot and the text of a held read, as the read tool gets them (`PageSnapshot(_:viewport:)`,
    /// `ReaderRead.text`).
    @concurrent
    static func snapshot(of source: ReaderRead.SnapshotSource, viewport: CGSize) async -> (snapshot: PageSnapshot, text: String) {
        (PageSnapshot(source, viewport: viewport), ReaderRenderer.format(source.lines, page: source.url))
    }

    static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
}

extension ReaderRead {
    /// What the snapshot and the text are built from, without the frames' `WKFrameInfo`, which belongs to the main actor.
    struct SnapshotSource: Sendable {
        struct Frame: Sendable {
            let key: String
            let url: URL?
            let path: [Int]
            let isCrossOrigin: Bool
        }

        let url: URL?
        let lines: [ReaderLine]
        let frames: [Frame]
        let omittedFrames: Int
        let degraded: [String]
        let source: ReaderSource
    }

    var snapshotSource: SnapshotSource {
        SnapshotSource(url: url, lines: lines,
                       frames: frames.map { SnapshotSource.Frame(key: $0.key, url: $0.url, path: $0.path, isCrossOrigin: $0.isCrossOrigin) },
                       omittedFrames: omittedFrames, degraded: degraded, source: source)
    }
}

/// Refs of reads a newer read replaced (`ReaderBridge`'s retired reads), kept off the main actor (ofs-7xb): the previous
/// read of a large page has thousands of refs, which took about 5 ms of the main actor to retire in a debug build.
final class RetiredRefs: Sendable {
    private struct State {
        var refs: [String: (number: Int, read: Int)] = [:]
        var order: [(read: Int, refs: [String])] = []
    }

    private let state = Mutex(State())
    /// How many retirements a ref outlives.
    let window: Int

    init(window: Int) { self.window = window }

    /// Keeps a read's refs, each with its document number (by its line's frame), for `window` retirements. A ref keeps
    /// the number from the latest read that had it, until that read leaves the window: an older read leaving takes
    /// nothing with it.
    func retire(sequence: Int, refIndex: [String: Int], lines: [ReaderLine], documentNumbers: [String: Int]) {
        state.withLock { state in
            var refs: [String] = []
            for (ref, index) in refIndex {
                guard let key = lines[index].frameKey, let number = documentNumbers[key] else { continue }
                if let kept = state.refs[ref], kept.read > sequence { continue }
                state.refs[ref] = (number, sequence)
                refs.append(ref)
            }
            state.order.append((sequence, refs))
            while state.order.count > window {
                let oldest = state.order.removeFirst()
                for ref in oldest.refs where state.refs[ref]?.read == oldest.read { state.refs[ref] = nil }
            }
        }
    }

    /// The document number of a retired ref.
    func number(for ref: String) -> Int? { state.withLock { $0.refs[ref]?.number } }
}
