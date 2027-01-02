import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The points of a read where `ReaderBridge.stepHook` runs, each after the frames' candidates are tagged, so each
/// stands for a failure that leaves the token in every tagged frame.
enum ReaderReadStep: Sendable, Equatable {
    /// Every frame's candidates are tagged; the extraction is next (a failing extraction).
    case tagged
    /// The extraction is parsed and rendered; the join's selector paths are next (a JSON that does not parse).
    case rendered
    /// The per-frame script calls are next (a main frame that holds another document by now).
    case frameCalls
}

/// Which lines of a read ask the reader script for a name.
enum ReaderNamePolicy: Sendable, Equatable {
    /// Suspect lines (`ReaderMerge.isSuspect`) and lines with aria-hidden text inside: the default.
    case suspects
    /// Every joined line.
    case all
}

/// One frame of a read.
struct ReaderReadFrame {
    /// The frame's document id at read time (`ReaderFrame.key`): its script refs carry it.
    let key: String
    /// Offstage's number for that document, unique within the tab (`ReaderBridge`'s document counter).
    let documentNumber: Int
    /// For script calls; nil for the main frame.
    let info: WKFrameInfo?
    let path: [Int]
    /// The parent frame's key; nil for the main frame. The point route checks every frame above an element's.
    let parentKey: String?
    let url: URL?
    let isCrossOrigin: Bool
    var isMainFrame: Bool { path.isEmpty }
}

/// Counts from one read; no page text.
struct ReaderReadStats: Equatable, Sendable, Codable {
    var lines = 0
    var uidLines = 0
    var interactiveLines = 0
    /// uid lines joined to their element through their client attribute.
    var joinedByTag = 0
    /// uid lines joined through WebKit's selector path (main frame only).
    var joinedByPath = 0
    /// uid lines with no script ref: their element is reachable by uid only.
    var unjoined = 0
    /// Lines that asked the script for a name, and lines the script found aria-hidden text in.
    var asked = 0
    var hinted = 0
    /// Lines whose name the script's replaced, by `ReaderMerge.Reason.rawValue`.
    var scriptNames: [String: Int] = [:]
    /// uid-less widgets (`ReaderLine.isOrphan`): with a ref from their tag, from the place matcher, and without one.
    var orphans = 0
    var orphansTagged = 0
    var orphansPlaced = 0
    var orphansUnmatched = 0
    var frames = 0
    /// Subframes whose candidates could not be tagged or whose script call failed (their lines have uids only).
    var framesUnjoined = 0
    /// Frames tagged with the handles of their previous read, their candidate list unchanged (`ReaderJoin.tags`).
    var framesReusingTags = 0
}

/// Where a read's time went, in milliseconds.
struct ReaderReadTimings: Equatable, Sendable, Codable {
    var frames = 0.0
    var tagging = 0.0
    var extraction = 0.0
    /// JSON to `ExtractionDocument`.
    var parsing = 0.0
    /// Lines, frame attribution and the targets for the join.
    var rendering = 0.0
    var selectorPaths = 0.0
    var scriptCalls = 0.0
    var total = 0.0
}

/// One whole read of a tab (ofs-vhe.3): the merged lines, the frames they came from, and what the read could not do.
/// The bridge holds the latest one per tab; actions on a ref use it without extracting again.
struct ReaderRead {
    /// Counts reads in this tab, from 1.
    let sequence: Int
    let url: URL?
    /// The tab's main-frame commit count when the read began (`ReaderBridge.mainFrameCommitted`).
    let commitGeneration: Int
    /// The frames the read reached: main first.
    let frames: [ReaderReadFrame]
    /// Frames the read could not list (`ReaderFrameList.omitted`, plus cross-origin frames it could not extract
    /// for want of `frames.additional-frames`). Zero means every frame is in.
    let omittedFrames: Int
    var isComplete: Bool { omittedFrames == 0 }
    let lines: [ReaderLine]
    /// Extraction switches whose feature is missing: the output has WebKit's default for them.
    let skippedSwitches: Set<ExtractionSwitch>
    /// What a missing feature took away, one sentence each (feature names, no page text).
    let degraded: [String]
    /// `ExtractionDocument.shapeProblems`: empty when the JSON looked as it should.
    let shapeProblems: [String]
    let stats: ReaderReadStats
    let timings: ReaderReadTimings
    /// Every ref and companion script ref, to its line.
    let refIndex: [String: Int]
    /// Which reader took the read: the extraction, or the DOM reader fallback and why (ofs-xqd.23).
    var source: ReaderSource = .extraction

    /// The read as text, in the renderer's line format.
    var text: String { ReaderRenderer.format(lines, page: url) }

    func line(for ref: String) -> ReaderLine? { refIndex[ref].map { lines[$0] } }

    func frame(key: String?) -> ReaderReadFrame? {
        guard let key else { return nil }
        return frames.first { $0.key == key }
    }
}

/// An element's state, from the reader script in its frame, or from the read alone for a uid the join did not reach.
struct ReaderElementState: Equatable, Sendable {
    enum Source: String, Sendable { case page, extraction }
    enum Checked: String, Sendable { case checked, unchecked, mixed }

    let source: Source
    let role: String
    /// Rendered (`checkVisibility` with visibility). From the extraction: true, since the read had it.
    let visible: Bool
    /// Not disabled as Offstage counts it (`offstageReader.isDisabled`, ofs-vhe.13): no `:disabled` on it or an ancestor other
    /// than a fieldset, no `aria-disabled="true"` on it or an ancestor.
    let enabled: Bool
    /// nil when the element is not checkable.
    let checked: Checked?
    /// nil when the element does not expand (no aria-expanded; a `<summary>` reports its `<details>`).
    let expanded: Bool?
    /// nil when the element is not selectable (no aria-selected; an `<option>` reports `selected`).
    let selected: Bool?
    /// A text field or editing host that takes text now: not read-only (`offstageReader.isReadOnly`), not disabled. From the
    /// extraction: as its JSON carries `readonly`, `aria-readonly`, `disabled` and the type (ofs-vhe.13); nil for a text line.
    let editable: Bool?
    /// The deepest focused element is this one. nil from the extraction.
    let focused: Bool?
    /// The element's box in the main frame's viewport (CSS pixels); nil when a subframe's offset is unknown.
    let rect: CGRect?
}

/// Where a click on a ref would land, and whether it would reach the element.
struct ReaderHitTarget: Equatable, Sendable {
    /// The point in the main frame's viewport (CSS pixels); nil when a subframe's offset is unknown.
    let point: CGPoint?
    /// The point in the element's own frame's viewport.
    let framePoint: CGPoint
    let inViewport: Bool
    /// True: the frame's hit test lands on the element or inside it. False: something covers it (`hitTag`).
    /// nil: no box of the element is in the viewport, or the source is the extraction.
    let hit: Bool?
    let hitTag: String?
    /// The script's route to the point: `box` (the element's own box) or `child` (a descendant's).
    let via: String?
    let source: ReaderElementState.Source
}

