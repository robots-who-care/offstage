import Foundation
import MCP
import OffstageEngine

/// The `screenshot` tool (ofs-5uz.11; docs/architecture.md, "The screenshot tool"):
/// a PNG of the tab's viewport, or of one element, saved to the session's spill folder.
///
/// - **To a file only.** The reply is one outcome line, then the file's path and its size in pixels and bytes
///   (`ReplyImage`, which the response contract saves). Nothing of the image is in the reply: no base64 and no image
///   block, so a screenshot costs the agent a few lines; it opens the file when it needs to look. Names never collide:
///   `screenshot-<milliseconds>-<random>.png` in the session's own folder, written with `O_EXCL`.
/// - **Targets.** `viewport` (the default) is what the tab's view shows now, at one pixel per CSS pixel. `element` needs
///   `ref` from a read, resolved with the stale checks of every action, and captures the element's box cut to the
///   viewport (and to the frames it is in): an element with no part in view is scrolled into view first, and the reply
///   says so.
/// - **Guards.** The engine refuses it while a fill lock is held, and drops an image taken while one engaged
///   (`EngineError.fillLocked`). A held dialog fails it at once.
/// - **Rendering.** Captured hidden, with no window. A hidden page loads no video and runs no animation frames, so when
///   the hidden capture holds a video with no frame or a canvas that came out one flat color, the engine takes the page
///   live in its parked window (alpha 0, never on a display) for a second capture and back, and the reply says what that
///   cost (`ScreenshotRendering`: usually a reload). What is still a flat canvas or a video with no frame is named as
///   possibly blank.
public struct ScreenshotTool: ToolRunning {
    /// The whole call: a capture is about 10 ms, the scan for videos at most 3 s, and the live detour for a video about
    /// 0.6 s to go live, up to 3 s for the video and a reload back.
    public static let timeout: Duration = .seconds(20)
    /// The most possibly blank areas one reply lists.
    static let maximumGapsListed = 8

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let timeout: Duration

