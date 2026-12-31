import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The reader bridge (ofs-vhe.3) against hidden product tabs (`WebKitEngine`: windowless views from `WebViewFactory`
/// with beep and native popup suppression), fenced to loopback. Each test ends by checking that no window of this
/// process is visible and that the app never became active.
@MainActor
@Suite("Reader bridge", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ReaderBridgeTests {
    init() { _ = NSApplication.shared }

    // MARK: Rig

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let servers: [FixtureServer]
        /// The engine's own SPI view (`RegistrySwap.ownFeatures()`): it reads the registry until a test stubs it.
        let features: SPIFeatures

        func navigate(_ target: NavigationTarget) async throws {
            _ = try await engine.navigate(tab, to: target, timeout: .seconds(30))
        }

        /// A function body in the page's own world of `frame` (nil: main), for the fixtures' reports and setup.
        func pageScript(_ body: String, _ arguments: [String: Any] = [:], frame: WKFrameInfo? = nil) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: arguments, in: frame, contentWorld: .page)
        }

        func stop() {
            for server in servers { server.stop() }
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.isActive)
        }
    }

    private func rig(_ page: String, pair: Bool = false, directory: URL = FixtureServer.pagesDirectory) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let servers: [FixtureServer]
        if pair {
            let (first, second) = try await FixtureServer.startPair(serving: directory)
            servers = [first, second]
        } else {
            servers = [try await FixtureServer.start(serving: directory)]
        }
        return try await rig(url: servers[0].url(page), servers: servers)
    }

    private func rig(url: URL, servers: [FixtureServer]) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let features = RegistrySwap.ownFeatures()
        let engine = WebKitEngine(spiFeatures: features)
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(url), timeout: .seconds(60))
        return Rig(engine: engine, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), servers: servers, features: features)
    }

    /// The first element line with this role and name.
    private func line(_ read: ReaderRead, _ role: String, _ name: String) throws -> ReaderLine {
        try #require(read.lines.first { $0.role == role && $0.name == name }, "no \(role) \"\(name)\" in the read")
    }

    /// The read's text with refs masked: `[ref=uid]` for a uid, `[ref=s]` for a script ref.
    private func masked(_ read: ReaderRead) -> [String] {
        read.text.split(separator: "\n").map { line in
            String(line).replacingOccurrences(of: #"\[ref=s[0-9a-z]+\.\d+\]"#, with: "[ref=s]", options: .regularExpression)
                .replacingOccurrences(of: #"\[ref=[0-9_]+\]"#, with: "[ref=uid]", options: .regularExpression)
        }
    }

    /// Runs `expression` over the script refs of the lines at `indexes`, frame by frame, in Offstage's world, with
    /// `el` bound to each element (null when gone). Nothing is written into the page.
    private func eachElement(_ read: ReaderRead, _ indexes: [Int], bridge: ReaderBridge, _ expression: String) async throws -> [Int: Any] {
        var out: [Int: Any] = [:]
        for frame in read.frames {
            let mine = indexes.filter { read.lines[$0].scriptRef != nil && read.lines[$0].frameKey == frame.key }
            guard !mine.isEmpty else { continue }
            let body = "refs.map(ref => { const el = offstageReader.element({ ref }); return (\(expression)); })"
            let reply = try await ReaderScript.call(body, arguments: ["refs": mine.map { read.lines[$0].scriptRef! }], in: bridge.webView,
                                                    frame: frame.info, documentId: frame.key, timeout: .seconds(20)) as? [Any] ?? []
            for (slot, index) in mine.enumerated() where slot < reply.count && !(reply[slot] is NSNull) { out[index] = reply[slot] }
        }
        return out
    }

    /// Each joined line's data-fx.
    private func fixtureKeys(_ read: ReaderRead, bridge: ReaderBridge) async throws -> [Int: String] {
        try await eachElement(read, Array(read.lines.indices), bridge: bridge, "el && el.dataset ? (el.dataset.fx || null) : null")
            .compactMapValues { $0 as? String }
    }

    /// The confirm probe's unrendered check (the spike 6 confirm probe), ported: every interactive
    /// line with a ref, resolved to its element and checked with `checkVisibility({visibilityProperty: true})`.
    /// Lines the join did not reach are not judged.
    private func unrendered(_ read: ReaderRead, bridge: ReaderBridge) async throws -> (interactive: Int, judged: Int, unrendered: Int) {
        let interactive = read.lines.indices.filter { read.lines[$0].isInteractive && read.lines[$0].ref != nil }
        let visibility = try await eachElement(read, interactive, bridge: bridge,
                                               "el ? (el.checkVisibility ? el.checkVisibility({ visibilityProperty: true }) : el.getClientRects().length > 0) : null")
        return (interactive.count, visibility.count, visibility.values.filter { $0 as? Bool == false }.count)
    }

    /// Runs `body` with only the symbols `features` add stubbed, never the extraction or interaction core the read itself
    /// needs, in the rig's engine alone, and puts its view back right after.
    private func disablingOnly<T>(_ features: [SPIFeature], in rig: Rig, _ body: () async throws -> T) async throws -> T {
        let shared = Set(SPIFeature.textExtraction.requiredSymbols + SPIFeature.interactionClick.requiredSymbols)
        let extras = features.flatMap(\.requiredSymbols).filter { !shared.contains($0) }
        #expect(!extras.isEmpty)
        RegistrySwap.stub(entries: extras, in: rig.features)
        defer { RegistrySwap.restore(rig.features) }
        #expect(rig.features.isUsable(.textExtraction) && features.allSatisfy { !rig.features.isUsable($0) })
        return try await body()
    }

    private func expectStale(_ reason: StaleRefReason, _ ref: String, _ action: () async throws -> Void,
                             sourceLocation: SourceLocation = #_sourceLocation) async {
        do {
            try await action()
            Issue.record("\(ref) did not fail", sourceLocation: sourceLocation)
        } catch let error as EngineError {
            #expect(error == .staleRef(ref, reason: reason), "\(ref): \(error)", sourceLocation: sourceLocation)
        } catch {
            Issue.record("\(ref): \(error)", sourceLocation: sourceLocation)
        }
    }

    // MARK: The canary

    /// What reader-canary.html must read as. A change here is a change in WebKit's extraction or in one of its
    /// switches (the page's comments say which line watches which).
    static let canaryLines = [
        "- heading \"Canary\" [level=2]",
        "- link \"Plain link\" [ref=uid] -> /canary-plain",
        "- link \"Labeled link\" [ref=uid] -> /canary-labeled",
        "- link \"Faint link\" [ref=uid] -> /canary-faint",
        "- button \"Push\" [ref=uid]",
        "- textbox \"Your city\" [ref=uid]",
        "- checkbox \"Agree\" [ref=uid] [checked]",
        "- combobox \"Pick\" [ref=uid] options: \"One\", \"Two\" [selected]",
        "- button \"Search\" [ref=uid]",
        "- button \"More\" [ref=s]",
        "- tab \"Shadow tab\" [ref=s] [selected]",
    ]

    @Test("the canary page reads as its known lines: every switch applied, the JSON's shape as expected", .runLimit(.minutes(1)))
    func canary() async throws {
        let rig = try await rig("reader-canary.html")
        defer { rig.stop() }
        let read = try await rig.bridge.read()
        #expect(read.skippedSwitches.isEmpty)
        #expect(read.degraded.isEmpty, "\(read.degraded)")
        #expect(read.shapeProblems.isEmpty, "\(read.shapeProblems)")
        #expect(read.isComplete)
        let lines = masked(read).filter { !$0.contains("- text:") }
        #expect(lines == Self.canaryLines, "the canary read:\n\(lines.joined(separator: "\n"))")
        #expect(!read.text.contains("Clipped link"), "clipped content stays out")
        let search = try line(read, "button", "Search")
        #expect(search.extractionName.isEmpty)
        #expect(search.nameSource == .script(source: "content", reason: .extractionEmpty))
        #expect(rig.bridge.held?.sequence == read.sequence)
    }

    // MARK: Reading and the join

    @Test("a read across frames joins every uid, attributes subframe lines to their frame and gives every orphan a ref",
          .runLimit(.minutes(1)))
    func readAcrossFrames() async throws {
        let rig = try await rig("aria.html", pair: true, directory: FixtureServer.readerFixtureDirectory)
        defer { rig.stop() }
        let read = try await rig.bridge.read()
        #expect(read.frames.count == 3)
        #expect(read.isComplete)
        #expect(read.frames.dropFirst().filter(\.isCrossOrigin).count == 1)
        #expect(read.stats.unjoined == 0, "uid lines without a script ref: \(read.stats.unjoined)")
        #expect(read.stats.orphans >= 6 && read.stats.orphansUnmatched == 0, "\(read.stats)")
        let keys = try await fixtureKeys(read, bridge: rig.bridge)
        for frame in read.frames.dropFirst() {
            let origin = frame.isCrossOrigin ? "cross" : "same"
            let mine = read.lines.indices.filter { read.lines[$0].frameKey == frame.key && read.lines[$0].uid != nil }
            #expect(mine.count == 4, "\(origin) frame lines")
            #expect(mine.allSatisfy { (keys[$0] ?? "").hasPrefix(origin + ":") }, "\(origin) frame lines reach that frame's elements")
            #expect(mine.allSatisfy { read.lines[$0].uid!.contains("_") })
            // The frame's lines nest under its iframe line (ofs-5uz.14): every line from the iframe line to the frame's
            // last line is deeper than the iframe line, so the frame's content is one block under it.
            let all = read.lines.indices.filter { read.lines[$0].frameKey == frame.key }
            let first = try #require(all.first, "\(origin) frame has lines")
            let holder = try #require(read.lines[..<first].lastIndex { $0.role == "iframe" }, "\(origin) frame: an iframe line before its lines")
            let block = read.lines[(holder + 1)...all.last!]
            #expect(block.allSatisfy { $0.depth > read.lines[holder].depth }, "\(origin) frame's lines nest under its iframe line")
            #expect(block.allSatisfy { $0.frameKey == frame.key }, "\(origin) frame's lines are one block under its iframe line")
            #expect(read.lines[holder].frameKey == read.frames.first?.key, "\(origin) frame's iframe line is the main frame's")
        }
        for fx in ["option-banana", "summary-closed", "summary-open", "shadow-role-tab"] {
            let index = try #require(keys.first { $0.value == fx }?.key, "\(fx) has a line with a ref")
            #expect(read.lines[index].ref?.hasPrefix("s") == true, "\(fx) has a script ref")
        }
        // The extraction's names stay where the merge has no reason to replace them.
        let frameButtons = read.lines.filter { $0.role == "button" && $0.name == "Frame button" }
        #expect(frameButtons.count == 2)
        try recordMeasurement("aria-read", ["stats": try encoded(read.stats), "timings": try encoded(read.timings)])
    }

    @Test("without client attributes the read still renders, and the place matcher finds orphans, in a subframe too",
          .runLimit(.minutes(1)))
    func orphansByPlace() async throws {
        FixtureServer.inlinePages.withLock {
            $0["bridge-orphans.html"] = """
                <!doctype html><html><head><meta charset="utf-8"><title>Orphans</title>
                <style>body{margin:20px;font:16px -apple-system,sans-serif} iframe{margin-left:40px;border:2px solid #888}</style></head>
                <body><div style="height:300px"><div role="option" aria-selected="false">Main option</div></div>
                <iframe src="bridge-orphans-child.html" width="500" height="200" title="Child"></iframe></body></html>
                """
            $0["bridge-orphans-child.html"] = """
                <!doctype html><html><head><meta charset="utf-8"><title>Child</title>
                <style>body{margin:8px;font:16px -apple-system,sans-serif}.twins{position:relative;height:120px}
                .twins>[role=option]{position:absolute;left:10px;width:200px;height:24px}</style></head>
                <body><div class="twins"><div role="option" style="top:0">Twin</div><div role="option" style="top:40px">Twin</div>
                <div role="option" style="top:80px">Twin</div></div><button>Child button</button></body></html>
                """
        }
        let rig = try await rig("bridge-orphans.html")
        defer { rig.stop() }
        let read = try await disablingOnly([.clientAttributes], in: rig) { try await rig.bridge.read() }
        #expect(read.degraded.contains { $0.contains(SPIFeature.clientAttributes.rawValue) })
        #expect(read.stats.joinedByTag == 0)
        #expect(read.stats.orphans == 4 && read.stats.orphansPlaced == 4, "\(read.stats)")
        let twins = read.lines.filter { $0.role == "option" && $0.name == "Twin" }
        #expect(twins.count == 3)
        #expect(Set(twins.compactMap(\.ref)).count == 3, "the three twins get three refs, by place alone")
        let child = try #require(read.frames.last)
        #expect(twins.allSatisfy { $0.frameKey == child.key }, "the subframe's lines belong to it, matched by the iframe's place")
        // Each twin's ref names the element at that place: the state's rect (main viewport, through the frame's
        // offset) is where the extraction put it.
        for twin in twins {
            let state = try await rig.bridge.elementState(try #require(twin.ref))
            let rect = try #require(state.rect)
            let expected = try #require(twin.rect)
            #expect(abs(rect.minY - expected.minY) < 2 && abs(rect.minX - expected.minX) < 2, "\(rect) against \(expected)")
        }
        // The uid line in the subframe is reachable by uid and attributed to its frame.
        let button = try line(read, "button", "Child button")
        #expect(button.frameKey == child.key && button.scriptRef == nil)
        let state = try await rig.bridge.elementState(try #require(button.ref))
        #expect(state.source == .extraction)
    }

    // MARK: The merge rule

    @Test("the merge rule, rule by rule")
    func mergeRule() {
        typealias Name = ReaderMerge.ScriptName
        func decide(_ extraction: String, _ script: Name?, hinted: Bool = false) -> (String, ReaderNameSource) {
            let decision = ReaderMerge.decide(extraction: extraction, script: script, hinted: hinted)
            return (decision.name, decision.source)
        }
        #expect(decide("Save", nil) == ("Save", .extraction))
        #expect(decide("Save", Name(name: "", source: "none")) == ("Save", .extraction))
        #expect(decide("Save  now", Name(name: "Save now", source: "content")) == ("Save now", .extraction))
        #expect(decide("", Name(name: "^", source: "content", css: true)) == ("^", .script(source: "content", reason: .extractionEmpty)))
        #expect(decide("Long", Name(name: "Longer", source: "labelledby", truncated: true)) == ("Long", .extraction))
        #expect(decide("★", Name(name: "Favorite", source: "content", css: true)) == ("Favorite", .script(source: "content", reason: .extractionIconOnly)))
        #expect(decide("Star ★ 1.2k", Name(name: "Star", source: "content", ariaHidden: true)) == ("Star", .script(source: "content", reason: .ariaHidden)))
        #expect(decide("Star 12", Name(name: "Star", source: "content"), hinted: true) == ("Star", .script(source: "content", reason: .ariaHidden)))
        #expect(decide("Delete", Name(name: "Delete the repository", source: "labelledby")) == ("Delete the repository", .script(source: "labelledby", reason: .labeledBy)))
        #expect(decide("Size", Name(name: "Size (cm)", source: "label")) == ("Size (cm)", .script(source: "label", reason: .labels)))
        #expect(decide("Next", Name(name: "Next →", source: "content", css: true)) == ("Next →", .script(source: "content", reason: .generatedContent)))
        #expect(decide("X", Name(name: "Read more X", source: "content", visuallyHidden: true)) == ("Read more X", .script(source: "content", reason: .visuallyHidden)))
        #expect(decide("Menu", Name(name: "Main menu", source: "title")) == ("Menu", .extraction))
    }

    @Test("on the names fixture the merged names match the fixture: every case under 'all', suspects and hinted cases under the default",
          .runLimit(.minutes(2)))
    func mergeOnNamesFixture() async throws {
        let rig = try await rig("reader-names.html")
        defer { rig.stop() }
        var rows: [String: [String: Any]] = [:]
        for policy in [ReaderNamePolicy.all, .suspects] {
            let read = try await rig.bridge.read(names: policy)
            let keys = try await fixtureKeys(read, bridge: rig.bridge)
            let expected = try await eachElement(read, Array(keys.keys), bridge: rig.bridge,
                                                 "el && el.dataset && el.dataset.gap ? { name: el.dataset.name, gap: el.dataset.gap } : null")
            var checked = 0
            for (index, value) in expected {
                guard let expectation = value as? [String: Any], let want = expectation["name"] as? String, let fx = keys[index] else { continue }
                let line = read.lines[index]
                checked += 1
                let squash = { (text: String) in text.filter { !$0.isWhitespace } }
                let exact = line.name == ExtractionText.collapse(want)
                let contained = !line.name.isEmpty && squash(want).contains(squash(line.name))
                rows[fx, default: [:]]["gap"] = expectation["gap"]
                rows[fx, default: [:]][policy == .all ? "all" : "suspects"] = exact ? "exact" : contained ? "contained" : "different"
                if policy == .all {
                    #expect(exact, "\(fx) (all): \(line.name.debugDescription) against \(want.debugDescription)")
                } else {
                    #expect(exact || contained, "\(fx) (suspects): \(line.name.debugDescription) against \(want.debugDescription)")
                    if ReaderMerge.isSuspect(read.lines[index]) || line.extractionName.isEmpty {
                        #expect(exact, "\(fx) is a suspect line: \(line.name.debugDescription) against \(want.debugDescription)")
                    }
                }
            }
            #expect(checked >= 30, "\(policy): \(checked) fixture cases have lines")
        }
        try recordMeasurement("names-merge", ["cases": rows])
    }

    // MARK: Stale refs

    @Test("uid and script refs from a page left behind fail as document-changed, the same way every time, before and after a new read",
          .runLimit(.minutes(1)))
    func staleAfterNavigation() async throws {
        let rig = try await rig("reader-canary.html")
        defer { rig.stop() }
        let read = try await rig.bridge.read()
        let uid = try #require(try line(read, "button", "Push").ref)
        let script = try #require(try line(read, "button", "More").ref)
        #expect(try await rig.bridge.elementState(uid).visible)
        #expect(try await rig.bridge.elementState(script).expanded == false)

        try await rig.navigate(.url(rig.servers[0].url("select.html")))
        for _ in 0..<2 {
            await expectStale(.documentChanged, uid) { _ = try await rig.bridge.elementState(uid) }
            await expectStale(.documentChanged, script) { _ = try await rig.bridge.hitTarget(script) }
            await expectStale(.documentChanged, uid) { _ = try await rig.bridge.fill(uid, text: "x") }
        }
        let next = try await rig.bridge.read()
        #expect(next.line(for: uid) == nil, "WebKit does not reuse a uid within the process")
        for _ in 0..<2 {
            await expectStale(.documentChanged, uid) { _ = try await rig.bridge.elementState(uid) }
            await expectStale(.documentChanged, script) { _ = try await rig.bridge.elementState(script) }
        }
        await expectStale(.unknown, "987654") { _ = try await rig.bridge.elementState("987654") }
        await #expect(throws: EngineError.self) { _ = try await rig.bridge.elementState("not a ref") }
        // A ref of the current document that the latest read lacks.
        let menu = try line(next, "combobox", "FxMenu")
        _ = try await rig.pageScript("document.getElementById('menu').remove()")
        await expectStale(.elementGone, try #require(menu.ref)) { _ = try await rig.bridge.elementState(menu.ref!) }
        _ = try await rig.bridge.read()
        await expectStale(.notInLatestRead, menu.ref!) { _ = try await rig.bridge.elementState(menu.ref!) }
    }

    @Test("refs fail as document-changed after a reload", .runLimit(.minutes(1)))
    func staleAfterReload() async throws {
        let rig = try await rig("reader-canary.html")
        defer { rig.stop() }
        let read = try await rig.bridge.read()
        let uid = try #require(try line(read, "button", "Push").ref)
        let script = try #require(try line(read, "button", "More").ref)
        try await rig.navigate(.reload)
        for _ in 0..<2 {
            await expectStale(.documentChanged, uid) { _ = try await rig.bridge.elementState(uid) }
            await expectStale(.documentChanged, script) { _ = try await rig.bridge.elementState(script) }
        }
        let next = try await rig.bridge.read()
        #expect(next.line(for: uid) == nil, "a reload renumbers uids")
        await expectStale(.documentChanged, uid) { _ = try await rig.bridge.elementState(uid) }
        await expectStale(.documentChanged, script) { _ = try await rig.bridge.elementState(script) }
    }

    @Test("refs fail as document-changed after going back into the page cache, where WebKit revives the old uids",
          .runLimit(.minutes(1)))
    func staleAfterPageCache() async throws {
        let rig = try await rig("reader-canary.html")
        defer { rig.stop() }
        let read = try await rig.bridge.read()
        let push = try line(read, "button", "Push")
        let uid = try #require(push.ref)
        let script = try #require(try line(read, "button", "More").ref)
        let companion = try #require(push.scriptRef)
        _ = try await rig.pageScript("window.__bridgeStamp = 'kept'")
        let generation = rig.bridge.commitGeneration

        try await rig.navigate(.url(rig.servers[0].url("select.html")))
        try await rig.navigate(.back)
        #expect(try await rig.pageScript("return window.__bridgeStamp || null") as? String == "kept", "back restored the page from the cache")
        #expect(rig.bridge.commitGeneration == generation + 2, "the restore counted as a main-frame commit")
        // WebKit's uid works again in a raw extraction: only Offstage's checks keep the old ref stale.
        let raw = try await SPIWebView(rig.view).extractText(ExtractionRequest(format: .json, nodeIdentifiers: .interactive, includesRects: true))
        let revived = try await raw.handle(forNodeIdentifier: uid) != nil
        for _ in 0..<2 {
            await expectStale(.documentChanged, uid) { _ = try await rig.bridge.elementState(uid) }
            await expectStale(.documentChanged, script) { _ = try await rig.bridge.elementState(script) }
            await expectStale(.documentChanged, uid) { _ = try await rig.bridge.select(uid, value: "x") }
        }
        // The script's own check, without the commit counter: the restored document has a new id.
        let reply = try await ReaderScript.call("offstageReader.resolve([ref])[0]", arguments: ["ref": companion], in: rig.view, timeout: .seconds(5))
        #expect((reply as? [String: Any])?["reason"] as? String == "document")
        try recordMeasurement("page-cache", ["uidRevivedInWebKit": revived, "commitsCounted": rig.bridge.commitGeneration - generation])
    }

    @Test("refs from a subframe that navigated fail as document-changed; the main frame's and the other frame's still work",
          .runLimit(.minutes(1)))
    func staleInSubframe() async throws {
        let rig = try await rig("aria.html", pair: true, directory: FixtureServer.readerFixtureDirectory)
        defer { rig.stop() }
        let read = try await rig.bridge.read()
        let same = try #require(read.frames.first { !$0.isMainFrame && !$0.isCrossOrigin })
        let cross = try #require(read.frames.first { $0.isCrossOrigin })
        let sameField = try #require(read.lines.first { $0.frameKey == same.key && $0.role == "textbox" })
        let crossField = try #require(read.lines.first { $0.frameKey == cross.key && $0.role == "textbox" })
        let mainLine = try #require(read.lines.first { $0.frameKey == read.frames[0].key && $0.uid != nil && $0.role == "button" })
        let uid = try #require(sameField.ref)
        let script = try #require(sameField.scriptRef)
        #expect(try await rig.bridge.elementState(uid).editable == true)

        _ = try await rig.pageScript("document.querySelector('iframe[title=\"Same-origin frame\"]').src = 'aria-frame.html?origin=same&v=2'")
        let deadline = ContinuousClock.now + .seconds(10)
        var moved = false
        while ContinuousClock.now < deadline, !moved {
            try await Task.sleep(for: .milliseconds(100))
            let live = try? await ReaderScript.call("offstageReader.documentId", in: rig.view, frame: same.info, timeout: .seconds(2)) as? String
            moved = live != nil && live != same.key
        }
        #expect(moved, "the frame loaded another document")
        for _ in 0..<2 {
            await expectStale(.documentChanged, uid) { _ = try await rig.bridge.elementState(uid) }
            await expectStale(.documentChanged, uid) { _ = try await rig.bridge.fill(uid, text: "x") }
        }
        // The companion script ref is not shown by the read, but resolves through the held read the same way.
        await expectStale(.documentChanged, script) { _ = try await rig.bridge.elementState(script) }
        #expect(try await rig.bridge.elementState(try #require(mainLine.ref)).visible)
        #expect(try await rig.bridge.elementState(try #require(crossField.ref)).editable == true)
    }

    @Test("subframe refs, uid and script, fail as document-changed after the page reloads and after back into the page cache",
          .runLimit(.minutes(1)))
    func staleSubframeAfterReloadAndPageCache() async throws {
        let rig = try await rig("aria.html", pair: true, directory: FixtureServer.readerFixtureDirectory)
        defer { rig.stop() }
        var restored: [Bool] = []
        for step in [NavigationTarget.reload, .back] {
            if step == .back {
                _ = try await rig.pageScript("window.__bridgeStamp = 'kept'")
            }
            let read = try await rig.bridge.read()
            var refs: [String] = []
            for frame in read.frames.dropFirst() {
                let field = try #require(read.lines.first { $0.frameKey == frame.key && $0.role == "textbox" })
                refs += [try #require(field.ref), try #require(field.scriptRef)]
                #expect(try await rig.bridge.elementState(field.ref!).editable == true)
            }
            if step == .back {
                try await rig.navigate(.url(rig.servers[0].url("lifetime.html")))
                try await rig.navigate(.back)
                restored.append(try await rig.pageScript("return window.__bridgeStamp || null") as? String == "kept")
            } else {
                try await rig.navigate(.reload)
            }
            for ref in refs {
                await expectStale(.documentChanged, ref) { _ = try await rig.bridge.elementState(ref) }
                await expectStale(.documentChanged, ref) { _ = try await rig.bridge.hitTarget(ref) }
            }
            // After a new read: a reload renumbers every uid, so all stay stale. After the page cache, WebKit's revived
            // uids are in the new read again, naming the same elements, so they resolve; script refs never revive.
            let next = try await rig.bridge.read()
            var revived = 0
            for ref in refs {
                if ref.hasPrefix("s") || step == .reload {
                    #expect(next.line(for: ref) == nil, "\(ref) is not in the new read")
                    await expectStale(.documentChanged, ref) { _ = try await rig.bridge.elementState(ref) }
                } else if next.line(for: ref) != nil {
                    revived += 1
                    #expect(try await rig.bridge.elementState(ref).editable == true)
                } else {
                    await expectStale(.documentChanged, ref) { _ = try await rig.bridge.elementState(ref) }
                }
            }
            if step == .back { restored.append(revived == 2) }
        }
        try recordMeasurement("subframe-page-cache", ["restoredFromPageCache": restored[0], "uidsInTheNextRead": restored.count > 1 && restored[1]])
    }

    // MARK: Element state and hit tests

    @Test("element state: checked, expanded, selected, editable, enabled, focused and the box, in the main frame and a subframe",
          .runLimit(.minutes(1)))
    func elementState() async throws {
        let rig = try await rig("reader-canary.html")
        defer { rig.stop() }
        let read = try await rig.bridge.read()
        let agree = try await rig.bridge.elementState(try #require(try line(read, "checkbox", "Agree").ref))
        #expect(agree.checked == .checked && agree.source == .page && agree.role == "checkbox")
        let more = try await rig.bridge.elementState(try #require(try line(read, "button", "More").ref))
        #expect(more.expanded == false && more.visible)
        let tab = try await rig.bridge.elementState(try #require(try line(read, "tab", "Shadow tab").ref))
        #expect(tab.selected == true)
        let cityLine = try line(read, "textbox", "Your city")
        let city = try await rig.bridge.elementState(try #require(cityLine.ref))
        #expect(city.editable == true && city.enabled && city.focused == false && city.checked == nil)
        let push = try await rig.bridge.elementState(try #require(try line(read, "button", "Push").ref))
        #expect(push.enabled && push.editable == false && push.expanded == nil)
        let rect = try #require(city.rect)
        let expected = try #require(cityLine.rect)
        #expect(abs(rect.minX - expected.minX) < 1.5 && abs(rect.minY - expected.minY) < 1.5, "\(rect) against \(expected)")
        _ = try await rig.bridge.fill(cityLine.ref!, text: "Oslo")
        #expect(try await rig.bridge.elementState(cityLine.ref!).focused == true)
        _ = try await rig.pageScript("document.querySelector('button').disabled = true")
        #expect(try await rig.bridge.elementState(try line(read, "button", "Push").ref!).enabled == false)
    }

    @Test("element state and hit points in subframes are in the main frame's viewport", .runLimit(.minutes(1)))
    func subframeGeometry() async throws {
        let rig = try await rig("aria.html", pair: true, directory: FixtureServer.readerFixtureDirectory)
        defer { rig.stop() }
        _ = try await rig.pageScript("window.scrollTo(0, document.body.scrollHeight)")
        let read = try await rig.bridge.read()
        for frame in read.frames.dropFirst() {
            let button = try #require(read.lines.first { $0.frameKey == frame.key && $0.role == "button" })
            let expected = try #require(button.rect)
            let state = try await rig.bridge.elementState(try #require(button.ref))
            let rect = try #require(state.rect)
            #expect(abs(rect.minX - expected.minX) < 1.5 && abs(rect.minY - expected.minY) < 1.5, "\(rect) against \(expected)")
            let hit = try await rig.bridge.hitTarget(button.ref!)
            let point = try #require(hit.point)
            #expect(expected.insetBy(dx: -1, dy: -1).contains(point), "\(point) in \(expected)")
            #expect(hit.hit == true && hit.inViewport)
        }
    }

    @Test("the hit-target check: the element's own point, a covered element, and a box out of view", .runLimit(.minutes(1)))
    func hitTarget() async throws {
        let rig = try await rig("reader-canary.html")
        defer { rig.stop() }
        let read = try await rig.bridge.read()
        let pushLine = try line(read, "button", "Push")
        let push = try await rig.bridge.hitTarget(try #require(pushLine.ref))
        #expect(push.hit == true && push.inViewport && push.source == .page)
        let pushRect = try #require(pushLine.rect)
        let pushPoint = try #require(push.point)
        #expect(pushRect.insetBy(dx: -1, dy: -1).contains(pushPoint))
        _ = try await rig.pageScript("""
            const b = document.querySelector('button').getBoundingClientRect();
            const cover = document.createElement('div');
            cover.id = 'cover';
            cover.style.cssText = `position:fixed;left:${b.left - 5}px;top:${b.top - 5}px;width:${b.width + 10}px;height:${b.height + 10}px;background:white`;
            document.body.append(cover);
            """)
        let covered = try await rig.bridge.hitTarget(pushLine.ref!)
        #expect(covered.hit == false && covered.hitTag == "div")
        _ = try await rig.pageScript("document.getElementById('cover').remove(); document.body.style.height = '5000px'; window.scrollTo(0, 3000)")
        let away = try await rig.bridge.hitTarget(pushLine.ref!)
        #expect(away.inViewport == false && away.hit == nil)
    }

    // MARK: Fill and select

    @Test("fill by node id types into the main frame and both subframes with one trusted input event each", .runLimit(.minutes(1)))
    func fill() async throws {
        let rig = try await rig("aria.html", pair: true, directory: FixtureServer.readerFixtureDirectory)
        defer { rig.stop() }
        let read = try await rig.bridge.read()
        for frame in read.frames.dropFirst() {
            let field = try #require(read.lines.first { $0.frameKey == frame.key && $0.role == "textbox" })
            _ = try await rig.bridge.fill(try #require(field.ref), text: "typed")
            let report = try await rig.pageScript(
                "const el = document.querySelector('input'); return [el.value, el.dataset.inputs || '0', el.dataset.trustedInputs || '0']",
                frame: frame.info) as? [String]
            #expect(report == ["typed", "1", "1"], "\(frame.isCrossOrigin ? "cross" : "same")-origin frame: \(report ?? [])")
        }
        let orphan = try #require(read.lines.first { $0.isOrphan && $0.ref != nil })
        await #expect(throws: EngineError.self) { _ = try await rig.bridge.fill(orphan.ref!, text: "x") }
    }

    @Test("select by node id picks the option by value or label, fires input and change, and never opens a menu", .runLimit(.minutes(1)))
    func select() async throws {
        #expect(NativePopupSuppression.menuRoute == .menuGate, "the menu gate is in place")
        let rig = try await rig("select.html")
        defer { rig.stop() }
        let menus = NativePopupSuppression.suppressedMenuCount
        let catches = NativePopupSuppression.safetyNetCancellationCount
        let read = try await rig.bridge.read()
        let menu = try #require(try line(read, "combobox", "FxMenu").ref)
        _ = try await rig.bridge.select(menu, value: "Charlie")
        let coded = try #require(try line(read, "combobox", "FxCoded").ref)
        _ = try await rig.bridge.select(coded, value: "Banana")
        let json = try await rig.pageScript("return JSON.stringify(__fixture.report())") as? String
        let text = try #require(json)
        let report = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let state = report["state"] as? [String: Any] ?? [:]
        #expect(state["menu"] as? String == "Charlie")
        #expect(state["coded"] as? String == "b2")
        #expect(state["handler_menu_input"] as? Int == 1 && state["handler_menu_change"] as? Int == 1, "\(state)")
        #expect(state["handler_coded_change"] as? Int == 1)
        #expect(state["dependent_enabled"] as? Bool == true, "the page's change handler ran")
        #expect(NativePopupSuppression.suppressedMenuCount == menus, "no menu began to open")
        #expect(NativePopupSuppression.safetyNetCancellationCount == catches)

        let gems = try #require(try line(read, "combobox", "FxGems").ref)
        let options = [SelectOption(label: "Ruby", value: "Ruby", isSelected: true), SelectOption(label: "Quartz", value: "Quartz", isDisabled: true),
                       SelectOption(label: "Sapphire", value: "Sapphire")]
        await #expect(throws: EngineError.optionMismatch(OptionMismatch(wanted: "Quartz", reason: .disabled(.value), optionCount: 3,
                                                                       listed: options, pool: .all))) {
            _ = try await rig.bridge.select(gems, value: "Quartz")
        }
        await #expect(throws: EngineError.optionMismatch(OptionMismatch(wanted: "Opal", reason: .noMatch, optionCount: 3, listed: options,
                                                                       pool: .all))) {
            _ = try await rig.bridge.select(gems, value: "Opal")
        }
        let before = try #require(try line(read, "textbox", "FxBeforeSelect").ref)
        await #expect(throws: EngineError.invalidRequest("the element is not a <select>")) { _ = try await rig.bridge.select(before, value: "a") }
        _ = try await rig.bridge.fill(before, text: "typed")
        #expect(try await rig.pageScript("return document.getElementById('before').value") as? String == "typed")
    }

    @Test("a missing feature is a capability error or a degraded read, never a fallback that opens native UI", .runLimit(.minutes(1)))
    func capabilityErrors() async throws {
        let rig = try await rig("reader-canary.html")
        defer { rig.stop() }
        let read = try await rig.bridge.read()
        let pick = try #require(try line(read, "combobox", "Pick").ref)
        let city = try #require(try line(read, "textbox", "Your city").ref)
        let menus = NativePopupSuppression.suppressedMenuCount

        let (selectError, fillError) = try await disablingOnly([.interactionByNode], in: rig) { () async -> (EngineError?, EngineError?) in
            var errors: (EngineError?, EngineError?) = (nil, nil)
            do { _ = try await rig.bridge.select(pick, value: "One") } catch let error as EngineError { errors.0 = error } catch {}
            do { _ = try await rig.bridge.fill(city, text: "x") } catch let error as EngineError { errors.1 = error } catch {}
            return errors
        }
        for (action, error) in [("select", selectError), ("fill", fillError)] {
            guard case .capabilityUnavailable? = error else { Issue.record("\(action): \(String(describing: error))"); continue }
        }
        #expect(try await rig.pageScript("return document.querySelector('select').value") as? String == "Two", "nothing reached the page")
        #expect(try await rig.pageScript("return document.querySelector('input').value") as? String == "")
        #expect(NativePopupSuppression.suppressedMenuCount == menus)

        let unclipped = try await disablingOnly([.extractionClippedContent], in: rig) { try await rig.bridge.read() }
        #expect(unclipped.skippedSwitches == [.clippedContent])
        #expect(unclipped.degraded.contains { $0.contains(SPIFeature.extractionClippedContent.rawValue) })
        // WebKit's default keeps clipped content with its full rect (27.3), so the empty-rect filter cannot drop it:
        // the read shows it and says why.
        #expect(unclipped.text.contains("Clipped link"))
        #expect(unclipped.lines.count == read.lines.count + 1)

        // WebKit's default for a missing URL switch is on (27.3): the read is the same, and says what it skipped.
        let urlless = try await disablingOnly([.extractionURLs], in: rig) { try await rig.bridge.read() }
        #expect(urlless.skippedSwitches == [.urls])
        #expect(urlless.degraded.isEmpty)

        let joinless = try await disablingOnly([.clientAttributes, .selectorPath], in: rig) { try await rig.bridge.read() }
        #expect(joinless.stats.joinedByTag == 0 && joinless.stats.joinedByPath == 0)
        #expect(joinless.stats.unjoined == joinless.stats.uidLines && joinless.stats.uidLines > 0)
        #expect(joinless.stats.orphansPlaced == 2, "the summary and the shadow tab, by place")
    }

    // MARK: The read's token and the held read

    /// Main-actor state a step hook writes and the test reads.
    @MainActor
    final class HookState {
        var tokens: [String] = []
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
    }

    /// The frames whose reader script still holds `token`. `release` answers whether it had the token, so asking is
    /// also a release; each call is checked against the frame's document.
    private func framesHolding(_ token: String, in frames: [ReaderReadFrame], view: WKWebView) async throws -> [String] {
        var holding: [String] = []
        for frame in frames {
            let had = try await ReaderScript.call("offstageReader.release(token)", arguments: ["token": token], in: view,
                                                  frame: frame.info, documentId: frame.key, timeout: .seconds(5)) as? Bool
            if had != false { holding.append(frame.isMainFrame ? "main" : frame.isCrossOrigin ? "cross" : "same") }
        }
        return holding
    }

    @Test("a read releases its token in every frame, cross-origin included, when it succeeds and when it fails at any step",
          .runLimit(.minutes(1)))
    func tokenRelease() async throws {
        let rig = try await rig("aria.html", pair: true, directory: FixtureServer.readerFixtureDirectory)
        defer { rig.bridge.stepHook = nil; rig.stop() }
        let state = HookState()
        rig.bridge.stepHook = { _, token in if state.tokens.last != token { state.tokens.append(token) } }
        let read = try await rig.bridge.read()
        #expect(read.frames.count == 3 && read.stats.framesUnjoined == 0)
        let readToken = try #require(state.tokens.last)
        #expect(try await framesHolding(readToken, in: read.frames, view: rig.view) == [])

        for step in [ReaderReadStep.tagged, .rendered, .frameCalls] {
            rig.bridge.stepHook = { (at, token) throws(EngineError) in
                if state.tokens.last != token { state.tokens.append(token) }
                if at == step { throw .actionFailed("injected at \(at)") }
            }
            await #expect(throws: EngineError.actionFailed("injected at \(step)")) { _ = try await rig.bridge.read() }
            let token = try #require(state.tokens.last)
            let holding = try await framesHolding(token, in: read.frames, view: rig.view)
            #expect(holding.isEmpty, "failed at \(step): \(holding) still hold the token")
            #expect(rig.bridge.held?.sequence == read.sequence, "a failed read leaves the held read alone")
        }
        #expect(Set(state.tokens).count == 4)

        // Without frames.additional-frames the cross-origin frame is tagged but not extracted: its token goes too.
        rig.bridge.stepHook = { _, token in if state.tokens.last != token { state.tokens.append(token) } }
        let partial = try await disablingOnly([.frameExtraction], in: rig) { try await rig.bridge.read() }
        #expect(partial.degraded.contains { $0.contains(SPIFeature.frameExtraction.rawValue) })
        #expect(partial.omittedFrames == 1 && !partial.isComplete)
        let cross = try #require(partial.frames.first { $0.isCrossOrigin })
        let same = try #require(partial.frames.dropFirst().first { !$0.isCrossOrigin })
        #expect(!partial.lines.contains { $0.frameKey == cross.key }, "no line of the cross-origin frame")
        #expect(partial.lines.filter { $0.frameKey == same.key && $0.uid != nil }.count == 4, "the same-origin frame is read")
        let partialToken = try #require(state.tokens.last)
        #expect(try await framesHolding(partialToken, in: partial.frames, view: rig.view) == [])
    }

    @Test("of two overlapping reads the one that began later stays held, though the earlier one ends last", .runLimit(.minutes(1)))
    func overlappingReads() async throws {
        let rig = try await rig("reader-canary.html")
        defer { rig.bridge.stepHook = nil; rig.stop() }
        let state = HookState()
        rig.bridge.stepHook = { step, token in
            guard step == .tagged, state.tokens.isEmpty else { return }
            state.tokens.append(token)
            await state.wait()
        }
        let bridge = rig.bridge
        let earlier = Task { @MainActor () throws -> (sequence: Int, orphan: String?) in
            let read = try await bridge.read()
            return (read.sequence, read.lines.first { $0.isOrphan && $0.ref != nil }?.ref)
        }
        while state.tokens.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let later = try await rig.bridge.read()
        state.open()
        let first = try await earlier.value
        #expect(first.sequence < later.sequence)
        #expect(rig.bridge.held?.sequence == later.sequence, "the later read stays held")
        let push = try #require(try line(later, "button", "Push").ref)
        _ = try await rig.bridge.resolve(push)
        // A ref of the earlier read that the later one also has (a script ref is per element) resolves.
        _ = try await rig.bridge.resolve(try #require(first.orphan))
    }

    @Test("a ref absent from the held read keeps its retired document while any of the last 8 replaced reads had it",
          .runLimit(.minutes(1)))
    func retiredRefsSurviveEviction() async throws {
        let rig = try await rig("reader-canary.html")
        defer { rig.stop() }
        _ = try await rig.bridge.read()
        let second = try await rig.bridge.read()
        let push = try #require(try line(second, "button", "Push").ref)
        _ = try await rig.pageScript("document.querySelector('button').remove()")
        // Eight more reads: the first read's refs retire past the window; the second read's are still inside it.
        for _ in 0..<ReaderBridge.retiredReads { _ = try await rig.bridge.read() }
        #expect(rig.bridge.held?.line(for: push) == nil)
        await expectStale(.notInLatestRead, push) { _ = try await rig.bridge.resolve(push) }
    }

    @Test("select by node id in a same-origin and a cross-origin subframe: the option, one input and one change, no menu",
          .runLimit(.minutes(1)))
    func selectInSubframes() async throws {
        #expect(NativePopupSuppression.menuRoute == .menuGate, "the menu gate is in place")
        FixtureServer.inlinePages.withLock {
            $0["bridge-frame-select.html"] = """
                <!doctype html><html><head><meta charset="utf-8"><title>Frame select</title></head><body>
                <iframe src="bridge-frame-select-child.html" title="Same" width="400" height="80"></iframe>
                <iframe id="cross" title="Cross" width="400" height="80"></iframe>
                <script>document.getElementById('cross').src = 'http://localhost:' + (Number(location.port) + 1) + '/bridge-frame-select-child.html';</script>
                </body></html>
                """
            $0["bridge-frame-select-child.html"] = """
                <!doctype html><html><head><meta charset="utf-8"><title>Child</title></head><body>
                <label for="fruit">Fruit</label> <select id="fruit"><option value="a">Apple</option><option value="b2">Banana</option>
                <option value="c">Cherry</option></select>
                <script>const s = document.getElementById('fruit'); let inputs = 0, changes = 0;
                s.addEventListener('input', () => { inputs += 1; }); s.addEventListener('change', () => { changes += 1; });
                window.report = () => [s.value, String(inputs), String(changes)];</script></body></html>
                """
        }
        let rig = try await rig("bridge-frame-select.html", pair: true)
        defer { rig.stop() }
        let menus = NativePopupSuppression.suppressedMenuCount
        let catches = NativePopupSuppression.safetyNetCancellationCount
        let read = try await rig.bridge.read()
        #expect(read.frames.count == 3 && read.frames.dropFirst().filter(\.isCrossOrigin).count == 1)
        for frame in read.frames.dropFirst() {
            let select = try #require(read.lines.first { $0.frameKey == frame.key && $0.role == "combobox" })
            #expect(select.uid?.contains("_") == true && select.scriptRef != nil)
            _ = try await rig.bridge.select(try #require(select.ref), value: "Banana")
            let report = try await rig.pageScript("return window.report()", frame: frame.info) as? [String]
            #expect(report == ["b2", "1", "1"], "\(frame.isCrossOrigin ? "cross" : "same")-origin frame: \(report ?? [])")
        }
        #expect(NativePopupSuppression.suppressedMenuCount == menus, "no menu began to open")
        #expect(NativePopupSuppression.safetyNetCancellationCount == catches)
    }

    // MARK: Corpus

    @Test("on the five corpus pages the merged read has no unrendered interactive line; counts and timings recorded",
          .runLimit(.minutes(1)), .enabled(if: CorpusServer.recordingAvailable, CorpusServer.missing))
    func corpus() async throws {
        let server = try #require(CorpusServer(port: 18775), "the corpus recording is missing (harness/corpus/data)")
        defer { server.stop() }
        let addresses = try await server.pageURLs()
        #expect(addresses.count == 5)
        var pages: [[String: Any]] = []
        for address in addresses {
            let ids = ["wikipedia": "wikipedia", "github": "github", "bbc": "bbc", "mozilla": "mdn", "mdn": "mdn", "react": "react"]
            let id = ids.first { address.lowercased().contains($0.key) }?.value ?? "page\(pages.count + 1)"
            let rig = try await rig(url: try #require(URL(string: address)), servers: [])
            defer { rig.stop() }
            try await waitForStableText(rig)
            var reads: [ReaderRead] = []
            for _ in 0..<3 { reads.append(try await rig.bridge.read()) }
            let read = reads[2]
            let judged = try await unrendered(read, bridge: rig.bridge)
            #expect(judged.unrendered == 0, "\(id): \(judged.unrendered) unrendered interactive lines")
            #expect(read.shapeProblems.isEmpty, "\(id): \(read.shapeProblems)")
            #expect(read.skippedSwitches.isEmpty)
            let lostNames = read.lines.filter { $0.name.isEmpty && !($0.scriptName ?? "").isEmpty }.count
            #expect(lostNames == 0, "\(id): lines that lost the script's name")
            if id == "wikipedia" {
                #expect(read.lines.filter { $0.name == "^" && $0.role == "link" }.count >= 368, "the caret back-links are named")
            }
            func median(_ path: KeyPath<ReaderReadTimings, Double>) -> Double {
                (reads.map { $0.timings[keyPath: path] }.sorted()[1] * 10).rounded() / 10
            }
            pages.append([
                "page": id, "frames": read.frames.count, "omittedFrames": read.omittedFrames,
                "stats": try encoded(read.stats),
                "interactiveWithRef": judged.interactive, "judged": judged.judged, "unrendered": judged.unrendered,
                "linesStableAcrossReads": Set(reads.map(\.lines.count)).count == 1,
                "medianMs": ["total": median(\.total), "frames": median(\.frames), "tagging": median(\.tagging),
                             "extraction": median(\.extraction), "parsing": median(\.parsing), "rendering": median(\.rendering),
                             "selectorPaths": median(\.selectorPaths), "scriptCalls": median(\.scriptCalls)],
            ])
        }
        try recordMeasurement("corpus", ["pages": pages, "policy": "suspects", "readsPerPage": 3])
    }

    // MARK: Helpers

    /// Waits until the body text reads the same three times, 250 ms apart (20 s at most).
    private func waitForStableText(_ rig: Rig) async throws {
        var previous: String?
        var unchanged = 0
        for _ in 0..<80 {
            let current = try await ReaderScript.call("document.body ? document.body.innerText : ''", in: rig.view, timeout: .seconds(10)) as? String
            unchanged = current == previous && !(current ?? "").isEmpty ? unchanged + 1 : 0
            if unchanged >= 3 { return }
            previous = current
            try await Task.sleep(for: .milliseconds(250))
        }
        Issue.record("the page text never settled")
    }

    private func encoded(_ value: some Encodable) throws -> Any {
        try JSONSerialization.jsonObject(with: try JSONEncoder().encode(value))
    }

    /// Counts and timings only, into build/reader-bridge/ (git-ignored); the curated copy is
    /// harness/results/reader-bridge/.
    private func recordMeasurement(_ name: String, _ values: [String: Any]) throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/reader-bridge", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var record = values
        record["recordedAt"] = ISO8601DateFormatter().string(from: Date())
        record["macOS"] = ProcessInfo.processInfo.operatingSystemVersionString
        let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent("\(name).json"))
    }
}
