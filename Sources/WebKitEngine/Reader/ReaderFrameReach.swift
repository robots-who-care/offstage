import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// What input at an element inside a frame needs from WebKit's private API, and the capability error when it is missing
/// (ofs-285.1, spike 9).
///
/// The reader reaches every frame by public API: a JS handle of the frame's window in Offstage's private world and
/// `WKJSHandle.windowProxyFrame`, which gives the frame's `WKFrameInfo` for script calls, cross-origin frames included. Two
/// private calls do the rest:
///
/// - `frames.additional-frames` (the extraction configuration's additional frames, declared in the SPI header): WebKit's extraction includes a
///   cross-origin frame's elements, with node ids, only when the frame is passed in. Without it a snapshot read leaves
///   cross-origin frames out and says so (`ReaderBridge.crossOriginFramesLeftOut`); a text or markdown read still reads
///   them by script.
/// - `frames.convert-rect` (the web view's frame-to-main-frame rect conversion, declared in the SPI header; 0 px error
///   in spike 9): places a frame in the main frame's viewport, which a click, hover or element screenshot inside a
///   frame needs. Without it those fail with a capability error before anything is sent (`requiredOffset`):
///   "cross-origin frame not reachable" for a frame of another origin, or below one, and "frame not reachable" for a
///   same-origin one. Input by WebKit's node id (a paste-style fill, a select, a key press at the element) needs no
///   place and still works.
///
/// No route does better without the mapping: the NSEvent and script routes take the point route's checked point too, so
/// the error is the action's answer, never a reason to try another route.
extension ReaderBridge {
    /// The words every capability error for an unreachable cross-origin frame starts with.
    static let crossOriginFrameUnreachable = "cross-origin frame not reachable"
    /// The same for a frame of the page's own origin.
    static let frameUnreachable = "frame not reachable"

    /// The degraded line of a snapshot read that left `count` cross-origin frames out for want of `frames.additional-frames`.
    static func crossOriginFramesLeftOut(_ count: Int) -> String {
        "\(crossOriginFrameUnreachable): \(count) cross-origin \(count == 1 ? "frame" : "frames") left out, because "
            + "\(SPIFeature.frameExtraction.rawValue) is unavailable"
    }

    /// Whether `frame`, or a frame above it, has another origin than the main frame's.
    func chainIsCrossOrigin(_ frame: ReaderReadFrame, in held: ReaderRead) -> Bool {
        var current: ReaderReadFrame? = frame
        var depth = 0
        while let checked = current, depth <= ReaderFrames.maximumDepth + 1 {
            if checked.isCrossOrigin { return true }
            current = checked.parentKey.flatMap { held.frame(key: $0) }
            depth += 1
        }
        return false
    }

    /// The capability error for input at `label` (a ref, or a point's label) inside a frame that cannot be placed in the page
    /// because `frames.convert-rect` is unavailable. Nothing was sent.
    static func frameUnreachableError(_ label: String, crossOrigin: Bool) -> EngineError {
        let words = crossOrigin ? crossOriginFrameUnreachable : frameUnreachable
        let kind = crossOrigin ? "a cross-origin frame" : "a frame"
        return .capabilityUnavailable("\(words): \(label) is inside \(kind), and placing a frame in the page needs WebKit's "
            + "\(SPIFeature.frameRectConversion.rawValue), which is unavailable on this Mac; nothing was sent. Input by node "
            + "(fill, select, press at the element) still reaches it")
    }

    /// `liveOffset` for a frame of the held read that input at `ref` must cross: the capability error when WebKit's mapping
    /// is unavailable (see the type's notes), `frameUnmapped` when it is there but could not place the frame.
    func requiredOffset(of frame: ReaderReadFrame, in held: ReaderRead, ref: String) async throws(EngineError) -> CGPoint {
        guard frame.info != nil else { return .zero }
        guard SPIFeatures.of(webView).isUsable(.frameRectConversion) else {
            throw Self.frameUnreachableError("ref \(ref)", crossOrigin: chainIsCrossOrigin(frame, in: held))
        }
        guard let offset = await liveOffset(of: frame.info) else { throw .targetRefused(ref, reason: .frameUnmapped) }
        return offset
    }

    /// Whether `info`'s security origin differs from the main frame's address, for input at a point, whose frames come from
    /// no read. An opaque or unknown origin counts as another.
    func isCrossOrigin(_ info: WKFrameInfo) -> Bool {
        let origin = info.securityOrigin
        guard let main = webView.url, let scheme = main.scheme, let host = main.host(), !origin.host.isEmpty else { return true }
        let port = main.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : 0)
        let framePort = origin.port == 0 ? (origin.protocol == "https" ? 443 : origin.protocol == "http" ? 80 : 0) : origin.port
        return origin.protocol != scheme || origin.host != host || framePort != port
    }
}
