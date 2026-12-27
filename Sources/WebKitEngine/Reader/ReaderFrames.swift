import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// One frame of a page as the reader script saw it during `ReaderFrames.enumerate` (ofs-vhe.2).
struct ReaderFrame {
    /// The reader script's document id in this frame (`offstageReader.documentId`). It is the frame key for
    /// `ReaderJoin.tagCandidates(frame:frameKey:token:)` and the middle of every script ref the frame hands out
    /// (`s<key>.<n>`), so a ref names its frame. It is new for each document and after a back-forward restore, so a
    /// key from an earlier enumeration never matches a later document; `ReaderFrames.call` checks it.
    let key: String
    /// The frame for `callAsyncJavaScript` and for the extraction's `additionalFrames`; nil for the main frame.
    /// A `WKFrameInfo` follows its frame element through navigation (spike 9), which is why calls check `key`.
    let info: WKFrameInfo?
    /// Where the frame sits: [] for the main frame, [2, 0] for the first frame inside the main frame's third (in the
    /// order of `offstageReader.frames()`: the document's frames, then each readable shadow root's).
    let path: [Int]
    /// The parent frame's key; nil for the main frame.
    let parentKey: String?
    /// The frame's address as its own script reads it (`location.href`: `about:blank` and `about:srcdoc` included).
    let url: URL?
    /// The frame's origin as its own script reads it (`self.origin`): "null" for an opaque origin, such as a
    /// sandboxed frame without allow-same-origin, where `WKFrameInfo.securityOrigin` reports the URL's origin
    /// instead (spike 9).
    let origin: String
    /// True when `origin` differs from the main frame's, always for an opaque origin. The extraction leaves out a
    /// cross-origin frame's nodes unless the frame is passed in `additionalFrames` (spike 9).
    let isCrossOrigin: Bool
    /// Whether this version of the reader script was already in the frame when it was enumerated (from the
    /// document-start user script, an earlier call in the same document, or a back-forward restore), rather than
    /// installed by the enumeration (the lazy path).
    let readerWasPresent: Bool

    var isMainFrame: Bool { path.isEmpty }
}

/// What `ReaderFrames.enumerate` found.
struct ReaderFrameList {
    /// The main frame first, then its descendants breadth first.
    let frames: [ReaderFrame]
    /// Frames with a window that are not in `frames`: a child of a listed frame that lay past `maximumSubframes`,
    /// `maximumDepth` or the timeout, or that did not answer. A left-out frame's own children are unknown and not
    /// counted, so this is a lower bound. Zero means every frame the listed documents hold is listed.
    let omitted: Int

    var isComplete: Bool { omitted == 0 }
}

/// Finds a page's frames through the reader script and calls the script in one of them (ofs-vhe.2), for the reader
/// bridge (ofs-vhe.3) and the text reader.
///
/// One `callAsyncJavaScript` per frame, breadth first from the main frame: it installs the reader script there if this
/// version is missing (the lazy path, for frames the user script missed), and returns the frame's document id,
/// origin and address plus a handle of the agent world for each child frame's window (`offstageReader.frames()`).
/// `WKJSHandle.windowProxyFrame` turns each handle into the child's `WKFrameInfo`: public API, and it reaches
/// cross-origin frames (spike 9). A subframe that does not answer is left out with its subtree; only a main frame
/// that does not answer is an error. Left-out frames are counted (`ReaderFrameList.omitted`), so a reader can say its
/// read is incomplete.
@MainActor
struct ReaderFrames {
    /// Frames beyond these bounds are not enumerated, so a page full of ads cannot stall a read. Both count below the
    /// main frame, which is always listed: at most 16 subframes, and frames at most 3 levels down.
    static let maximumSubframes = 16
    static let maximumDepth = 3
    /// One frame's call at most; a frame whose document went away never answers (spike 9).
    static let frameTimeout: Duration = .seconds(5)

    let webView: WKWebView
    var world: WKContentWorld = WebViewFactory.agentWorld

    private static let enumeration = """
        ({ documentId: offstageReader.documentId, present: \(ReaderScript.wasPresentName), origin: String(self.origin),
           url: String(location.href), frames: offstageReader.frames() })
        """

