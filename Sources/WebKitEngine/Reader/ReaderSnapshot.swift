import CoreGraphics
import Foundation
import OffstageEngine

extension PageSnapshot {
    /// The engine-neutral form of a reader read (ofs-vhe.6): the same lines, refs, roles, names and states the read holds,
    /// so the read tool shows exactly what actions resolve against. `viewport` is the web view's size at read time.
    init(_ read: ReaderRead, viewport: CGSize) {
        self.init(read.snapshotSource, viewport: viewport)
    }

    /// The same, from what `ReaderRead.snapshotSource` keeps of the read: built off the main actor by a snapshot read
    /// (`ReaderOffMain.snapshot`, ofs-7xb).
    init(_ read: ReaderRead.SnapshotSource, viewport: CGSize) {
        var frameIndex: [String: Int] = [:]
        for (index, frame) in read.frames.enumerated() { frameIndex[frame.key] = index }
        let page = read.url
        let lines = read.lines.map { line -> PageSnapshot.Line in
            let frame = line.frameKey.flatMap { frameIndex[$0] }
            if line.isText { return .text(line.inline, depth: line.depth, frame: frame) }
            let source: PageSnapshot.NameSource
            switch line.nameSource {
            case .extraction: source = .extraction
            case .script(let step, let reason): source = .script(step: step, reason: reason.rawValue)
            case .dom(let step): source = .dom(step: step)
            }
            return PageSnapshot.Line(
                depth: line.depth, role: line.role, name: line.name, ref: line.ref, states: line.states,
                url: line.url.map { ReaderRenderer.shortURL($0, page: page) }, inline: line.inline, frame: frame,
                box: line.rect.map { PageSnapshot.Box(x: $0.origin.x, y: $0.origin.y, width: $0.width, height: $0.height) },
                nameSource: source, scriptName: line.scriptName, options: line.element?.options ?? [],
                optionTotal: line.element?.optionTotal ?? 0)
        }
        self.init(lines: lines,
                  frames: read.frames.map { PageSnapshot.Frame(url: $0.url, path: $0.path, isCrossOrigin: $0.isCrossOrigin) },
                  viewport: PageSnapshot.Box(x: 0, y: 0, width: viewport.width, height: viewport.height),
                  omittedFrames: read.omittedFrames, degraded: read.degraded, reader: read.source.snapshotReader)
    }
}