    public init(engine: any BrowserEngine, tabs: any TabResolving, timeout: Duration = ScreenshotTool.timeout) {
        self.engine = engine
        self.tabs = tabs
        self.timeout = timeout
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let arguments = ToolArguments(call.arguments)
        let target = try Self.target(from: arguments)
        let tab = try await tabs.resolveTab(for: call.caller, requested: arguments.string("tab"))
        let reply: ToolReply
        do throws(EngineError) {
            reply = Self.reply(for: try await engine.screenshot(target, in: tab.tab, timeout: timeout), target: target)
        } catch {
            reply = Self.reply(for: error, target: target, timeout: timeout)
        }
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Arguments

    static func target(from arguments: ToolArguments) throws(EngineError) -> ScreenshotTarget {
        let ref = try arguments.string("ref")?.trimmingCharacters(in: .whitespaces)
        switch try arguments.string("target") {
        case nil, "viewport":
            if let ref, !ref.isEmpty {
                throw .invalidRequest("ref names an element, but the target is the viewport: set target to element to capture "
                    + "that element, or leave ref out to capture the viewport")
            }
            return .viewport
        case "element":
            guard let ref, !ref.isEmpty else {
                throw .invalidRequest("an element screenshot needs ref: the element's ref from a snapshot read of the page")
            }
            return .element(ref: ref)
        case let other?:
            throw .invalidRequest("target must be viewport or element, not \"\(other.count > 40 ? String(other.prefix(40)) + "…" : other)\"")
        }
    }

    // MARK: Reply

    static func reply(for shot: Screenshot, target: ScreenshotTarget) -> ToolReply {
        let what: String
        switch target {
        case .viewport: what = "the viewport (\(shot.area.sizeText) CSS pixels)"
        case .element(let ref):
            what = "ref \(ref) (\(shot.area.sizeText) CSS pixels at \(Int(shot.area.x.rounded())),\(Int(shot.area.y.rounded())) in the viewport)"
        }
        var details: [String] = []
        if shot.scrolledIntoView {
            details.append("Scrolled the element into view first: no part of it was in the viewport. The page can see that scroll.")
        }
        if shot.cutToViewport {
            details.append("Cut to the viewport: only the part of the element inside the viewport, and inside the frames it is in, "
                + "is in the image.")
        }
        if let rendering = shot.rendering { details.append(renderingLine(rendering)) }
        if let gaps = gapsLine(shot.possiblyBlank) { details.append(gaps) }
        let image = ReplyImage(data: shot.png, label: "screenshot", contents: "the screenshot", fileExtension: "png",
                               pixelWidth: shot.pixelWidth, pixelHeight: shot.pixelHeight)
        return ToolReply(outcome: "Took a screenshot of \(what) and saved it as a PNG.", details: details, image: image)
    }

    /// What a page that needed rendering cost (`ScreenshotRendering`), in Offstage's words.
    static func renderingLine(_ rendering: ScreenshotRendering) -> String {
        var held: [String] = []
        if rendering.videos > 0 {
            held.append((rendering.videos == 1 ? "1 video" : "\(rendering.videos) videos") + " with no frame (a hidden page loads no video)")
        }
        if rendering.canvases > 0 {
            held.append((rendering.canvases == 1 ? "1 canvas" : "\(rendering.canvases) canvases") + " that came out one flat color (a "
                + "hidden page runs no animation frames)")
        }
        let seconds = String(format: "%.1f s", rendering.elapsedMilliseconds / 1000)
        var line = "The hidden capture held \(held.joined(separator: " and ")), "
        if rendering.capturedLive {
            line += "so the page rendered for this capture (in its hidden window, off every display; \(seconds))."
        } else {
            line += "and the page could not render for this capture (\(rendering.notRenderedReason ?? "-")), so the image is the hidden one."
        }
        if rendering.pageReloaded {
            line += " Its page was loaded again (the same address; the session's logins are kept) to return it to hidden: what it held "
                + "only in memory is gone, and refs from before are stale, so read the page again."
        } else if let kept = rendering.keptViewReason {
            line += " It is hidden again but kept the view it rendered in, so it will not be suspended: \(kept)."
        }
        return line
    }

    /// The areas that may be blank, in the image's own CSS pixels from its top-left corner; nil when there are none.
    static func gapsLine(_ gaps: [ScreenshotGap]) -> String? {
        guard !gaps.isEmpty else { return nil }
        let listed = gaps.prefix(maximumGapsListed).map { gap in
            let place = "at \(Int(gap.box.x.rounded())),\(Int(gap.box.y.rounded())) (\(gap.box.sizeText))"
            switch gap.kind {
            case .videoWithoutFrame: return "a video \(place) had no frame to show"
            case .flatCanvas: return "a canvas \(place) came out one flat color"
            }
        }
        let more = gaps.count > maximumGapsListed ? "; and \(gaps.count - maximumGapsListed) more" : ""
        var line = "May be blank in the image (CSS pixels from its top-left corner): " + listed.joined(separator: "; ") + more + "."
        if gaps.contains(where: { $0.kind == .flatCanvas }) {
            line += " A canvas the page draws in animation frames (most WebGL scenes, animated charts) stays empty while the page is "
                + "hidden; a canvas the page left empty or filled with one color looks the same."
        }
        return line
    }

    /// A fill lock's refusal reads exactly as read's and evaluate's (`EngineToolCall.message`), so every tool the lock refuses
    /// answers with the same words (ofs-5uz.12).
    static func reply(for error: EngineError, target: ScreenshotTarget, timeout: Duration) -> ToolReply {
        switch error {
        case .targetRefused(let ref, let reason):
            let why: String
            switch reason {
            case .noBox: why = "the element has no visible box (it is not rendered, collapsed, or empty), so there is nothing to capture"
            case .outOfView: why = "no part of the element could be brought into the viewport, even after scrolling it into view"
            default: why = reason.description
            }
            return .failure("No screenshot of ref \(ref): \(why). \(EngineToolCall.hint(forRefusal: reason))")
        case .timedOut:
            let seconds = Int(timeout.components.seconds)
            return .failure("The screenshot did not finish within \(seconds) seconds, so nothing was saved. The page may be busy; "
                + "read it to see its state, then try again.")
        default:
            return .failure(EngineToolCall.message(for: error))
        }
    }
}
