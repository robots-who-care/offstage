import CoreGraphics
import Foundation
import OffstageEngine
import WebKit

/// An element's box for the screenshot tool (ofs-5uz.11), in the main frame's viewport, CSS pixels.
struct ReaderElementBox: Equatable, Sendable {
    /// The element's whole border box, its frames' places included.
    let box: CGRect
    /// Its part inside its own frame's viewport, each frame above it and the main viewport: what a capture can hold.
    let visible: CGRect
    /// The element was scrolled into view first (no part of it was in the viewport).
    let scrolled: Bool
    /// Some of the box lies outside `visible`.
    var isCut: Bool { visible.width.rounded() < box.width.rounded() || visible.height.rounded() < box.height.rounded() }
}

/// The screenshot tool's element box (docs/architecture.md, "The screenshot tool"), built on the point route's steps
/// (`ReaderPointRoute.swift`):
///
/// 1. **Resolve** the ref against the held read with the bridge's stale checks, as every action does: a stale or unknown
///    ref fails as it does for click. A line with no script ref is `unreachable`.
/// 2. **Identity** for a uid line: WebKit's check that the element the reader holds is the node the read named.
/// 3. **Box**, in the element's frame, from Offstage's private world (`offstageReader.box`: `getBoundingClientRect`, which
///    page script cannot replace for it), cut to that frame's viewport.
/// 4. **Frames above**: the box moves to the main frame by WebKit's own mapping (`liveOffset`, `frames.convert-rect`) and is
///    cut to each frame above's viewport, then to the main viewport.
/// 5. **Scroll**: when no part is left, the element is scrolled to the centre (which scrolls every frame above it) and
///    steps 3 and 4 run once more; still nothing is `outOfView`. A box with no area is `noBox`.
extension ReaderBridge {
    func elementBox(_ ref: String, viewport: CGSize, timeout: Duration) async throws(EngineError) -> ReaderElementBox {
        let deadline = ContinuousClock.now + timeout
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "finding the element's box") }
            return left
        }
        let target = try await resolve(ref, timeout: timeout)
        guard let scriptRef = target.scriptRef, let frame = target.frame, let held else { throw .targetRefused(ref, reason: .unreachable) }
        if let uid = target.line.uid {
            _ = try await checkIdentity(of: scriptRef, uid: uid, in: frame, ref: ref, timeout: try remaining())
        }
        let first = try await measureBox(ref: ref, scriptRef: scriptRef, frame: frame, held: held, viewport: viewport, scroll: false,
                                         timeout: try remaining())
        guard first.box.width > 0, first.box.height > 0 else { throw .targetRefused(ref, reason: .noBox) }
        guard !Self.hasArea(first.visible) else { return first }
        let second = try await measureBox(ref: ref, scriptRef: scriptRef, frame: frame, held: held, viewport: viewport, scroll: true,
                                          timeout: try remaining())
        guard second.box.width > 0, second.box.height > 0 else { throw .targetRefused(ref, reason: .noBox) }
        guard Self.hasArea(second.visible) else { throw .targetRefused(ref, reason: .outOfView) }
        return second
    }

    /// At least one whole pixel each way: a sliver thinner than that captures nothing.
    static func hasArea(_ rect: CGRect) -> Bool {
        !rect.isNull && rect.width >= 1 && rect.height >= 1
    }

    /// Steps 3 and 4 once.
    private func measureBox(ref: String, scriptRef: String, frame: ReaderReadFrame, held: ReaderRead, viewport: CGSize, scroll: Bool,
                            timeout: Duration) async throws(EngineError) -> ReaderElementBox {
        let reply = try await callInFrame("offstageReader.box(ref, { scroll })", ["ref": scriptRef, "scroll": scroll], frame: frame,
                                          ref: ref, timeout: timeout)
        guard let object = reply as? [String: Any] else { throw .scriptFailed("the reader script returned no box") }
        try Self.throwIfStale(object, ref: ref)
        guard object["status"] as? String == "ok", let rect = Self.rect(object["rect"]),
              let frameViewport = Self.size(object["viewport"]) else {
            throw .scriptFailed("the reader script's box had no rectangle")
        }
        var box = rect
        var visible = rect.intersection(CGRect(origin: .zero, size: frameViewport))
        if !frame.isMainFrame {
            guard let offset = await liveOffset(of: frame.info) else { throw .targetRefused(ref, reason: .frameUnmapped) }
            box = box.offsetBy(dx: offset.x, dy: offset.y)
            visible = visible.offsetBy(dx: offset.x, dy: offset.y)
            var child = frame
            var depth = 0
            while let parentKey = child.parentKey {
                depth += 1
                guard depth <= ReaderFrames.maximumDepth + 1, let parent = held.frame(key: parentKey) else {
                    throw .targetRefused(ref, reason: .frameUnmapped)
                }
                // The main frame's viewport is the web view's, applied below.
                if !parent.isMainFrame {
                    guard let parentOffset = await liveOffset(of: parent.info) else { throw .targetRefused(ref, reason: .frameUnmapped) }
                    let size = try await callInFrame("offstageReader.viewportSize()", [:], frame: parent, ref: ref, timeout: timeout)
                    guard let parentViewport = Self.size(size) else { throw .scriptFailed("the reader script gave no viewport size") }
                    visible = visible.intersection(CGRect(origin: parentOffset, size: parentViewport))
                }
                child = parent
            }
        }
        visible = visible.intersection(CGRect(origin: .zero, size: viewport))
        return ReaderElementBox(box: box, visible: visible, scrolled: object["scrolled"] as? Bool ?? scroll)
    }

    static func size(_ value: Any?) -> CGSize? {
        guard let object = value as? [String: Any], let width = (object["width"] as? NSNumber)?.doubleValue,
              let height = (object["height"] as? NSNumber)?.doubleValue else { return nil }
        return CGSize(width: width, height: height)
    }
}