/// The reader bridge (ofs-vhe.3): reads a tab through WebKit's text extraction and the first-party reader script,
/// holds the read, and resolves refs from it for element state, hit tests, fill and select. One per tab.
///
/// **A read**, in order:
/// 1. `ReaderFrames.enumerate`: every frame, each with its document id as frame key.
/// 2. `ReaderJoin.tags` in each frame under one token, reusing the previous read's handles when the frame's candidates are unchanged: client attributes `ofsj = "<key>|<index>"`.
/// 3. One extraction (JSON, interactive uids, rects; clipped content and transparent-content skipping off;
///    accessibility keys, tag names and URLs on), cross-origin frames through `additionalFrames`.
/// 4. Parse (`ExtractionDocument`) and render lines (`ReaderRenderer`).
/// 5. Join each uid line to its element by its tag; a main-frame uid without one by WebKit's selector path.
/// 6. One call per frame, in Offstage's world, checked against the frame's document: hints (aria-hidden text inside,
///    an aria-labelledby attribute, which WebKit's JSON drops when the text is long), names for the policy's lines and
///    the hinted ones, a script ref for every joined element (a uid line's companion ref, which element state,
///    hit tests and select use), the place matcher for orphans without a tag (rects shifted by the frame's offset in
///    the main viewport, `SPIWebView.convertRect`), then `release(token)`.
/// 7. Merge names (`ReaderMerge.decide`) and hold the read, retiring the previous one.
///
/// **Refs.** A ref is a WebKit uid (`177`; `5_1_361` in a subframe) or a script ref (`s<document id>.<n>`), as the
/// read shows them. A uid line's ref is its uid; an orphan's is its script ref. A ref is good while its frame holds
/// the document the read saw. The bridge keeps its own document counter: the tab's main-frame commit count (every
/// commit, back-forward restores included, via `NavigationTracker.onMainFrameCommit`) and a number for each frame
/// document a read met. A ref from a frame that has loaded another document fails as
/// `EngineError.staleRef(ref, reason: .documentChanged)`, every time:
/// - **held read:** the main frame committed since the read, or the frame's live document id differs from the read's;
///   back into the page cache revives old uids in WebKit but counts as a commit, and the reader script gives the
///   restored document a new id as well;
/// - **retired read** (a newer read replaced it): its document is not in the held read;
/// - a ref whose document is current but that the held read lacks: `.notInLatestRead`;
/// - an element the script finds detached or collected: `.elementGone`;
/// - a ref no read of this tab produced: `.unknown`; text that is not a ref: `invalidRequest`.
///
/// **Actions.** All guarded: a missing feature is `capabilityUnavailable`, never a public fallback that opens native
/// UI. `fill` takes a uid and goes through `InputActor` (its secret and redaction policy). `select` takes a uid with a
/// companion script ref: the script finds the option, `_performInteraction` selects it by node id (never a click, so no
/// menu), and the script dispatches `input` and `change`.
@MainActor
final class ReaderBridge {
    private(set) var webView: WKWebView
    /// The SPI view the web view carries (`SPIFeatures.of`), read live: the hosting switch's replacement carries the same.
    private var spiFeatures: SPIFeatures { SPIFeatures.of(webView) }
    let input: InputActor
    var world: WKContentWorld = WebViewFactory.agentWorld

    /// The latest read; the next read replaces it.
    private(set) var held: ReaderRead?
    private var sequence = 0
    /// The document counter: main-frame commits seen, and Offstage's number for each frame document a read met.
    private(set) var commitGeneration = 0
    private var documentNumbers: [String: Int] = [:]
    private var nextDocumentNumber = 1
    /// Refs of reads the held one replaced, with their document number and the read they came from, so they fail the
    /// same way after a new read. Kept off the main actor (ofs-7xb): `retiring` is the latest retirement, which a lookup
    /// waits for.
    private var retired = RetiredRefs(window: ReaderBridge.retiredReads)
    private var retiring: Task<Void, Never>?
    static let retiredReads = 8
    /// Each frame's latest complete candidate tags, by frame key, for the next read to reuse when the frame's candidates are
    /// unchanged (`ReaderJoin.tags`, ofs-7xb). Their handles pin their elements until they are released (`releaseTags`).
    private var candidateTags: [String: ReaderJoin.CandidateTags] = [:]
    /// How many frames' tags are kept (test-visible).
    var keptTagFrames: Int { candidateTags.count }

    /// What secret fills have left in this tab's documents, beyond the private world's own registry
    /// (`offstageSecretFields`, ofs-57v.5), for evaluate's filled-field check (`WebKitTab.holdsFilledSecret`).
    struct SecretFillRecord: Equatable {
        /// A secret went into a frame below the main frame: a frame enumeration that leaves frames out cannot clear the page.
        var inSubframe = false
        /// The main-frame commit generation of the latest secret fill whose field the private world could not reach (a uid
        /// line the join missed), so could not register: until the main frame commits another document, the page counts as
        /// holding a filled secret. A history navigation that brings that document back sets it again
        /// (`WebKitTab.noteDocumentChange`).
        var unregisteredGeneration: Int?
    }

    var secretFillRecord = SecretFillRecord()

    /// Tests only: awaited at each `ReaderReadStep` of a read, with the read's token. An error it throws fails the read
    /// at that step; a hook that waits holds the read there. nil in the product.
    var stepHook: (@MainActor (ReaderReadStep, String) async throws(EngineError) -> Void)?

    /// Tests only (`SecretFillTests`, nil in the product): awaited just before a fill hands its text to the SPI route's paste
    /// by node id, after the route's last call into the field's frame, so a test can load another document into the frame
    /// there.
    var nodePasteHook: (@MainActor () async -> Void)?

    /// Tests only (`DOMReaderTests`): applied to the extraction's text before it is parsed, to stand for a WebKit whose JSON
    /// changed (ofs-xqd.23). Internal to the module like `stepHook`: no product code sets it, so it is nil in the product.
    internal var extractionTextHook: (@MainActor (String) -> String)?

    /// Tests only (`ReadContentionTests`, nil in the product): told each step of a read, each WebKit call of the tagging on
    /// its own, with the instants it began and ended, so a test can tell which step a main-thread hold fell in (ofs-7xb).
    var timelineHook: ReaderTimeline?

    /// The switches every read asks for.
    /// The read's extraction configuration. WebKit's identity check (`NodeIdentity`) uses exactly this one: an
    /// extraction configured otherwise can number a node differently (measured on react.dev's code editor, a
    /// `scrollable` div: uid 1092 with rects, 1107 without, on the same page; ofs-vhe.8).
    static var extractionRequest: ExtractionRequest {
        ExtractionRequest(format: .json, nodeIdentifiers: .interactive, includesRects: true, switches: switches)
    }

    static let switches: [ExtractionSwitch: Bool] = [
        .clippedContent: false, .skipsNearlyTransparentContent: false, .accessibilityAttributes: true, .tagNames: true, .urls: true,
    ]

    init(webView: WKWebView, input: InputActor) {
        self.webView = webView
        self.input = input
    }

    /// The tab's main frame committed a navigation: every held ref is stale from now on.
    func mainFrameCommitted() {
        commitGeneration += 1
        releaseTags()
    }

    /// The tab's web view was replaced by the hosting switch (ofs-3jg.3): reads and actions go to `webView` from now on,
    /// and every ref handed out so far is stale, as after a main-frame navigation (`staleRef(.documentChanged)`), since
    /// WebKit's node ids and the reader script's document ids belong to the old view's documents.
    func rebind(to webView: WKWebView) {
        self.webView = webView
        commitGeneration += 1
        releaseTags()
    }

    /// Drops the held read (the tab is closing).
    func forget() {
        held = nil
        commitGeneration += 1
        retired = RetiredRefs(window: Self.retiredReads)
        retiring = nil
        releaseTags()
    }

    /// Releases the kept candidate tags of every frame, or of the frames `keeping` leaves out, in slices.
    private func releaseTags(keeping: (String) -> Bool = { _ in false }) {
        for key in Array(candidateTags.keys) where !keeping(key) {
            guard var tags = candidateTags.removeValue(forKey: key) else { continue }
            ReaderJoin.releaseInSlices(&tags.attributes)
        }
    }

