import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The DOM reader fallback (ofs-xqd.23) against hidden product tabs, fenced to loopback: with WebKit's text extraction
/// missing from the capability record (the registry stubbed in-process, as `OFFSTAGE_SPI_DISABLE` would) or answering
/// JSON the model cannot read, `read(.snapshot)` is Offstage's own DOM reader, marked as such, with script refs that
/// resolve and take clicks; with the extraction present nothing changes. Each page test ends checking that no window of
/// this process was visible and the app never became active. No `<select>` is clicked.
@MainActor
@Suite("DOM reader fallback", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct DOMReaderTests {
    init() { _ = NSApplication.shared }

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let servers: [FixtureServer]

        func snapshot() async throws -> OffstageEngine.PageContent {
            try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
        }

        /// A function body in the page's own world of `frame` (nil: main).
        func pageScript(_ body: String, frame: WKFrameInfo? = nil) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: frame, contentWorld: .page)
        }

        /// Records every click in the page's world of `frame`: `window.__fx`, each `{id, fx, trusted}`. Links are kept
        /// from navigating.
        func recordClicks(frame: WKFrameInfo? = nil) async throws {
            _ = try await pageScript("""
                window.__fx = [];
                window.addEventListener('click', event => {
                  const target = event.composedPath()[0];
                  const el = target && target.nodeType === 1 ? target : target && target.parentElement;
                  window.__fx.push({ id: el ? el.id : '', fx: el && el.dataset ? (el.dataset.fx || '') : '', trusted: event.isTrusted });
                  if (el && el.closest && el.closest('a[href]')) event.preventDefault();
                }, true);
                return true
                """, frame: frame)
        }

        func clicks(frame: WKFrameInfo? = nil) async throws -> [[String: Any]] {
            try await pageScript("return window.__fx || []", frame: frame) as? [[String: Any]] ?? []
        }

        func stop() {
            for server in servers { server.stop() }
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.isActive)
        }
    }

    private func rig(_ page: String, pair: Bool = false, directory: URL = FixtureServer.pagesDirectory,
                     features: SPIFeatures = .processWide) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let servers: [FixtureServer]
        if pair {
            let (first, second) = try await FixtureServer.startPair(serving: directory)
            servers = [first, second]
        } else {
            servers = [try await FixtureServer.start(serving: directory)]
        }
        let engine = WebKitEngine(spiFeatures: features)
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(servers[0].url(page)), timeout: .seconds(60))
        return Rig(engine: engine, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), servers: servers)
    }

    private func line(_ snapshot: PageSnapshot, _ role: String, _ name: String) throws -> PageSnapshot.Line {
        try #require(snapshot.lines.first { $0.role == role && $0.name == name }, "no \(role) \"\(name)\" in the snapshot")
    }

    /// The extraction's call alone (the one `WKWebView` method of `read.text-extraction`), as `OFFSTAGE_SPI_DISABLE`
    /// naming that selector disables it: the setting and the interaction SPI stay.
    private static var extractionCall: [String] {
        SPIFeature.textExtraction.requiredSymbols.filter { $0.hasPrefix("-[WKWebView ") }
    }

    // MARK: The extraction missing

    @Test("with only the extraction call stubbed, read snapshot is the DOM reader's: marked, lines with script refs that resolve, and clicks land by the SPI route",
          .runLimit(.minutes(1)))
    func extractionCallMissing() async throws {
        // Stubbed in this test's own engine alone, after its page loaded.
        let features = RegistrySwap.ownFeatures()
        let rig = try await rig("snapshot.html", features: features)
        defer { rig.stop() }
        #expect(Self.extractionCall.count == 1)
        RegistrySwap.stub(entries: Self.extractionCall, in: features)
        #expect(!features.isUsable(.textExtraction) && features.isUsable(.interactionClick))

        let content = try await rig.snapshot()
        let snapshot = try #require(content.snapshot)
        #expect(snapshot.reader == .domReader(.extractionUnavailable))
        let held = try #require(rig.bridge.held)
        #expect(held.source == .domReader(.extractionUnavailable))
        #expect(content.body == held.text)
        #expect(snapshot.lines.compactMap(\.ref) == held.lines.compactMap(\.ref))
        let refs = snapshot.lines.compactMap(\.ref)
        #expect(refs.count >= 9 && refs.allSatisfy { ReaderBridge.scriptRefDocument($0) != nil }, "every ref is a script ref: \(refs)")

        // The lines the extraction gives this fixture, as the DOM reader gives them.
        let heading = try line(snapshot, "heading", "Snapshot fixture")
        #expect(heading.ref == nil && heading.states == ["level=1"])
        #expect(snapshot.lines.contains { $0.isText && $0.inline == "Plain text that has no ref." })
        let home = try line(snapshot, "link", "Home")
        #expect(home.url == "/nav-target.html" && home.ref != nil && snapshot.isInView(home))
        #expect(try line(snapshot, "checkbox", "Agree").states == ["checked"])
        #expect(try line(snapshot, "textbox", "Email").ref != nil)
        let caret = try line(snapshot, "link", "Caret")
        #expect(caret.url == "#far" && caret.nameSource == .dom(step: "content"), "CSS generated content names it: \(caret.nameSource)")
        #expect(try line(snapshot, "tab", "First tab").states == ["selected"])
        let inside = try line(snapshot, "button", "Inside frame")
        #expect(inside.frame == 1 && snapshot.isInView(inside), "the frame's button nests under its iframe, in the main viewport")
        let iframe = try #require(snapshot.lines.first { $0.role == "iframe" })
        #expect(inside.depth == iframe.depth + 1)
        #expect(snapshot.isInView(try line(snapshot, "button", "Partly clipped")))
        #expect(!snapshot.lines.contains { $0.name == "Clipped away" || $0.inline.contains("Clipped away") }, "clipped away entirely: left out")
        let far = try line(snapshot, "button", "Far below")
        #expect(try #require(far.box).y > 2_000 && !snapshot.isInView(far))

        // Every ref resolves with the bridge's stale checks.
        for ref in refs { _ = try await rig.engine.checkedResolve(ref, in: rig.tab) }

        // Clicks land, trusted, by the SPI route: the setting and _performInteraction stay with only the extraction missing.
        try await rig.recordClicks()
        let save = try #require(try line(snapshot, "button", "Save").ref)
        let outcome = try await rig.engine.perform(.click(.ref(save)), in: rig.tab, timeout: .seconds(10))
        #expect(outcome.route == .spi && outcome.failedRoutes.isEmpty, "\(String(describing: outcome.route)) \(outcome.failedRoutes)")
        let saved = try await rig.clicks()
        #expect(saved.count == 1 && saved.first?["id"] as? String == "save" && saved.first?["trusted"] as? Bool == true, "\(saved)")

        let frame = try #require(held.frames.first { !$0.isMainFrame })
        try await rig.recordClicks(frame: frame.info)
        _ = try await rig.engine.perform(.click(.ref(try #require(inside.ref))), in: rig.tab, timeout: .seconds(10))
        let framed = try await rig.clicks(frame: frame.info)
        #expect(framed.count == 1 && framed.first?["id"] as? String == "inside" && framed.first?["trusted"] as? Bool == true, "\(framed)")
        #expect(try await rig.clicks().count == 1, "nothing more reached the main frame")

        // A new read replaces the held one; a ref of a removed element is stale, as for any read.
        _ = try await rig.pageScript("document.getElementById('save').remove(); return true")
        let again = try #require(try await rig.snapshot().snapshot)
        #expect(again.reader == .domReader(.extractionUnavailable) && !again.lines.contains { $0.ref == save })
        await #expect(throws: EngineError.staleRef(save, reason: .notInLatestRead)) { _ = try await rig.engine.checkedResolve(save, in: rig.tab) }
    }

    @Test("with the whole extraction feature stubbed, its setting too, the DOM reader reads the ARIA fixture, and clicks go by the script route",
          .runLimit(.minutes(1)))
    func extractionFeatureMissing() async throws {
        // Stubbed in this test's own engine alone, after its page loaded.
        let features = RegistrySwap.ownFeatures()
        let rig = try await rig("aria.html", pair: true, directory: FixtureServer.readerFixtureDirectory, features: features)
        defer { rig.stop() }
        RegistrySwap.stub(disabling: .textExtraction, in: features)
        #expect(!features.isUsable(.textExtraction) && !features.isUsable(.interactionClick))

        let snapshot = try #require(try await rig.snapshot().snapshot)
        #expect(snapshot.reader == .domReader(.extractionUnavailable))
        let read = try #require(rig.bridge.held)
        #expect(read.frames.count == 3 && read.omittedFrames == 0, "the main frame, the same-origin and the cross-origin frame")

        // Each line with a ref, to the element's data-fx and its expected role and name.
        var expected: [Int: (fx: String, kind: String, role: String, name: String)] = [:]
        for frame in read.frames {
            let mine = read.lines.indices.filter { read.lines[$0].scriptRef != nil && read.lines[$0].frameKey == frame.key }
            guard !mine.isEmpty else { continue }
            let reply = try await ReaderScript.call("""
                refs.map(ref => { const el = offstageReader.element({ ref });
                  return el && el.dataset && el.dataset.fx ? [el.dataset.fx, el.dataset.kind || '', el.dataset.expect || ''] : null; })
                """, arguments: ["refs": mine.map { read.lines[$0].scriptRef! }], in: rig.view, frame: frame.info, documentId: frame.key,
                timeout: .seconds(10)) as? [Any] ?? []
            for (slot, index) in mine.enumerated() {
                guard slot < reply.count, let entry = reply[slot] as? [String], entry.count == 3 else { continue }
                let parts = entry[2].split(separator: "|", maxSplits: 1).map(String.init)
                expected[index] = (entry[0], entry[1], parts.first ?? "", parts.count > 1 ? parts[1] : "")
            }
        }
        let all = try await rig.pageScript("""
            return Array.from(document.querySelectorAll('[data-fx]')).map(el => [el.dataset.fx, el.dataset.kind || '', el.dataset.expect || ''])
            """) as? [[String]] ?? []
        let actionable: Set<String> = ["widget", "native", "name", "opacity"]
        let wanted = all.filter { actionable.contains($0[1]) }
        let found = Set(expected.values.map(\.fx))
        let wantedFx = Set(wanted.map { $0[0] })
        let missing = wanted.map { $0[0] }.filter { !found.contains($0) }
        let hits = expected.filter { wantedFx.contains($0.value.fx) }
        let roleMatches = hits.filter { read.lines[$0.key].role == $0.value.role }.count
        let nameMatches = hits.filter { read.lines[$0.key].name == $0.value.name }.count
        print("dom-reader aria: \(hits.count) of \(wanted.count) widgets with a ref; roles \(roleMatches), names \(nameMatches); missing \(missing)")
        for (index, entry) in expected.sorted(by: { $0.key < $1.key }) where read.lines[index].role != entry.role || read.lines[index].name != entry.name {
            print("dom-reader aria: \(entry.fx) [\(entry.kind)] expected \(entry.role) \"\(entry.name)\", read \(read.lines[index].role) \"\(read.lines[index].name)\"")
        }
        #expect(missing.isEmpty, "widgets with no ref in the DOM reader's read: \(missing)")
        #expect(Double(roleMatches) >= 0.95 * Double(wanted.count), "roles: \(roleMatches) of \(wanted.count)")
        let unrendered = all.filter { $0[1] == "unrendered" }.map { $0[0] }
        #expect(!unrendered.contains { found.contains($0) }, "an unrendered element got a line")
        #expect(!read.lines.contains { ["Hidden option", "FAQ", "Clipped link"].contains($0.name) })
        #expect(read.lines.contains { $0.frameKey == read.frames[1].key && $0.ref != nil }, "the same-origin frame's lines carry refs")
        #expect(read.lines.contains { $0.frameKey == read.frames[2].key && $0.ref != nil }, "the cross-origin frame's lines carry refs")

        // A click by the script route lands on the widget: untrusted, as that route says.
        try await rig.recordClicks()
        let target = try #require(expected.first { $0.value.fx == "role-button" }?.key)
        let outcome = try await rig.engine.perform(.click(.ref(try #require(read.lines[target].ref))), in: rig.tab, timeout: .seconds(10))
        #expect(outcome.route == .script, "\(String(describing: outcome.route))")
        let clicks = try await rig.clicks()
        #expect(clicks.count == 1 && clicks.first?["fx"] as? String == "role-button" && clicks.first?["trusted"] as? Bool == false, "\(clicks)")
    }

    // MARK: The extraction answering in a changed form

    @Test("a reply whose JSON lacks the keys the model reads goes to the DOM reader too, marked as unreadable; a version alone does not")
    func unreadableReply() async throws {
        let rig = try await rig("snapshot.html")
        defer { rig.bridge.extractionTextHook = nil; rig.stop() }
        RegistrySwap.expectUnstubbed()
        for (key, renamed) in [("type", "kind"), ("rect", "box"), ("children", "nodes"), ("uid", "nodeId")] {
            rig.bridge.extractionTextHook = { $0.replacingOccurrences(of: "\"\(key)\":", with: "\"\(renamed)\":") }
            let snapshot = try #require(try await rig.snapshot().snapshot)
            #expect(snapshot.reader == .domReader(.extractionUnreadable), "\(key) renamed: \(snapshot.reader)")
            guard case .domReader(.extractionUnreadable(let problem))? = rig.bridge.held?.source else {
                Issue.record("\(key) renamed: \(String(describing: rig.bridge.held?.source))")
                continue
            }
            #expect(rig.bridge.held?.shapeProblems == [problem])
            #expect(try line(snapshot, "button", "Save").ref.map { ReaderBridge.scriptRefDocument($0) != nil } == true)
        }
        rig.bridge.extractionTextHook = { _ in "not json" }
        #expect(try #require(try await rig.snapshot().snapshot).reader == .domReader(.extractionUnreadable))

        rig.bridge.extractionTextHook = { $0.replacingOccurrences(of: "\"version\":2", with: "\"version\":3") }
        let versioned = try #require(try await rig.snapshot().snapshot)
        #expect(versioned.reader == .extraction, "a new version with the same keys stays the extraction's")
        #expect(rig.bridge.held?.shapeProblems.contains { $0.hasPrefix(ExtractionDocument.versionProblemPrefix) } == true)
    }

    @Test("the model's readability checks, on hand-made JSON: what sends a read to the DOM reader")
    func unreadableProblems() throws {
        func problems(_ json: String) throws -> [String] {
            try #require(ExtractionDocument.parse(json)).unreadableProblems(appliedSwitches: [.tagNames: true, .urls: true])
        }
        let good = #"{"type":"root","version":2,"children":[{"type":"link","nodeName":"a","uid":"5","rect":{"x":0,"y":0,"width":9,"height":9},"url":"https://a.test/","ofsj":"k|0","children":[{"type":"text","content":"A"}]}]}"#
        #expect(try problems(good).isEmpty)
        #expect(try problems(#"{"type":"root","version":3,"children":[]}"#).isEmpty, "a version alone is not unreadable")
        #expect(try problems(#"{"type":"root","version":2,"children":[]}"#).isEmpty, "an empty page is readable")
        #expect(try problems(#"{"kind":"root","version":2,"children":[]}"#).first == "the root's type is '', not 'root'")
        #expect(try problems(#"{"type":"root","version":2}"#) == ["the root has no children list"])
        #expect(try problems(good.replacingOccurrences(of: "\"type\":", with: "\"kind\":")).contains("none of 2 nodes has a type"), "the link and its text")
        #expect(try problems(good.replacingOccurrences(of: "\"uid\":", with: "\"id\":"))
            == ["none of 1 tagged links, buttons and form controls has a uid"])
        #expect(try problems(good.replacingOccurrences(of: "\"rect\":", with: "\"box\":")) == ["1 of 1 uid nodes have no rect"])
        #expect(try problems(good.replacingOccurrences(of: "\"url\":", with: "\"href\":")) == ["no link has a url"])
        #expect(ExtractionDocument.parse("[1]") == nil && ExtractionDocument.parse("not json") == nil)

        // A few odd nodes are recorded on the extraction's read, not sent to the DOM reader; most of them are a changed format.
        func page(_ links: [(uid: String, rect: Bool)]) -> String {
            let nodes = links.enumerated().map { index, link in
                let rect = link.rect ? #","rect":{"x":0,"y":0,"width":9,"height":9}"# : ""
                return #"{"type":"link","nodeName":"a","uid":"\#(link.uid)"\#(rect),"url":"https://a.test/","ofsj":"k|\#(index)","children":[]}"#
            }
            return #"{"type":"root","version":2,"children":["# + nodes.joined(separator: ",") + "]}"
        }
        func shape(_ json: String) throws -> [String] {
            try #require(ExtractionDocument.parse(json)).shapeProblems(appliedSwitches: [.tagNames: true, .urls: true])
        }
        let oneWithoutRect = page([("5", true), ("6", false), ("7", true)])
        #expect(try problems(oneWithoutRect).isEmpty, "one uid node with no rect of three stays the extraction's read")
        #expect(try shape(oneWithoutRect) == ["1 of 3 uid nodes have no rect"], "and is recorded")
        #expect(try problems(page([("5", true), ("6", false)])).isEmpty, "half is not more than half")
        #expect(try problems(page([("5", false), ("6", false), ("7", true)])) == ["2 of 3 uid nodes have no rect"])
        let oneBadUID = page([("5", true), ("x6", true), ("7", true)])
        #expect(try problems(oneBadUID).isEmpty, "one bad uid of three stays the extraction's read")
        #expect(try shape(oneBadUID) == ["1 of 3 uids are not digits and underscores"], "and is recorded")
        #expect(try problems(page([("x5", true), ("x6", true), ("7", true)])) == ["2 of 3 uids are not digits and underscores"])
    }

    // MARK: The extraction present

    @Test("with the extraction present, the read is the extraction's and unmarked")
    func extractionPresent() async throws {
        let rig = try await rig("snapshot.html")
        defer { rig.stop() }
        RegistrySwap.expectUnstubbed()
        let snapshot = try #require(try await rig.snapshot().snapshot)
        #expect(snapshot.reader == .extraction)
        #expect(rig.bridge.held?.source == .extraction)
        #expect(snapshot.lines.contains { $0.ref.map { ExtractionUID($0) != nil } == true }, "WebKit uids, not the DOM reader's script refs")
        #expect(!snapshot.lines.contains { if case .dom = $0.nameSource { true } else { false } })
    }

    @Test("the DOM reader's version and Swift's agree")
    func version() {
        #expect(DOMReaderSource.text.contains("const VERSION = \(DOMReaderScript.version);"))
    }
}