/// A video or canvas of the page for the screenshot tool (ofs-5uz.11): its part inside its frames' viewports and the main
/// viewport, in the main frame's viewport, CSS pixels.
struct ScreenshotMediaItem: Equatable, Sendable {
    enum Kind: String, Sendable {
        case video, canvas
    }

    let kind: Kind
    let box: CGRect
    /// A video the page started, or set to autoplay, that has a source.
    let wantsToPlay: Bool
    /// A video with a frame to show (HAVE_CURRENT_DATA or more).
    let hasFrame: Bool

    /// A video a capture cannot show until the page renders: it wants to play and has no frame. A hidden page loads no
    /// media, so its videos stay this way (measured: readyState 0 hidden, 4 within a second live).
    var needsRendering: Bool { kind == .video && wantsToPlay && !hasFrame }
}

extension ReaderBridge {
    /// The page's videos and canvases with a part inside `viewport` (`offstageReader.media` in every frame the reader
    /// reaches, each mapped by WebKit as the point route maps it and cut to its frames' viewports). Only reads. A frame that
    /// does not answer, or that WebKit cannot place, is left out: this is advice for the reply, never a reason to fail.
    func media(viewport: CGSize, timeout: Duration) async -> [ScreenshotMediaItem] {
        let deadline = ContinuousClock.now + timeout
        let frames = ReaderFrames(webView: webView, world: world)
        guard let list = try? await frames.enumerate(timeout: timeout) else { return [] }
        var clips: [String: CGRect] = [:]
        var items: [ScreenshotMediaItem] = []
        let main = CGRect(origin: .zero, size: viewport)
        for frame in list.frames {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { break }
            guard let reply = try? await frames.call("offstageReader.media()", in: frame, timeout: left) as? [String: Any],
                  let size = Self.size(reply["viewport"]) else { continue }
            let offset: CGPoint
            let clip: CGRect
            if frame.isMainFrame {
                offset = .zero
                clip = main.intersection(CGRect(origin: .zero, size: size))
            } else {
                guard let parentKey = frame.parentKey, let parentClip = clips[parentKey], let place = await liveOffset(of: frame.info) else {
                    continue
                }
                offset = place
                clip = parentClip.intersection(CGRect(origin: place, size: size))
            }
            clips[frame.key] = clip
            for case let item as [String: Any] in reply["items"] as? [Any] ?? [] {
                guard let kind = (item["kind"] as? String).flatMap(ScreenshotMediaItem.Kind.init(rawValue:)),
                      let rect = Self.rect(item["rect"]) else { continue }
                let box = rect.offsetBy(dx: offset.x, dy: offset.y).intersection(clip)
                guard Self.hasArea(box) else { continue }
                items.append(ScreenshotMediaItem(kind: kind, box: box, wantsToPlay: item["wantsToPlay"] as? Bool ?? false,
                                                 hasFrame: item["hasFrame"] as? Bool ?? false))
            }
        }
        return items
    }
}