    /// Keeps a frame's new tags for the next read when they are complete, and releases the ones they replace (reused
    /// handles stay, held by the new tags).
    /// Tags from a read that began before a commit, a hosting switch or a close (`generation` is no longer current) are
    /// released at once instead: their document is gone, and kept handles would pin its elements.
    private func keep(_ tags: ReaderJoin.CandidateTags, generation: Int) {
        guard generation == commitGeneration else {
            var stale = tags
            ReaderJoin.releaseInSlices(&stale.attributes)
            return
        }
        let replaced = candidateTags.removeValue(forKey: tags.frameKey)
        if tags.isComplete { candidateTags[tags.frameKey] = tags }
        if var replaced { ReaderJoin.releaseInSlices(&replaced.attributes) }
    }

    func documentNumber(for key: String) -> Int {
        if let number = documentNumbers[key] { return number }
        let number = nextDocumentNumber
        nextDocumentNumber += 1
        documentNumbers[key] = number
        return number
    }

    // MARK: Reading

    /// Reads the tab and holds the result. Without a usable text extraction (the capability record lacks
    /// `read.text-extraction`, or the setting is off on this web view), or when the extraction answers in a form the model
    /// cannot read (`ExtractionDocument.unreadableProblems`), the read is the DOM reader's (`readByDOM`, ofs-xqd.23),
    /// marked in `ReaderRead.source`. A missing join or switch feature degrades the read (`ReaderRead.degraded`,
    /// `skippedSwitches`) and never fails it.
    ///
    /// The read's token is released in every frame that may hold it, whether the read returns or throws
    /// (`TokenHolders`). Reads may overlap, since each `await` lets another call in: the one that began last is held,
    /// whichever ends last.
    func read(names policy: ReaderNamePolicy = .suspects, timeout: Duration = .seconds(20)) async throws(EngineError) -> ReaderRead {
        let deadline = ContinuousClock.now + timeout
        sequence += 1
        let number = sequence
        // The DOM reader (ofs-xqd.23) when the capability record or this web view says the extraction cannot be used.
        guard SPIConfiguration.isTextExtractionEnabled(in: webView.configuration.preferences, features: spiFeatures) else {
            return try await readByDOM(because: .extractionUnavailable, sequence: number, timeout: timeout)
        }
        let holders = TokenHolders(token: "ofs\(number)r\(UInt32.random(in: 0...UInt32.max))")
        let join = ReaderJoin(webView: webView, world: world, timeline: timelineHook)
        let outcome: Assembled
        do {
            outcome = try await assemble(sequence: number, policy: policy, timeout: timeout, join: join, holders: holders)
        } catch {
            await holders.releaseAll(join)
            throw error
        }
        switch outcome {
        case .read(let read):
            hold(read)
            return read
        case .unreadable(let problem):
            // The extraction answered in a form the model cannot read (its JSON changed): the DOM reader, in what is left of
            // the read's time (at least 5 s).
            await holders.releaseAll(join)
            let left = max(.seconds(5), ContinuousClock.now.duration(to: deadline))
            return try await readByDOM(because: .extractionUnreadable(problem), sequence: number, timeout: left)
        }
    }

    /// What step 4 of a read found: a read, or an extraction the model cannot read, with why (key names and counts only).
    private enum Assembled {
        case read(ReaderRead)
        case unreadable(String)
    }

