import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The uid join measured in ofs-vhe.1 (the spike 6 uid join): from an extraction uid to its element in the
/// reader script's world, writing nothing into the page. The page-world mark `ElementMarker` uses writes an
/// attribute page script can see and redirect; this join does not.
///
/// One read, for the bridge (ofs-vhe.3) to drive:
/// 1. `tagCandidates` in each frame: the script returns its candidate elements as handles of its world, which
///    become client attributes `ofsj = "<frame key>|<index>"`. Frames must be known first: `ReaderFrames.enumerate`
///    lists them, and each `ReaderFrame.key` (the frame's document id) is its frame key.
/// 2. One extraction with every frame's attributes (`SPIWebView.extractText(_:additionalFrames:clientAttributes:)`,
///    cross-origin frames through `additionalFrames`).
/// 3. `tags(inJSON:)` reads each uid's frame key and index back from the JSON. The script takes the index as a
///    target (`offstageReader.names(token, [index, ...])`) in that frame.
/// 4. A uid no candidate covered (a container WebKit counts as interactive for its listeners, editing or
///    scrolling, which page script cannot see) falls back to WebKit's selector path, main frame only:
///    `selectorPaths(for:in:)`, then the target `{path: <json>}`. A subframe miss has no fallback that writes
///    nothing; none occurred on the corpus. The script resolves a path only when its selectors agree on one
///    element (`offstageReader.pathStatus` says why not: ambiguous, none, no-shadow-root or invalid).
/// 5. `release` in each frame once the read is merged. The script holds each read's candidates weakly, so a read
///    that is never released pins no element, but it stays in the script's list until four newer reads push it out.
///
/// The world decides what the join can reach: candidates in closed shadow roots only when the world was created
/// with `allowAccessingClosedShadowRoots`, as the agent world is (`WebViewFactory.agentWorld`). Without it a uid node
/// in a closed root is neither a candidate nor reachable by its selector path, so it stays unjoined.
@MainActor
struct ReaderJoin {
    /// The client attribute's key: short, and unlike any key WebKit's JSON uses.
    nonisolated static let attributeName = "ofsj"

    /// Where a uid node's element sits: the frame key given to `tagCandidates` and the candidate index there.
    struct Tag: Equatable, Sendable {
        let frameKey: String
        let index: Int
    }

    let webView: WKWebView
    /// The reader script's world. It must allow JS handle creation, and should allow reading closed shadow roots.
    var world: WKContentWorld = WebViewFactory.agentWorld

