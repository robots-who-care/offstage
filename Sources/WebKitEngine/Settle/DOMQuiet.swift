import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The DOM-quiet script (`Settle/offstage-dom-quiet.js`, compiled in by `ReaderScriptPlugin`): a MutationObserver
/// in the agent's private world, in every frame from document start, that notes when the DOM last changed. Read on
/// demand, with each frame's own `performance.now()`, so no page-side timer is involved (docs/architecture.md,
/// "Settle signals").
@MainActor
enum DOMQuietScript {
    /// The script's `VERSION`. A test checks that the two agree.
    static let version = 1
    static let globalName = "offstageDOMQuiet"
    static var source: String { DOMQuietScriptSource.text }

    /// The script as a document-start user script for every frame of the agent world.
    static func userScript(in world: WKContentWorld = WebViewFactory.agentWorld) -> WKUserScript {
        WKUserScript(source: ScriptSourceTap.sent(source), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
    }

    /// An expression for `ReaderScript.body(returning:)`: installs the script when this version is missing (a frame
    /// the user script missed; its quiet then counts from now), then returns the frame's reading and its child
    /// frames' windows (`offstageReader.frames()`).
    static let readExpression = """
        (() => {
          const quietWasPresent = !!globalThis.\(globalName) && globalThis.\(globalName).version === \(version);
          if (!quietWasPresent) {
        \(DOMQuietScriptSource.text)
          }
          return Object.assign({ quietWasPresent, frames: offstageReader.frames() }, \(globalName).read());
        })()
        """
}

/// One read of every frame's DOM-quiet state.
struct DOMQuietReading {
    /// When the read began: every frame's answer was computed after this.
    let began: ContinuousClock.Instant
    /// When the read finished.
    let at: ContinuousClock.Instant
    /// The latest DOM change in any frame read, placed on this process's clock: each frame's time since its last
    /// change subtracted from when its answer arrived (so a change is never placed earlier than it happened). Nil
    /// when the main frame did not answer.
    let lastChange: ContinuousClock.Instant?
    /// The shortest time since its last change that any frame read reported, measured on that frame's own clock: how
    /// long the page itself says its DOM has been quiet. Nil when the main frame did not answer.
    let leastQuiet: Duration?
    let framesRead: Int
    let framesOmitted: Int
    /// Why the main frame could not be read, when it could not.
    let failure: EngineError?

    /// Whether this reading by itself shows the DOM quiet for `window`: every frame read reported at least the window
    /// since its last change, and, when quiet must count from `start`, the read began at least the window after it
    /// (each frame answered later still). Time that passed on this side after the read is not counted: the page said
    /// nothing about it, and a main thread held between the answer and the check must not pass for quiet (ofs-faf.37).
    func showsQuiet(for window: Duration, countingFrom start: ContinuousClock.Instant?) -> Bool {
        guard failure == nil, lastChange != nil, let leastQuiet else { return false }
        return leastQuiet >= window && (start.map { began - $0 >= window } ?? true)
    }
}

/// Reads the DOM-quiet state of a page's frames: one `callAsyncJavaScript` per frame, breadth first from the main
/// frame, within the reader's frame bounds (`ReaderFrames.maximumSubframes`, `maximumDepth`). Each call also
/// returns the frame's child windows, which `WKJSHandle.windowProxyFrame` turns into frames (public API; it reaches
/// cross-origin frames, spike 9), so there is no separate enumeration.
@MainActor
struct DOMQuietReader {
    let webView: WKWebView
    var world: WKContentWorld = WebViewFactory.agentWorld
    /// One frame's call at most.
    var frameTimeout: Duration = .seconds(2)

    func read(within timeout: Duration) async -> DOMQuietReading {
        let began = ContinuousClock.now
        let deadline = began + max(timeout, .milliseconds(50))
        let main: FrameReply
        do {
            main = try await describe(nil, deadline: deadline)
        } catch {
            return DOMQuietReading(began: began, at: .now, lastChange: nil, leastQuiet: nil, framesRead: 0, framesOmitted: 0, failure: error)
        }
        var lastChange = main.lastChange
        var leastQuiet = main.quiet
        var read = 1
        var omitted = 0
        var queue: [(depth: Int, children: [WKJSHandle?])] = [(0, main.children)]
        while !queue.isEmpty {
            let (depth, children) = queue.removeFirst()
            for handle in children {
                guard let handle else { continue }
                guard depth < ReaderFrames.maximumDepth, read - 1 < ReaderFrames.maximumSubframes, ContinuousClock.now < deadline,
                      let info = await Self.frameInfo(for: handle),
                      let reply = try? await describe(info, deadline: deadline) else {
                    omitted += 1
                    continue
                }
                read += 1
                lastChange = max(lastChange, reply.lastChange)
                leastQuiet = min(leastQuiet, reply.quiet)
                queue.append((depth + 1, reply.children))
            }
        }
        return DOMQuietReading(began: began, at: .now, lastChange: lastChange, leastQuiet: leastQuiet, framesRead: read,
                               framesOmitted: omitted, failure: nil)
    }

    private struct FrameReply {
        let lastChange: ContinuousClock.Instant
        /// The frame's own `sinceMs`.
        let quiet: Duration
        let children: [WKJSHandle?]
    }

    private func describe(_ frame: WKFrameInfo?, deadline: ContinuousClock.Instant) async throws(EngineError) -> FrameReply {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw .timedOut(operation: "DOM-quiet read") }
        let value = try await ReaderScript.call(DOMQuietScript.readExpression, in: webView, frame: frame, world: world,
                                                timeout: min(remaining, frameTimeout))
        let arrived = ContinuousClock.now
        guard let reply = value as? [String: Any], let since = (reply["sinceMs"] as? NSNumber)?.doubleValue, since.isFinite else {
            throw .scriptFailed("the DOM-quiet reading was not an object")
        }
        let children = (reply["frames"] as? [Any] ?? []).map { $0 as? WKJSHandle }
        let quiet = Duration.milliseconds(max(0, since))
        return FrameReply(lastChange: arrived - quiet, quiet: quiet, children: children)
    }

    private static func frameInfo(for handle: WKJSHandle) async -> WKFrameInfo? {
        let boxed: QuietFrameBox? = try? await awaitCallback("window proxy frame", timeout: .seconds(2)) { done in
            handle.getWindowProxyFrame { frame in done(QuietFrameBox(frame)) }
        }
        return boxed?.frame ?? nil
    }
}

/// Carries a frame across the completion-handler boundary; only touched on the main actor.
private struct QuietFrameBox: @unchecked Sendable {
    let frame: WKFrameInfo?
    init(_ frame: WKFrameInfo?) { self.frame = frame }
}