    /// Steps 1 to 7 of read number `number` under `holders.token`. Releases the token in every frame before it returns;
    /// when it throws, `read` releases it.
    private func assemble(sequence number: Int, policy: ReaderNamePolicy, timeout: Duration, join: ReaderJoin,
                          holders: TokenHolders) async throws(EngineError) -> Assembled {
        let token = holders.token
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
        let canTag = spiFeatures.isUsable(.clientAttributes)
        if !canTag { degraded.append("no uid join: \(SPIFeature.clientAttributes.rawValue) is unavailable") }

        // 1, 2: frames and their candidates.
        var phase = clock.now
        let list = try await ReaderFrames(webView: webView, world: world).enumerate(timeout: remaining(atLeast: .seconds(5)))
        timings.frames = milliseconds(since: phase)
        timelineHook?("frames", phase, clock.now)
        phase = clock.now
        var attributes: [ExtractionClientAttribute] = []
        var tagged: Set<String> = []
        // Tags kept for frames this read does not list are released: those frames are gone or hold another document.
        let listed = Set(list.frames.map(\.key))
        releaseTags(keeping: { listed.contains($0) })
        for frame in list.frames where canTag {
            holders.add(frame)
            do {
                let tags = try await join.tags(in: frame, token: token, reusing: candidateTags[frame.key], timeout: ReaderFrames.frameTimeout)
                attributes += tags.attributes
                tagged.insert(frame.key)
                if tags.isReused { stats.framesReusingTags += 1 }
                keep(tags, generation: generation)
            } catch {
                // The script's latest list is not the kept tags' any more, or the frame is gone.
                releaseTags(keeping: { $0 != frame.key })
                // A frame that holds another document, or is gone, never ran `enumerate`. After any other failure (a
                // timeout, a handle WebKit would not make) the script may have stored the token: it stays listed.
                if ReaderFrames.isStaleDocument(error) || ReaderFrames.isFrameGone(error) { holders.remove(frame.key) }
                if frame.isMainFrame { throw error }
            }
        }
        timings.tagging = milliseconds(since: phase)
        try await stepHook?(.tagged, token)

        // 3: one extraction.
        phase = clock.now
        var omitted = list.omitted
        var additional = list.frames.filter(\.isCrossOrigin).compactMap(\.info)
        if !additional.isEmpty && !spiFeatures.isUsable(.frameExtraction) {
            degraded.append(Self.crossOriginFramesLeftOut(additional.count))
            omitted += additional.count
            additional = []
        }
        if !spiFeatures.isUsable(.clientAttributes) { attributes = [] }
        let request = Self.extractionRequest
        let extraction: TextExtraction
        do {
            extraction = try await SPIWebView(webView).extractText(request, additionalFrames: additional, clientAttributes: attributes,
                                                                    timeout: remaining(atLeast: .seconds(4)))
        } catch {
            throw EngineError(error)
        }
        timings.extraction = milliseconds(since: phase)
        timelineHook?("extraction", phase, clock.now)
        // The extraction is done with the handles: what no kept tags hold is freed, in slices.
        phase = clock.now
        ReaderJoin.releaseInSlices(&attributes)
        timelineHook?("free handles", phase, clock.now)

        // 4: parse and render. A reply the model cannot read goes to the DOM reader (ofs-xqd.23). The parse, the checks and
        // the render run off the main actor (`ReaderOffMain`, ofs-7xb); only the frame offsets below need the view.
        phase = clock.now
        let text = extractionTextHook?(extraction.text) ?? extraction.text
        let applied = extraction.appliedSwitches
        guard let analysis = await ReaderOffMain.analyze(text, appliedSwitches: applied) else {
            return .unreadable("the text extraction did not return a JSON object")
        }
        timings.parsing = analysis.parsing
        if !analysis.unreadable.isEmpty { return .unreadable(analysis.unreadable.joined(separator: "; ")) }
        let shapeProblems = analysis.shapeProblems
        let mainKey = list.frames.first?.key
        let prefixes = analysis.framePrefixes
        let dropsEmptyRects = applied[.clippedContent] == nil
        // WebKit's default keeps clipped content. On 27.3 it keeps its full rect too, so the filter drops only nodes
        // with no area of their own (the bake-off's "clip on" reader); content an ancestor clips away still shows.
        if dropsEmptyRects {
            degraded.append("clipped content kept (empty-rect nodes dropped): \(SPIFeature.extractionClippedContent.rawValue) is unavailable")
        }
        // Frames no tagged node names (no join, or a frame whose tagging failed): matched to their iframe node by place.
        var offsets: [String: CGPoint] = [:]
        var iframeKeys: [String: String] = [:]
        let unnamed = analysis.unattributedFrames
        if !unnamed.isEmpty {
            let named = Set(prefixes.values).union(analysis.taggedFrameKeys)
            for frame in list.frames.dropFirst() where !named.contains(frame.key) {
                guard let offset = await liveOffset(of: frame.info) else { continue }
                offsets[frame.key] = offset
                let containing = unnamed.filter { iframeKeys[$0.uid] == nil && $0.rect.insetBy(dx: -4, dy: -4).contains(offset) }
                let nearest = containing.min { hypot($0.rect.minX - offset.x, $0.rect.minY - offset.y) < hypot($1.rect.minX - offset.x, $1.rect.minY - offset.y) }
                if let nearest { iframeKeys[nearest.uid] = frame.key }
            }
        }
        // The parsed tree goes with the render, and is freed off the main actor.
        var rendered = await ReaderOffMain.render(consume analysis, mainFrameKey: mainKey, framePrefixes: prefixes,
                                                  iframeKeys: iframeKeys, dropsEmptyRects: dropsEmptyRects, policy: policy)
        let suspects = rendered.suspects
        var lines: [ReaderLine] = []
        swap(&lines, &rendered.lines)
        timings.rendering = milliseconds(since: phase) - timings.parsing
        timelineHook?("parse and render", phase, clock.now)
        try await stepHook?(.rendered, token)

        // 5: targets per frame (a candidate index, or a selector path in the main frame), planned off the main actor.
        phase = clock.now
        let planned = await Self.plan(lines, tagged: tagged, suspects: suspects, mainKey: mainKey)
        var plans = planned.plans
        let pathMisses = planned.pathMisses
        stats.joinedByTag += planned.joinedByTag
        if !pathMisses.isEmpty, let mainKey, spiFeatures.isUsable(.selectorPath), spiFeatures.isUsable(.nodeHandle) {
            let uids = pathMisses.compactMap { lines[$0].uid }
            let paths = await join.selectorPaths(for: uids, in: extraction)
            for index in pathMisses {
                guard let uid = lines[index].uid, let path = paths[uid] else { continue }
                plans[mainKey, default: FramePlan()].add(line: index, target: .path(path), isSuspect: suspects[index])
            }
        }
        timings.selectorPaths = milliseconds(since: phase)
        timelineHook?("plan and paths", phase, clock.now)

        // 6: one script call per frame, then release.
        try await stepHook?(.frameCalls, token)
        phase = clock.now
        var readFrames: [ReaderReadFrame] = []
        var replies: [FrameReply.Raw] = []
        for frame in list.frames {
            readFrames.append(ReaderReadFrame(key: frame.key, documentNumber: documentNumber(for: frame.key), info: frame.info,
                                              path: frame.path, parentKey: frame.parentKey, url: frame.url,
                                              isCrossOrigin: frame.isCrossOrigin))
            // A frame without a plan (no line of it to join) is released with the rest after the loop.
            guard var plan = plans[frame.key] else { continue }
            if !frame.isMainFrame, !plan.descriptions.isEmpty {
                if let known = offsets[frame.key] { plan.offset = known } else { plan.offset = await liveOffset(of: frame.info) }
            }
            do {
                let began = clock.now
                let reply = try await ReaderFrames(webView: webView, world: world)
                    .call(FrameReply.expression, arguments: plan.arguments(token: token), in: frame, timeout: remaining(atLeast: .seconds(5)))
                timelineHook?("frame call", began, clock.now)
                // The call released the token in its frame (in a `finally`). A failed call stays listed: a timeout
                // cannot tell whether the script ran.
                holders.remove(frame.key)
                replies.append(FrameReply.Raw(value: reply, lines: plan.lines, orphanLines: plan.orphanLines))
            } catch {
                if frame.isMainFrame, ReaderFrames.isStaleDocument(error) { throw error }
                stats.framesUnjoined += 1
            }
        }
        await holders.releaseAll(join)
        stats.framesUnjoined += list.frames.count - tagged.count
        timings.scriptCalls = milliseconds(since: phase)

        // 7: the replies parsed, in frame order, and merged, off the main actor (ofs-7xb).
        // The lines and the replies go with the merge, so the ones it replaces are freed off the main actor.
        phase = clock.now
        let merged = await Self.merge(consume lines, replies: consume replies, tagged: tagged, stats: stats)
        timelineHook?("merge", phase, clock.now)
        lines = merged.lines
        let refIndex = merged.refIndex
        stats = merged.stats
        stats.frames = list.frames.count
        timings.total = milliseconds(since: start)

        let read = ReaderRead(sequence: number, url: webView.url, commitGeneration: generation, frames: readFrames,
                              omittedFrames: omitted, lines: lines, skippedSwitches: extraction.skippedSwitches,
                              degraded: degraded, shapeProblems: shapeProblems, stats: stats, timings: timings, refIndex: refIndex)
        return .read(read)
    }

    /// Step 5 of a read: each frame's plan, the main-frame lines that need a selector path, and how many uid lines the join
    /// tag reached. Uses nothing but its arguments, so it runs off the main actor (ofs-7xb).
    @concurrent
    private nonisolated static func plan(_ lines: [ReaderLine], tagged: Set<String>, suspects: [Bool],
                                         mainKey: String?) async -> (plans: [String: FramePlan], pathMisses: [Int], joinedByTag: Int) {
        var plans: [String: FramePlan] = [:]
        var pathMisses: [Int] = []
        var joinedByTag = 0
        for (index, line) in lines.enumerated() {
            guard let element = line.element else { continue }
            if let tag = element.joinTag, tagged.contains(tag.frameKey) {
                plans[tag.frameKey, default: FramePlan()].add(line: index, target: .index(tag.index), isSuspect: suspects[index])
                if element.uid != nil { joinedByTag += 1 }
            } else if let uid = element.uid, !uid.contains("_"), let mainKey, tagged.contains(mainKey) {
                pathMisses.append(index)
            } else if line.isOrphan, let key = line.frameKey {
                plans[key, default: FramePlan()].addOrphan(line: index, description: FramePlan.OrphanDescription(line))
            }
        }
        for key in plans.keys { plans[key]?.encode() }
        return (plans, pathMisses, joinedByTag)
    }

