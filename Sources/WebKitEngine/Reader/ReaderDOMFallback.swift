import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// Why a read came from the DOM reader (ofs-xqd.23).
enum ReaderFallbackReason: Equatable, Sendable {
    /// The capability record says WebKit's text extraction cannot be used (`read.text-extraction`: its private call or its
    /// setting missing, or `OFFSTAGE_SPI_DISABLE` naming one), or the setting is off on this web view.
    case extractionUnavailable
    /// The extraction answered in a form the model cannot read (`ExtractionDocument.unreadableProblems`): not a JSON object,
    /// or JSON whose keys changed. The text names keys and counts, never page text.
    case extractionUnreadable(String)

    var fallback: PageSnapshot.Fallback {
        switch self {
        case .extractionUnavailable: .extractionUnavailable
        case .extractionUnreadable: .extractionUnreadable
        }
    }
}

/// Which reader took a read.
enum ReaderSource: Equatable, Sendable {
    /// WebKit's text extraction, joined to the reader script's names and refs (the primary reader).
    case extraction
    /// The DOM reader fallback (ofs-xqd.23).
    case domReader(ReaderFallbackReason)

    var isDOMReader: Bool {
        if case .domReader = self { return true }
        return false
    }

    var snapshotReader: PageSnapshot.Reader {
        switch self {
        case .extraction: .extraction
        case .domReader(let reason): .domReader(reason.fallback)
        }
    }
}

/// The DOM reader (`Reader/offstage-dom-reader.js`, embedded by ReaderScriptPlugin as `DOMReaderSource`). It runs in the
/// agent world next to the reader script, whose helpers it uses, and is installed lazily by the first call into a frame's
/// world, like the script input dispatcher.
@MainActor
enum DOMReaderScript {
    /// The script's `VERSION`. A test checks that the two agree.
    static let version = 2
    static let globalName = "offstageDOMReader"
    static var source: String { DOMReaderSource.text }

    /// An expression for `ReaderScript.body(returning:)` (which installs the reader first): installs the DOM reader in the
    /// frame's world unless this version is there, then evaluates `call` on it.
    static func expression(_ call: String) -> String {
        """
        (() => {
          if (!(globalThis.\(globalName) && globalThis.\(globalName).version === \(version))) {
        \(source)
          }
          return \(globalName).\(call);
        })()
        """
    }
}

