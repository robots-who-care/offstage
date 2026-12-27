import Foundation
import SPIGuard
import WebKit

/// An element found for a click by location, in main-frame viewport coordinates.
struct LocatedElement {
    let frame: ProbeFrame
    let point: CGPoint
    let details: [String: Any]
    /// A `<select>`, date, time, color or datalist control: clicking one can open a native picker.
    let isPicker: Bool

    func json(fullURLs: Bool) -> [String: Any] {
        details.merging(["frame": frame.json(fullURLs: fullURLs),
                         "point": ["x": point.x.rounded(), "y": point.y.rounded()]]) { $1 }
    }
}

/// What to look for: a CSS selector or visible text, the `nth` match, optionally in one frame.
struct ElementQuery {
    var selector: String?
    var text: String?
    var nth = 0
    var frameIndex: Int?

    var summary: String { selector.map { "selector \($0)" } ?? "text \"\(text ?? "")\"" }
}

/// Finds an element in any frame and maps its center to the main frame, scrolling every
/// enclosing frame so the point lands in the viewport: the input SPI clicks by location.
@MainActor
struct ElementLocator {
    let webView: WKWebView
    private var scripting: FrameScripting { FrameScripting(webView: webView) }

    func locate(_ query: ElementQuery) async throws -> LocatedElement {
        let frames = await scripting.enumerate()
        for frame in try candidates(in: frames, query.frameIndex) {
            guard let probe = try? await find(query, in: frame, scroll: false), probe["found"] as? Bool == true else { continue }
            try await scrollAncestors(of: frame, in: frames)
            let found = try await find(query, in: frame, scroll: true)
            return try await mainFramePosition(of: found, in: frame)
        }
        throw ProbeError.notFound("no visible element with \(query.summary) in \(frames.count) frame(s)")
    }

    private func candidates(in frames: [ProbeFrame], _ index: Int?) throws(ProbeError) -> [ProbeFrame] {
        guard let index else { return frames }
        guard frames.indices.contains(index) else { throw .notFound("frame \(index); the page has \(frames.count)") }
        return [frames[index]]
    }

    private func find(_ query: ElementQuery, in frame: ProbeFrame, scroll: Bool) async throws -> [String: Any] {
        let arguments: [String: Any] = ["selector": query.selector ?? NSNull(), "text": query.text ?? "",
                                        "nth": query.nth, "scroll": scroll]
        guard let result = try await scripting.run(ProbeScripts.findElement, arguments, in: frame.info) as? [String: Any] else {
            throw ProbeError.invalid("the finder returned nothing in frame \(frame.index)")
        }
        return result
    }

    /// Scrolls each frame element on the path from the main frame down to `frame` into view.
    private func scrollAncestors(of frame: ProbeFrame, in frames: [ProbeFrame]) async throws {
        var chain: [ProbeFrame] = []
        var current = frame
        while let parentIndex = current.parent {
            chain.insert(current, at: 0)
            current = frames[parentIndex]
        }
        for child in chain {
            guard let parentIndex = child.parent, let element = child.elementIndex else { continue }
            _ = try await scripting.run(ProbeScripts.scrollFrameElement, ["index": element], in: frames[parentIndex].info)
        }
    }

    private func mainFramePosition(of found: [String: Any], in frame: ProbeFrame) async throws -> LocatedElement {
        let rect = CGRect(x: Self.number(found["left"]), y: Self.number(found["top"]),
                          width: Self.number(found["width"]), height: Self.number(found["height"]))
        var mainRect = rect
        if let info = frame.info { mainRect = try await SPIWebView(webView).convertRect(rect, from: info) }
        let point = CGPoint(x: mainRect.midX, y: mainRect.midY)
        guard CGRect(origin: .zero, size: webView.bounds.size).contains(point) else {
            throw ProbeError.notFound("the element's center \(point) is outside the \(webView.bounds.size) viewport after scrolling")
        }
        var details = found
        details["mainFrameRect"] = ["x": mainRect.minX.rounded(), "y": mainRect.minY.rounded(),
                                    "width": mainRect.width.rounded(), "height": mainRect.height.rounded()]
        return LocatedElement(frame: frame, point: point, details: details, isPicker: found["picker"] as? Bool ?? false)
    }

    private static func number(_ value: Any?) -> Double {
        (value as? NSNumber)?.doubleValue ?? 0
    }
}