    /// Step 7 of a read: the frames' replies parsed, then each line with its reply's ref and name (`ReaderMerge.decide`), the
    /// ref index and the line counts. Uses nothing but its arguments, so it runs off the main actor (ofs-7xb).
    @concurrent
    private nonisolated static func merge(_ lines: consuming [ReaderLine], replies raw: consuming [FrameReply.Raw], tagged: Set<String>,
                                          stats: ReaderReadStats) async -> (lines: [ReaderLine], refIndex: [String: Int], stats: ReaderReadStats) {
        var lines = lines
        var replies: [Int: FrameReply.LineReply] = [:]
        for reply in raw {
            for (index, lineReply) in FrameReply.parse(reply) { replies[index] = lineReply }
        }
        var stats = stats
        var refIndex: [String: Int] = [:]
        for index in lines.indices {
            guard lines[index].element != nil else { continue }
            let reply = replies[index]
            var line = lines[index]
            line.scriptRef = reply?.ref
            if let uid = line.uid {
                line.ref = uid
            } else if line.isOrphan {
                line.ref = reply?.ref
            }
            if let reply, reply.asked || reply.isPlaced {
                let decision = ReaderMerge.decide(extraction: line.extractionName, script: reply.name, hinted: reply.hinted)
                line.name = decision.name
                line.nameSource = decision.source
                line.scriptName = reply.name?.name
                if case .script(_, let reason) = decision.source { stats.scriptNames[reason.rawValue, default: 0] += 1 }
            }
            if reply?.asked == true { stats.asked += 1 }
            if reply?.hinted == true { stats.hinted += 1 }
            if line.isOrphan {
                stats.orphans += 1
                if line.ref == nil { stats.orphansUnmatched += 1 } else if reply?.isPlaced == true { stats.orphansPlaced += 1 } else { stats.orphansTagged += 1 }
            }
            if line.uid != nil {
                stats.uidLines += 1
                if line.scriptRef == nil { stats.unjoined += 1 }
                else if line.element?.joinTag == nil || !tagged.contains(line.element?.joinTag?.frameKey ?? "") { stats.joinedByPath += 1 }
            }
            if let ref = line.ref { refIndex[ref] = index }
            if let scriptRef = line.scriptRef, refIndex[scriptRef] == nil { refIndex[scriptRef] = index }
            lines[index] = line
        }
        stats.lines = lines.count
        stats.interactiveLines = lines.filter(\.isInteractive).count
        return (lines, refIndex, stats)
    }

    /// Holds `read` and retires the previous one; or, when a read that began later is held already (the two overlapped
    /// and this one ended last), retires `read` instead, so the later read stays held.
    func hold(_ read: ReaderRead) {
        if let current = held, current.sequence > read.sequence {
            retire(read)
            return
        }
        if let previous = held { retire(previous) }
        held = read
    }

    /// Keeps `read`'s refs, each with its document number, for `retiredReads` retirements (`RetiredRefs.retire`): off the
    /// main actor, after the retirements before it.
    private func retire(_ read: ReaderRead) {
        var numbers: [String: Int] = [:]
        for frame in read.frames where numbers[frame.key] == nil { numbers[frame.key] = frame.documentNumber }
        let retired = retired, previous = retiring
        let sequence = read.sequence, refIndex = read.refIndex, lines = read.lines
        retiring = Task.detached {
            await previous?.value
            retired.retire(sequence: sequence, refIndex: refIndex, lines: lines, documentNumbers: numbers)
        }
    }

    /// uid prefix to frame key, from the tagged uid nodes of subframes.
    nonisolated static func framePrefixes(in root: ExtractionNode) -> [String: String] {
        var prefixes: [String: String] = [:]
        var stack = [root]
        while let node = stack.popLast() {
            stack.append(contentsOf: node.children)
            if let uid = node.uid.flatMap(ExtractionUID.init), let prefix = uid.prefix, let tag = node.joinTag, prefixes[prefix] == nil {
                prefixes[prefix] = tag.frameKey
            }
        }
        return prefixes
    }

    /// Iframe nodes with a uid and a rect whose content names no frame (no tagged node, no known uid prefix inside).
    nonisolated static func unattributedFrameNodes(in root: ExtractionNode, framePrefixes: [String: String]) -> [(uid: String, rect: CGRect)] {
        var out: [(uid: String, rect: CGRect)] = []
        var stack = [root]
        while let node = stack.popLast() {
            stack.append(contentsOf: node.children)
            if node.type == "iframe", let uid = node.uid, let rect = node.rect,
               ReaderRenderer.frameKey(inside: node, framePrefixes: framePrefixes) == nil {
                out.append((uid, rect))
            }
        }
        return out
    }

    /// Every frame key a join tag in the JSON names.
    nonisolated static func taggedFrameKeys(in root: ExtractionNode) -> Set<String> {
        var keys: Set<String> = []
        var stack = [root]
        while let node = stack.popLast() {
            stack.append(contentsOf: node.children)
            if let tag = node.joinTag { keys.insert(tag.frameKey) }
        }
        return keys
    }

    /// The frame's viewport origin in the main frame's viewport, now; zero for the main frame; nil without
    /// `frames.convert-rect` or when WebKit cannot map it.
    func liveOffset(of info: WKFrameInfo?) async -> CGPoint? {
        guard let info else { return .zero }
        guard spiFeatures.isUsable(.frameRectConversion) else { return nil }
        return try? await SPIWebView(webView).convertRect(CGRect(x: 0, y: 0, width: 1, height: 1), from: info).origin
    }

    // MARK: Refs

    /// What a ref names in the held read, checked against the page now.
    struct Target {
        let ref: String
        let line: ReaderLine
        /// nil when the read could not tell the line's frame (a frame the enumeration left out).
        let frame: ReaderReadFrame?
        /// The script ref that reaches the element in Offstage's world, when the join reached it.
        var scriptRef: String? { line.scriptRef }
    }

    /// Whether `text` has a ref's shape: a uid or a script ref.
    static func isRef(_ text: String) -> Bool { ExtractionUID(text) != nil || scriptRefDocument(text) != nil }