/// The DOM reader fallback (ofs-xqd.23; docs/architecture.md, "DOM reader fallback"): when WebKit's text extraction is
/// unusable or answers in a form the model cannot read, `read()` comes here instead. Never Playwright (docs/decisions.md,
/// "Reader: WebKit text extraction..."): the first-party reader script walks the DOM in every frame the reader reaches.
///
/// 1. `ReaderFrames.enumerate`, as every read (public API only: JS handles and `WKJSHandle.windowProxyFrame`).
/// 2. One call per frame, `offstageDOMReader.read()`, checked against the frame's document: the frame's lines with depth,
///    role, name and its accname step, states, URL, inline text, the box in the frame's viewport, and a script ref for
///    every actionable element (`offstageReader.refFor`, the same registry orphans use).
/// 3. Each frame's boxes move into the main frame's viewport by WebKit's mapping (`frames.convert-rect`), or without it by
///    the frame element's content box in its parent; a frame's lines nest under the line of the frame element that holds it.
/// 4. The read is held like any read (`hold`), so refs resolve with the bridge's stale checks, and marked
///    (`ReaderRead.source`), which the snapshot and the read tool's reply carry.
///
/// Every line with a ref has a script ref and no uid, so actions take the point route's script-ref path: no identity
/// check (there is no uid), the private world's point and hit test, the guard, then the input route the router picks.
extension ReaderBridge {
    /// Reads the tab with the DOM reader and holds the result as read number `number`. Throws only when the main frame
    /// cannot be read (it does not answer, or holds another document by its call); a subframe that fails is left out and
    /// counted in `omittedFrames`.
    func readByDOM(because reason: ReaderFallbackReason, sequence number: Int, timeout: Duration) async throws(EngineError) -> ReaderRead {
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = start + timeout
        func remaining(atLeast floor: Duration = .seconds(2)) -> Duration { max(floor, clock.now.duration(to: deadline)) }
        func milliseconds(since instant: ContinuousClock.Instant) -> Double {
            let duration = clock.now - instant
            return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        let generation = commitGeneration
        var timings = ReaderReadTimings()
        var stats = ReaderReadStats()
        var degraded: [String] = []

        // 1. Frames.
        var phase = clock.now
        let list = try await ReaderFrames(webView: webView, world: world).enumerate(timeout: remaining(atLeast: .seconds(5)))
        timings.frames = milliseconds(since: phase)

        // 2. One call per frame.
        phase = clock.now
        var replies: [String: DOMFrameReply] = [:]
        var omitted = list.omitted
        var truncated = 0
        for frame in list.frames {
            do throws(EngineError) {
                let value = try await ReaderFrames(webView: webView, world: world)
                    .call(DOMReaderScript.expression("read()"), in: frame, timeout: min(remaining(atLeast: .seconds(5)), .seconds(10)))
                guard let reply = DOMFrameReply(value) else { throw EngineError.scriptFailed("the DOM reader returned nothing") }
                replies[frame.key] = reply
                if reply.truncated { truncated += 1 }
            } catch {
                if frame.isMainFrame { throw error }
                omitted += 1
            }
        }
        timings.scriptCalls = milliseconds(since: phase)
        if truncated > 0 {
            degraded.append("the DOM reader stopped at its limit in \(truncated == 1 ? "1 frame" : "\(truncated) frames"): the rest of the page is left out")
        }

        // 3. Boxes in the main frame's viewport, and the frames nested under their frame elements.
        phase = clock.now
        var offsets: [String: CGPoint] = [:]
        for frame in list.frames {
            if frame.isMainFrame { offsets[frame.key] = .zero; continue }
            if let live = await liveOffset(of: frame.info) { offsets[frame.key] = live; continue }
            // Without WebKit's mapping: the parent's offset plus the frame element's content box there.
            guard let parentKey = frame.parentKey, let parentOffset = offsets[parentKey], let index = frame.path.last,
                  let holder = replies[parentKey]?.lines.first(where: { $0.frame == index }), let origin = holder.contentOrigin else { continue }
            offsets[frame.key] = CGPoint(x: parentOffset.x + origin.x, y: parentOffset.y + origin.y)
        }
        var children: [String: [Int: ReaderFrame]] = [:]
        for frame in list.frames {
            guard let parentKey = frame.parentKey, let index = frame.path.last else { continue }
            children[parentKey, default: [:]][index] = frame
        }
        var lines: [ReaderLine] = []
        var placed: Set<String> = []
        func place(_ frame: ReaderFrame, depth base: Int) {
            guard let reply = replies[frame.key], placed.insert(frame.key).inserted else { return }
            let offset = offsets[frame.key]
            for raw in reply.lines {
                lines.append(raw.line(depth: base + raw.depth, frameKey: frame.key, offset: offset))
                if let index = raw.frame, let child = children[frame.key]?[index] { place(child, depth: base + raw.depth + 1) }
            }
        }
        if let main = list.frames.first { place(main, depth: 0) }
        timings.rendering = milliseconds(since: phase)

        // 4. Refs, counts, and the held read.
        var refIndex: [String: Int] = [:]
        for (index, line) in lines.enumerated() {
            guard let ref = line.ref else { continue }
            refIndex[ref] = index
        }
        stats.lines = lines.count
        stats.interactiveLines = lines.filter(\.isInteractive).count
        stats.frames = list.frames.count
        var readFrames: [ReaderReadFrame] = []
        for frame in list.frames {
            readFrames.append(ReaderReadFrame(key: frame.key, documentNumber: documentNumber(for: frame.key), info: frame.info,
                                              path: frame.path, parentKey: frame.parentKey, url: frame.url, isCrossOrigin: frame.isCrossOrigin))
        }
        timings.total = milliseconds(since: start)
        var problems: [String] = []
        if case .extractionUnreadable(let problem) = reason { problems.append(problem) }
        let read = ReaderRead(sequence: number, url: webView.url, commitGeneration: generation, frames: readFrames, omittedFrames: omitted,
                              lines: lines, skippedSwitches: [], degraded: degraded, shapeProblems: problems, stats: stats,
                              timings: timings, refIndex: refIndex, source: .domReader(reason))
        hold(read)
        return read
    }
}

/// One frame's reply from `offstageDOMReader.read()`.
@MainActor
private struct DOMFrameReply {
    let lines: [DOMLine]
    let truncated: Bool