    /// Asks the script in `frame` (nil: main) for its candidates under `token`, and returns one client attribute
    /// per candidate, tagged `<frameKey>|<index>`. `frameKey` must not contain "|".
    ///
    /// The handles come `handleSlice` at a time, one script call each, pinned to `documentId` when given, with the whole
    /// `timeout` for them all: each call gets what is left of it, and once none is left the tagging fails as one call
    /// that timed out would (`EngineError.timedOut`, "reader script") without making another. WebKit makes a reply's
    /// handles on the main thread, which every session's calls wait for. A single reply of the 3,900 candidates of a page
    /// the size of Wikipedia's article held it for 11 to 22 ms; slices of 200 hold it for about 1 ms each, and the tagging
    /// takes about 10 ms longer in all (ofs-7xb).
    func tagCandidates(frame: WKFrameInfo? = nil, frameKey: String, token: String, documentId: String? = nil,
                       timeout: Duration = .seconds(10)) async throws(EngineError) -> [ExtractionClientAttribute] {
        let deadline = ContinuousClock.now + timeout
        func left() throws(EngineError) -> Duration {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw .timedOut(operation: "reader script") }
            return remaining
        }
        let reply = try await ReaderScript.call("offstageReader.enumerate(token, slice)", arguments: ["token": token, "slice": Self.handleSlice],
                                                in: webView, frame: frame, world: world, documentId: documentId, timeout: left())
        guard let first = reply as? [String: Any], let count = first["count"] as? Int, var values = first["handles"] as? [Any] else {
            throw .scriptFailed("the reader script's candidates were not a list")
        }
        while values.count < count {
            let slice = try await ReaderScript.call("offstageReader.handles(token, start, slice)",
                                                    arguments: ["token": token, "start": values.count, "slice": Self.handleSlice],
                                                    in: webView, frame: frame, world: world, documentId: documentId, timeout: left())
            guard let more = slice as? [Any], !more.isEmpty else { break }
            values += more
        }
        var attributes: [ExtractionClientAttribute] = []
        attributes.reserveCapacity(values.count)
        for (index, value) in values.enumerated() {
            guard let handle = value as? WKJSHandle else { continue }
            attributes.append(ExtractionClientAttribute(name: Self.attributeName, value: "\(frameKey)|\(index)", node: handle))
        }
        return attributes
    }

    /// How many candidate handles one script call of `tagCandidates` brings back.
    static let handleSlice = 200

    /// `tagCandidates(frame:frameKey:token:)` in an enumerated frame, with its key (`ReaderFrame.key`) as the frame key. Fails
    /// as `ReaderFrames.call` does (`ReaderFrames.isStaleDocument`) when the frame holds another document by now, so a
    /// tag never names a frame key its candidates do not belong to.
    func tagCandidates(in frame: ReaderFrame, token: String, timeout: Duration = .seconds(10)) async throws(EngineError) -> [ExtractionClientAttribute] {
        try await tagCandidates(frame: frame.info, frameKey: frame.key, token: token, documentId: frame.key, timeout: timeout)
    }

    /// Forgets the candidates the script in `frame` (nil: main) keeps under `token`. Returns whether it had them.
    @discardableResult
    func release(frame: WKFrameInfo? = nil, token: String, timeout: Duration = .seconds(10)) async throws(EngineError) -> Bool {
        try await ReaderScript.call("offstageReader.release(token)", arguments: ["token": token],
                                    in: webView, frame: frame, world: world, timeout: timeout) as? Bool ?? false
    }

    /// Every uid in the extraction JSON whose node carries the join's tag. Lone surrogates in page text are repaired first,
    /// as `ExtractionDocument.parse` repairs them (ofs-285.17).
    static func tags(inJSON text: String) -> [String: Tag] {
        guard let data = LoneSurrogates.repairedJSON(text).data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var tags: [String: Tag] = [:]
        var stack: [[String: Any]] = [root]
        while let node = stack.popLast() {
            if let uid = node["uid"] as? String, let value = node[attributeName] as? String, let tag = tag(from: value) {
                tags[uid] = tag
            }
            if let children = node["children"] as? [[String: Any]] { stack.append(contentsOf: children) }
        }
        return tags
    }

    /// The tag in a client attribute value, or nil.
    nonisolated static func tag(from value: String) -> Tag? {
        guard let bar = value.lastIndex(of: "|"), let index = Int(value[value.index(after: bar)...]) else { return nil }
        return Tag(frameKey: String(value[..<bar]), index: index)
    }

    /// WebKit's selector path for each main-frame uid (the join's fallback), by uid. Uids it has no path for, or
    /// that are in a subframe, are missing from the result. The lookups are two WebKit round trips each (about 1.2 ms
    /// a node, IPC-bound: the spike 6 uid join), so up to `batch` run at once.
    func selectorPaths(for uids: [String], in extraction: TextExtraction, batch: Int = 32) async -> [String: String] {
        let mainFrame = uids.filter { !$0.contains("_") }
        var paths: [String: String] = [:]
        var start = 0
        while start < mainFrame.count {
            let view = webView
            let lookups = mainFrame[start..<min(start + batch, mainFrame.count)].map { uid in
                (uid, Task { @MainActor () -> String? in
                    guard let handle = try? await extraction.handle(forNodeIdentifier: uid) else { return nil }
                    return try? await SPIWebView(view).selectorPath(for: handle)
                })
            }
            for (uid, lookup) in lookups { if let path = await lookup.value { paths[uid] = path } }
            start += batch
        }
        return paths
    }
}