    /// The document id inside a script ref (`s<id>.<n>`), or nil when `text` is not one.
    static func scriptRefDocument(_ text: String) -> String? {
        guard text.hasPrefix("s"), let dot = text.lastIndex(of: ".") else { return nil }
        let document = text[text.index(after: text.startIndex)..<dot]
        let number = text[text.index(after: dot)...]
        guard !document.isEmpty, !number.isEmpty,
              document.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber) }),
              number.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return String(document)
    }

    /// The held read's line for `ref`, after checking that its frame still holds the read's document and, when the
    /// script can reach it, that the element is still in the page. Throws `staleRef` (see the type's notes) or
    /// `invalidRequest`.
    func resolve(_ ref: String, timeout: Duration = .seconds(5)) async throws(EngineError) -> Target {
        guard Self.isRef(ref) else { throw .invalidRequest("not a ref: expected a uid such as 177 or 5_1_361, or a script ref such as s1x2.3") }
        guard let held else { throw .staleRef(ref, reason: .unknown) }
        guard let line = held.line(for: ref) else {
            let reason = await staleReason(forMissing: ref, held: held)
            throw .staleRef(ref, reason: reason)
        }
        guard held.commitGeneration == commitGeneration else { throw .staleRef(ref, reason: .documentChanged) }
        let frame = held.frame(key: line.frameKey)
        let main = held.frames.first
        guard let checked = frame ?? main else { throw .staleRef(ref, reason: .documentChanged) }
        let scriptRefs = frame != nil ? [line.scriptRef].compactMap { $0 } : []
        let reply: Any?
        do {
            reply = try await ReaderScript.call("({ documentId: offstageReader.documentId, resolved: offstageReader.resolve(refs) })",
                                                arguments: ["refs": scriptRefs], in: webView, frame: checked.info, world: world,
                                                timeout: timeout)
        } catch {
            if ReaderFrames.isFrameGone(error) { throw .staleRef(ref, reason: .documentChanged) }
            throw error
        }
        guard let object = reply as? [String: Any], let live = object["documentId"] as? String else {
            throw .scriptFailed("the reader script's document check returned nothing")
        }
        guard live == checked.key, held.commitGeneration == commitGeneration else { throw .staleRef(ref, reason: .documentChanged) }
        if let resolved = (object["resolved"] as? [Any])?.first as? [String: Any], resolved["status"] as? String != "ok" {
            throw .staleRef(ref, reason: resolved["reason"] as? String == "document" ? .documentChanged : .elementGone)
        }
        return Target(ref: ref, line: line, frame: frame)
    }

    /// Why a well-formed ref is not in the held read: from the bridge as it is now, and the retired refs once the
    /// retirements begun so far have run.
    private func staleReason(forMissing ref: String, held: ReaderRead) async -> StaleRefReason {
        let current = Set(held.frames.map(\.documentNumber))
        let isHeldCurrent = held.commitGeneration == commitGeneration
        var reason = StaleRefReason.unknown
        if let document = Self.scriptRefDocument(ref) {
            if held.frames.contains(where: { $0.key == document }) {
                reason = isHeldCurrent ? .notInLatestRead : .documentChanged
            } else if documentNumbers[document] != nil {
                reason = .documentChanged
            }
        }
        let retired = retired
        await retiring?.value
        if let number = retired.number(for: ref) { return current.contains(number) && isHeldCurrent ? .notInLatestRead : .documentChanged }
        return reason
    }

    // MARK: Element state and hit tests

    /// The element's state now. A uid line the join did not reach reports what the read had (`source: .extraction`).
    func elementState(_ ref: String, timeout: Duration = .seconds(5)) async throws(EngineError) -> ReaderElementState {
        let target = try await resolve(ref, timeout: timeout)
        guard let scriptRef = target.scriptRef, let frame = target.frame else { return Self.extractionState(of: target.line) }
        let reply = try await callInFrame(Script.state, ["ref": scriptRef], frame: frame, ref: ref, timeout: timeout)
        guard let object = reply as? [String: Any] else { throw .scriptFailed("the reader script returned no element state") }
        try Self.throwIfStale(object, ref: ref)
        let frameRect = Self.rect(object["rect"])
        let offset = await liveOffset(of: frame.info)
        func bool(_ key: String) -> Bool? { object[key] as? Bool }
        return ReaderElementState(
            source: .page, role: object["role"] as? String ?? target.line.role, visible: bool("visible") ?? false,
            enabled: bool("enabled") ?? true, checked: (object["checked"] as? String).flatMap(ReaderElementState.Checked.init(rawValue:)),
            expanded: bool("expanded"), selected: bool("selected"), editable: bool("editable"), focused: bool("focused"),
            rect: offset.flatMap { offset in frameRect.map { $0.offsetBy(dx: offset.x, dy: offset.y) } })
    }

    /// The point a click on the ref would use and whether the frame's hit test reaches the element there. For a
    /// subframe element the hit test is the frame's own: something in a parent frame covering the frame is not seen.
    func hitTarget(_ ref: String, timeout: Duration = .seconds(5)) async throws(EngineError) -> ReaderHitTarget {
        let target = try await resolve(ref, timeout: timeout)
        guard let scriptRef = target.scriptRef, let frame = target.frame else {
            guard let rect = target.line.rect else { throw .actionFailed("the read has no box for this element") }
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let viewport = webView.bounds
            return ReaderHitTarget(point: center, framePoint: center, inViewport: viewport.contains(center), hit: nil, hitTag: nil,
                                   via: nil, source: .extraction)
        }
        let reply = try await callInFrame("offstageReader.point(ref)", ["ref": scriptRef], frame: frame, ref: ref, timeout: timeout)
        guard let object = reply as? [String: Any] else { throw .scriptFailed("the reader script returned no point") }
        try Self.throwIfStale(object, ref: ref)
        guard object["status"] as? String == "ok", let x = (object["x"] as? NSNumber)?.doubleValue,
              let y = (object["y"] as? NSNumber)?.doubleValue else {
            throw .actionFailed("the element has no box to click")
        }
        let framePoint = CGPoint(x: x, y: y)
        let offset = await liveOffset(of: frame.info)
        return ReaderHitTarget(point: offset.map { CGPoint(x: x + $0.x, y: y + $0.y) }, framePoint: framePoint,
                               inViewport: object["inViewport"] as? Bool ?? false, hit: object["hit"] as? Bool,
                               hitTag: object["hitTag"] as? String, via: object["via"] as? String, source: .page)
    }

    // MARK: Fill and select

    /// Types `text` into the ref's element by node id (`_performInteraction` text input), through the input actor's
    /// secret and redaction policy, with no judging and no read-back: the bridge's own tests use it. Fills through the engine
    /// go through text entry (`enterText`, ofs-vhe.11). The ref must have a uid: a widget the extraction gave none (an
    /// orphan) is refused as beyond this route (`gap: .notOnRoute(.spi)`), which the input router answers with the script
    /// route (ofs-vhe.10).
    func fill(_ ref: String, text: String, replacing: Bool = true, sensitivity: ActionSensitivity = .ordinary,
              redact: @Sendable (String) -> String = { $0 }, timeout: Duration = .seconds(10)) async throws(EngineError) -> ActionOutcome {
        let target = try await resolve(ref, timeout: timeout)
        guard let uid = target.line.uid else {
            throw InputAttempt.routeCannot(.targetUnaddressable, .capabilityUnavailable(
                "fill on the SPI route needs an element with a WebKit node id; this widget has a script ref only", gap: .notOnRoute(.spi)))
        }
        return try await input.perform(.fill(.node(uid), text: text, replacing: replacing), sensitivity: sensitivity,
                                       redact: redact, timeout: timeout)
    }

    /// Chooses the option of the ref's `<select>` that `value` names: the reader script finds it by value, else by trimmed
    /// label (`offstageReader.matchOption`, `ReaderOptionMatch`; a text that names none, only a disabled one, or several with
    /// different values fails with `optionMismatch` before anything is selected), `_performInteraction` selects it by node
    /// id with the option's value (never a click: no menu opens; WebKit matches the text against option values,
    /// harness/fixtures/notes/select-change.md), and the script then makes it the selected option by its index, when WebKit
    /// took another option with the same value (ofs-pel), and dispatches `input` and `change`, which the selection alone
    /// does not fire. The outcome says how the text matched (`OptionMatch`, ofs-vhe.19). What the input router may answer
    /// with the script route (ofs-vhe.10): the SPI missing, a select with no uid, and WebKit refusing the selection.
    func select(_ ref: String, value: String, redact: @Sendable (String) -> String = { $0 },
                timeout: Duration = .seconds(10)) async throws(EngineError) -> ActionOutcome {
        guard SPIConfiguration.isTextExtractionSettingOn(in: webView.configuration.preferences, features: spiFeatures) else {
            throw InputAttempt.routeCannot(.unavailable("text extraction on this web view"),
                                           .capabilityUnavailable("text extraction is not enabled on this web view"))
        }
        do { try spiFeatures.require(.interactionByNode) } catch {
            throw InputAttempt.routeCannot(.unavailable(SPIFeature.interactionByNode.rawValue), EngineError(error))
        }
        let target = try await resolve(ref, timeout: timeout)
        guard let uid = target.line.uid else {
            throw InputAttempt.routeCannot(.targetUnaddressable, .capabilityUnavailable(
                "select on the SPI route needs a <select> with a WebKit node id; this one has a script ref only", gap: .notOnRoute(.spi)))
        }
        guard let scriptRef = target.scriptRef, let frame = target.frame else {
            throw .actionFailed("the reader script cannot reach this select to announce the change; read the page again")
        }
        let found = try await callInFrame(Script.findOption, ["ref": scriptRef, "wanted": value], frame: frame, ref: ref, timeout: timeout)
        guard let object = found as? [String: Any] else { throw .scriptFailed("the reader script returned nothing for the select") }
        try Self.throwIfStale(object, ref: ref)
        switch object["status"] as? String {
        case "not-select": throw SelectRules.notASelect
        case "disabled": throw .actionFailed("the select is disabled")
        default: break
        }
        let chosen = try ReaderOptionMatch.require(object, wanted: value)
        let summary: String?
        let sentBefore = InputAttempt.willSend()
        do {
            summary = try await SPIWebView(webView).perform(InteractionRequest(action: .selectMenuItem, nodeIdentifier: uid, text: chosen.value),
                                                            timeout: timeout).summary
        } catch {
            let failure = Self.redacting(EngineError(error), redact)
            guard case .webKitFailure = error else { throw failure }
            throw InputAttempt.routeCannot(.refusedByWebKit, failure, afterSending: sentBefore)
        }
        let announced = try await callInFrame(Script.announce, ["ref": scriptRef, "chosen": chosen.value, "index": chosen.index,
                                                                "before": chosen.selectedBefore],
                                              frame: frame, ref: ref, timeout: timeout)
        guard announced as? Bool == true else { throw .actionFailed("the select did not take the option") }
        return ActionOutcome(summary: summary.map(redact), optionMatch: chosen.match)
    }

    // MARK: Helpers

    func callInFrame(_ expression: String, _ arguments: [String: Any], frame: ReaderReadFrame, ref: String,
                     timeout: Duration) async throws(EngineError) -> Any? {
        do {
            return try await ReaderScript.call(expression, arguments: arguments, in: webView, frame: frame.info, world: world,
                                               documentId: frame.key, timeout: timeout)
        } catch {
            if ReaderFrames.isStaleDocument(error) || ReaderFrames.isFrameGone(error) { throw .staleRef(ref, reason: .documentChanged) }
            throw error
        }
    }

    static func throwIfStale(_ object: [String: Any], ref: String) throws(EngineError) {
        guard object["status"] as? String == "stale" else { return }
        throw .staleRef(ref, reason: object["reason"] as? String == "document" ? .documentChanged : .elementGone)
    }

    static func redacting(_ error: EngineError, _ redact: (String) -> String) -> EngineError {
        switch error {
        case .actionFailed(let message): .actionFailed(redact(message))
        case .scriptFailed(let message): .scriptFailed(redact(message))
        case .optionMismatch(let miss): .optionMismatch(miss.redacted(by: redact))
        default: error
        }
    }

    static func rect(_ value: Any?) -> CGRect? {
        guard let box = value as? [String: Any], let x = (box["x"] as? NSNumber)?.doubleValue, let y = (box["y"] as? NSNumber)?.doubleValue else { return nil }
        return CGRect(x: x, y: y, width: (box["width"] as? NSNumber)?.doubleValue ?? 0, height: (box["height"] as? NSNumber)?.doubleValue ?? 0)
    }

    /// State from the read alone, for a uid the join did not reach: enabled and editable as the extraction's JSON carries
    /// them (`ReaderLine.ReadState`, ofs-vhe.13), the rest from the line's states.
    static func extractionState(of line: ReaderLine) -> ReaderElementState {
        func has(_ state: String) -> Bool { line.states.contains(state) }
        let checkable: Set<String> = ["checkbox", "radio", "switch", "menuitemcheckbox", "menuitemradio"]
        let read = line.element?.readState
        let enabled = !has("disabled") && read?.disabled != true
        let editable = read.map { ($0.typing == .value || $0.typing == .editable) && enabled && !$0.readOnly }
        return ReaderElementState(source: .extraction, role: line.role, visible: true, enabled: enabled,
                                  checked: checkable.contains(line.role) ? (has("checked") ? .checked : .unchecked) : nil,
                                  expanded: has("expanded") ? true : nil, selected: has("selected") ? true : nil,
                                  editable: editable, focused: nil, rect: line.rect)
    }

    /// Scripts run in the element's frame, in Offstage's world, with `offstageReader` in scope.
    enum Script {
        static let state = """
            (() => {
              const r = offstageReader;
              const found = r.resolve([ref])[0];
              if (found.status !== 'ok') return found;
              const el = r.element({ ref });
              const role = r.roleOf(el);
              const tag = el.localName;
              const aria = name => { const v = el.getAttribute(name); return v === null ? null : v.trim().toLowerCase(); };
              const visible = typeof el.checkVisibility === 'function'
                ? el.checkVisibility({ visibilityProperty: true })
                : el.getClientRects().length > 0;
              const enabled = !r.isDisabled(el);
              let checked = null;
              const checkable = ['checkbox', 'radio', 'switch', 'menuitemcheckbox', 'menuitemradio'];
              if (tag === 'input' && (el.type === 'checkbox' || el.type === 'radio')) {
                checked = el.type === 'checkbox' && el.indeterminate ? 'mixed' : el.checked ? 'checked' : 'unchecked';
              } else if (aria('aria-checked') !== null) {
                const v = aria('aria-checked');
                checked = v === 'true' ? 'checked' : v === 'mixed' ? 'mixed' : 'unchecked';
              } else if (checkable.includes(role)) {
                checked = 'unchecked';
              }
              let expanded = null;
              if (tag === 'summary' && el.parentElement && el.parentElement.localName === 'details') expanded = el.parentElement.open;
              else if (aria('aria-expanded') !== null) expanded = aria('aria-expanded') === 'true';
              let selected = null;
              if (tag === 'option') selected = el.selected;
              else if (aria('aria-selected') !== null) selected = aria('aria-selected') === 'true';
              const typing = r.typingKind(el);
              const editable = (typing === 'value' || typing === 'editable') && enabled && !r.isReadOnly(el);
              let active = document.activeElement;
              while (active && active.shadowRoot && active.shadowRoot.activeElement) active = active.shadowRoot.activeElement;
              const box = el.getBoundingClientRect();
              return { status: 'ok', role, tag, visible, enabled, checked, expanded, selected, editable, focused: active === el,
                       rect: { x: box.left, y: box.top, width: box.width, height: box.height } };
            })()
            """

        static let findOption = """
            (() => {
              const found = offstageReader.resolve([ref])[0];
              if (found.status !== 'ok') return found;
              const el = offstageReader.element({ ref });
              if (el.localName !== 'select') return { status: 'not-select' };
              if (el.disabled) return { status: 'disabled' };
              return offstageReader.matchOption(el, wanted);
            })()
            """

        /// After WebKit's choice: WebKit took an option whose value is `chosen` (else false); when that is not the option at
        /// `index` (duplicate values, ofs-pel: WebKit takes the first with the value), the one at `index` is made the
        /// selected option instead, for a multiple select by undoing only what WebKit added (`before`: the indices selected
        /// before). Then `input` and `change`.
        static let announce = """
            (() => {
              const el = offstageReader.element({ ref });
              if (!el || !Array.from(el.selectedOptions).some(o => o.value === chosen)) return false;
              const match = el.options[index];
              if (!match || match.value !== chosen) return false;
              if (!el.multiple) {
                if (el.selectedIndex !== index) el.selectedIndex = index;
              } else if (!match.selected) {
                for (const option of Array.from(el.options)) {
                  if (option !== match && option.selected && option.value === chosen && !before.includes(option.index)) option.selected = false;
                }
                match.selected = true;
              }
              el.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
              el.dispatchEvent(new Event('change', { bubbles: true }));
              return true;
            })()
            """
    }
}