    init?(_ value: Any?) {
        guard let object = value as? [String: Any], let list = object["lines"] as? [Any] else { return nil }
        lines = list.compactMap { DOMLine($0) }
        truncated = object["truncated"] as? Bool ?? false
    }
}

/// One line of the DOM reader, as the script gave it.
@MainActor
private struct DOMLine {
    let depth: Int
    /// nil for an element line.
    let text: String?
    let role: String
    let name: String
    let source: String
    let inline: String
    let url: String?
    let states: [String]
    /// In the frame's viewport.
    let rect: CGRect?
    let ref: String?
    let tag: String
    let type: String
    let authorRole: String?
    /// The frame element's index in its document's `offstageReader.frames()` order.
    let frame: Int?
    /// A frame element's content box origin in its frame's viewport, for a frame WebKit cannot map.
    let contentOrigin: CGPoint?
    let controlType: String?
    let readOnly: Bool
    let disabled: Bool
    /// A select's options, in the extraction's form (`value`, `label`, `selected`), passed on to the line (ofs-6kw).
    let options: [Any]
    /// How many options the select has when the script listed only some (`optionCount`); nil when it listed all.
    let optionCount: Int?

    init?(_ value: Any) {
        guard let object = value as? [String: Any] else { return nil }
        depth = max(0, (object["depth"] as? NSNumber)?.intValue ?? 0)
        text = (object["text"] as? String).map(LoneSurrogates.repaired)
        // A role is printed bare before the name and the tags, so only an ARIA-style token passes (ofs-vhe.6).
        let raw = object["role"] as? String ?? "generic"
        role = ExtractionNode.isRoleToken(raw) ? raw : "generic"
        name = LoneSurrogates.repaired(object["name"] as? String ?? "")
        source = (object["source"] as? String).flatMap { ExtractionNode.isRoleToken($0) ? $0 : nil } ?? "none"
        inline = LoneSurrogates.repaired(object["inline"] as? String ?? "")
        url = (object["url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        states = (object["states"] as? [Any] ?? []).compactMap { $0 as? String }.filter(Self.isState)
        rect = ReaderBridge.rect(object["rect"])
        ref = (object["ref"] as? String).flatMap { ReaderBridge.scriptRefDocument($0) != nil ? $0 : nil }
        tag = (object["tag"] as? String ?? "").lowercased()
        type = object["type"] as? String ?? "container"
        authorRole = object["authorRole"] as? String
        frame = (object["frame"] as? NSNumber)?.intValue
        contentOrigin = (object["contentOrigin"] as? [String: Any]).flatMap { origin in
            guard let x = (origin["x"] as? NSNumber)?.doubleValue, let y = (origin["y"] as? NSNumber)?.doubleValue else { return nil }
            return CGPoint(x: x, y: y)
        }
        controlType = object["controlType"] as? String
        readOnly = object["readonly"] as? Bool ?? false
        disabled = object["disabled"] as? Bool ?? false
        options = object["options"] as? [Any] ?? []
        optionCount = (object["optionCount"] as? NSNumber)?.intValue
    }

    /// The states the script names: checked, selected, expanded, disabled, pressed, or level=<n>.
    static func isState(_ state: String) -> Bool {
        ["checked", "selected", "expanded", "disabled", "pressed"].contains(state)
            || (state.hasPrefix("level=") && Int(state.dropFirst(6)) != nil)
    }

    /// The reader's line: `depth` in the whole read, the box moved by the frame's `offset` (nil: unknown, so no box).
    func line(depth: Int, frameKey: String, offset: CGPoint?) -> ReaderLine {
        if let text {
            return ReaderLine(depth: depth, role: "text", extractionName: "", name: "", inline: text, url: nil, states: [], element: nil,
                              frameKey: frameKey)
        }
        let box = offset.flatMap { offset in rect.map { $0.offsetBy(dx: offset.x, dy: offset.y) } }
        var json: [String: Any] = ["type": type, "nodeName": tag]
        if let authorRole { json["role"] = authorRole }
        if let box { json["rect"] = ["x": box.origin.x, "y": box.origin.y, "width": box.width, "height": box.height] }
        if let controlType { json["controlType"] = controlType }
        if readOnly { json["readonly"] = true }
        if disabled { json["disabled"] = true }
        if !options.isEmpty { json["options"] = options }
        if let optionCount { json["optionCount"] = optionCount }
        let element = ExtractionNode(json: json).map { ReaderLine.Element($0) }
        var line = ReaderLine(depth: depth, role: role, extractionName: "", name: name, inline: inline, url: role == "link" ? url : nil,
                              states: states, element: element, frameKey: frameKey)
        line.nameSource = .dom(source: source)
        line.ref = ref
        line.scriptRef = ref
        return line
    }
}