    /// The main frame, then at most `maximumSubframes` frames below it, breadth first and at most `maximumDepth`
    /// levels down, all within `timeout`. Installs the reader script in every frame it lists that lacked it. Throws only
    /// when the main frame does not answer.
    func enumerate(maximumSubframes: Int = Self.maximumSubframes, maximumDepth: Int = Self.maximumDepth,
                   timeout: Duration = .seconds(10)) async throws(EngineError) -> ReaderFrameList {
        let deadline = ContinuousClock.now + timeout
        let mainReply = try await describe(nil, deadline: deadline)
        let main = ReaderFrame(key: mainReply.documentId, info: nil, path: [], parentKey: nil, url: mainReply.url,
                               origin: mainReply.origin, isCrossOrigin: false, readerWasPresent: mainReply.present)
        var found = [main]
        var omitted = 0
        var queue: [(frame: ReaderFrame, children: [WKJSHandle?])] = [(main, mainReply.children)]
        while !queue.isEmpty {
            let (parent, children) = queue.removeFirst()
            // A null handle is an element with no window (an <object> showing an image): nothing to list or count.
            for (index, handle) in children.enumerated() {
                guard let handle else { continue }
                guard parent.path.count < maximumDepth, found.count - 1 < maximumSubframes, ContinuousClock.now < deadline,
                      let info = await Self.frameInfo(for: handle),
                      let reply = try? await describe(info, deadline: deadline) else {
                    omitted += 1
                    continue
                }
                let frame = ReaderFrame(key: reply.documentId, info: info, path: parent.path + [index], parentKey: parent.key,
                                        url: reply.url, origin: reply.origin,
                                        isCrossOrigin: reply.origin == "null" || reply.origin != main.origin,
                                        readerWasPresent: reply.present)
                found.append(frame)
                queue.append((frame, reply.children))
            }
        }
        return ReaderFrameList(frames: found, omitted: omitted)
    }

    /// Runs `expression` (see `ReaderScript.body(returning:)`) in `frame`, installing the script there first when
    /// this version is missing. Throws `scriptFailed` naming `ReaderScript.staleDocumentMessage` when the frame now
    /// holds another document than the one enumerated (it navigated, or came back from the back-forward cache):
    /// enumerate again then (`isStaleDocument`).
    func call(_ expression: String, arguments: [String: Any] = [:], in frame: ReaderFrame,
              timeout: Duration = .seconds(10)) async throws(EngineError) -> Any? {
        try await ReaderScript.call(expression, arguments: arguments, in: webView, frame: frame.info, world: world,
                                    documentId: frame.key, timeout: timeout)
    }

    /// True for the error `call` throws when the frame's document changed since enumeration.
    static func isStaleDocument(_ error: EngineError) -> Bool {
        if case .scriptFailed(let message) = error { return message.contains(ReaderScript.staleDocumentMessage) }
        return false
    }

    /// True for the error a call into a frame WebKit no longer has throws (`ReaderScript.frameGoneMessage`).
    static func isFrameGone(_ error: EngineError) -> Bool {
        if case .scriptFailed(let message) = error { return message == ReaderScript.frameGoneMessage }
        return false
    }

    // MARK: One frame

    private struct Reply {
        let documentId: String
        let present: Bool
        let origin: String
        let url: URL?
        let children: [WKJSHandle?]
    }

    private func describe(_ info: WKFrameInfo?, deadline: ContinuousClock.Instant) async throws(EngineError) -> Reply {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw .timedOut(operation: "frame enumeration") }
        let value = try await ReaderScript.call(Self.enumeration, in: webView, frame: info, world: world,
                                                timeout: min(remaining, Self.frameTimeout))
        guard let reply = value as? [String: Any], let documentId = reply["documentId"] as? String else {
            throw .scriptFailed("the reader script's frame description was not an object")
        }
        let children = (reply["frames"] as? [Any] ?? []).map { $0 as? WKJSHandle }
        return Reply(documentId: documentId, present: reply["present"] as? Bool ?? false,
                     origin: reply["origin"] as? String ?? "null", url: (reply["url"] as? String).flatMap(URL.init(string:)),
                     children: children)
    }

    /// The frame whose window `handle` (a handle of a world that may create them) stands for, or nil within 3 s.
    static func frameInfo(for handle: WKJSHandle) async -> WKFrameInfo? {
        let boxed: FrameBox? = try? await awaitCallback("window proxy frame", timeout: .seconds(3)) { done in
            handle.getWindowProxyFrame { frame in done(FrameBox(frame)) }
        }
        return boxed?.frame ?? nil
    }
}

/// Carries a frame snapshot across the completion-handler boundary; only touched on the main actor.
private struct FrameBox: @unchecked Sendable {
    let frame: WKFrameInfo?
    init(_ frame: WKFrameInfo?) { self.frame = frame }
}