/// The frames whose reader script may still hold a read's candidate list under its token. The script holds the list
/// weakly but keeps its entry until `MAX_READS` newer reads push it out, so a read releases it in every frame it tagged
/// or tried to tag, on every path: each per-frame call releases it in its own frame, and `releaseAll` the rest.
@MainActor
private final class TokenHolders {
    let token: String
    /// Frame key to the frame for script calls (nil: the main frame).
    private var frames: [String: WKFrameInfo?] = [:]

    init(token: String) { self.token = token }

    func add(_ frame: ReaderFrame) { frames.updateValue(frame.info, forKey: frame.key) }

    func remove(_ key: String) { frames.removeValue(forKey: key) }

    /// Releases the token in every frame still listed, all at once, each within `timeout`. A failure is ignored: a
    /// frame that is gone, or holds another document, took the list with it. The calls are unstructured tasks, so a
    /// canceled read still releases.
    func releaseAll(_ join: ReaderJoin, timeout: Duration = .seconds(2)) async {
        let pending = Array(frames.values)
        frames = [:]
        let token = token
        let releases = pending.map { info in
            Task { @MainActor in _ = try? await join.release(frame: info, token: token, timeout: timeout) }
        }
        for release in releases { await release.value }
    }
}

/// What one frame's script call asks for.
private struct FramePlan: Sendable {
    /// A candidate index, or a selector path in the main frame (`{path}` to the script).
    enum Target: Sendable {
        case index(Int)
        case path(String)
    }

    /// The place matcher's description of an orphan line (`offstageReader.orphans`).
    struct OrphanDescription: Sendable {
        var nodeName: String?
        var role: String?
        var rect: CGRect?
        var text: String?

        init(_ line: ReaderLine) {
            guard let element = line.element else { return }
            if !element.nodeName.isEmpty { nodeName = element.nodeName }
            role = element.authorRole
            rect = element.rect
            if let text = element.orphanText, !text.isEmpty { self.text = text }
        }

        func dictionary(withRect: Bool) -> [String: Any] {
            var description: [String: Any] = [:]
            if let nodeName { description["nodeName"] = nodeName }
            if let role { description["role"] = role }
            if withRect, let rect {
                description["rect"] = ["x": rect.origin.x, "y": rect.origin.y, "width": rect.width, "height": rect.height]
            }
            if let text { description["text"] = text }
            return description
        }
    }

    /// Lines with a target, in target order.
    var lines: [Int] = []
    var targets: [Target] = []
    /// Positions in `targets` whose names the policy wants.
    var suspects: [Int] = []
    var orphanLines: [Int] = []
    var descriptions: [OrphanDescription] = []
    var offset: CGPoint? = .zero

    mutating func add(line: Int, target: Target, isSuspect: Bool) {
        if isSuspect { suspects.append(targets.count) }
        lines.append(line)
        targets.append(target)
    }

    mutating func addOrphan(line: Int, description: OrphanDescription) {
        orphanLines.append(line)
        descriptions.append(description)
    }

    /// `targets` and `suspects` as the JSON text the frame call parses, with the number of targets it was made for. WebKit
    /// turns a call's arguments into script values on the main thread, which every session's calls wait for, and a string
    /// in about no time; the plan makes the text off the main actor (`encode`, ofs-7xb). With the reply as text too
    /// (`FrameReply.object`), the frame call of a page the size of Wikipedia's article (3,900 targets) went from about
    /// 2.5 ms of main-thread holds per read to none the contention test could see.
    private var encoded: (targets: Int, json: String)?

    /// Makes the JSON text of `targets` and `suspects` now; a target added after is encoded again by `arguments`.
    mutating func encode() { encoded = (targets.count, Self.json(targets: targets, suspects: suspects)) }

    private static func json(targets: [Target], suspects: [Int]) -> String {
        let list: [Any] = targets.map { target -> Any in
            switch target {
            case .index(let index): index
            case .path(let path): ["path": path]
            }
        }
        let data = (try? JSONSerialization.data(withJSONObject: ["targets": list, "suspects": suspects])) ?? Data(#"{"targets":[],"suspects":[]}"#.utf8)
        return String(decoding: data, as: UTF8.self)
    }

    func arguments(token: String) -> [String: Any] {
        let plan = encoded.flatMap { $0.targets == targets.count ? $0.json : nil } ?? Self.json(targets: targets, suspects: suspects)
        let descriptions = descriptions.map { $0.dictionary(withRect: offset != nil) }
        let offset = offset ?? .zero
        return ["token": token, "plan": plan, "descriptions": descriptions, "offset": ["x": offset.x, "y": offset.y]]
    }
}

/// The per-frame call of a read and its reply.
private enum FrameReply {
    struct LineReply {
        var ref: String?
        var name: ReaderMerge.ScriptName?
        var asked = false
        var hinted = false
        /// The place matcher found it (an orphan without a tag).
        var isPlaced = false
    }

    static let expression = """
        (() => {
          const r = offstageReader;
          try {
            const { targets, suspects } = JSON.parse(plan);
            const hinted = new Set(r.hints(token).ariaHidden);
            const want = new Set(suspects);
            const hintedAt = [];
            targets.forEach((t, i) => {
              if (typeof t === 'number' && hinted.has(t)) { hintedAt.push(i); want.add(i); }
              const el = r.element(t, token);
              if (el && el.hasAttribute('aria-labelledby')) want.add(i);
            });
            const nameAt = Array.from(want).sort((a, b) => a - b);
            const names = r.names(token, nameAt.map(i => targets[i]));
            const refs = r.refs(token, targets);
            const orphans = descriptions.length ? r.orphans(descriptions, { offset }) : [];
            return JSON.stringify({ nameAt, names, refs, hintedAt, orphans });
          } finally {
            r.release(token);
          }
        })()
        """

    /// A frame's reply as WebKit gave it, with its plan's lines, for the parse off the main actor.
    struct Raw: @unchecked Sendable {
        let value: Any?
        let lines: [Int]
        let orphanLines: [Int]
    }

    /// The reply's object. The script sends it as JSON text (ofs-7xb): WebKit turns an object reply into Foundation objects
    /// on the main thread, which every session's calls wait for, and hands over a string of any size in about no time; the
    /// text is parsed here, off the main actor (`FramePlan.encode` has the measurement). Lone surrogates in page text, which
    /// `JSON.stringify` writes as `\uD800` escapes, become U+FFFD first, as an object reply's strings became when read
    /// (`LoneSurrogates.repairedJSON`). The text is at most about 80,000 characters on the corpus and
    /// `contention-large.html` (3,900 targets), far below the string limits of the script engine and of WebKit's
    /// messages, which carry the extraction's megabytes.
    static func object(_ value: Any?) -> [String: Any]? {
        guard let text = value as? String else { return value as? [String: Any] }
        guard let data = LoneSurrogates.repairedJSON(text).data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func parse(_ plan: Raw) -> [Int: LineReply] {
        guard let reply = object(plan.value) else { return [:] }
        var out: [Int: LineReply] = [:]
        let refs = reply["refs"] as? [Any] ?? []
        for (position, line) in plan.lines.enumerated() {
            out[line] = LineReply(ref: position < refs.count ? refs[position] as? String : nil)
        }
        for position in reply["hintedAt"] as? [Int] ?? [] where position < plan.lines.count {
            out[plan.lines[position]]?.hinted = true
        }
        let nameAt = reply["nameAt"] as? [Int] ?? []
        let names = reply["names"] as? [Any] ?? []
        for (slot, position) in nameAt.enumerated() where position < plan.lines.count {
            out[plan.lines[position]]?.asked = true
            if slot < names.count { out[plan.lines[position]]?.name = ReaderMerge.ScriptName(reply: names[slot]) }
        }
        let orphans = reply["orphans"] as? [Any] ?? []
        for (position, line) in plan.orphanLines.enumerated() where position < orphans.count {
            guard let match = orphans[position] as? [String: Any], match["status"] as? String == "ok", let ref = match["ref"] as? String else {
                continue
            }
            out[line] = LineReply(ref: ref, name: ReaderMerge.ScriptName(reply: match), asked: false, hinted: false, isPlaced: true)
        }
        return out
    }
}
