import AppKit
import Foundation
import OffstageEngine
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The agent world and the reader script in every frame (ofs-vhe.2), in hidden product web views. The frame fixture
/// (`harness/fixtures/pages/reader-frames.html`) is served on two loopback origins; `ReaderPage` fences everything
/// else off, and the popup tests go through the engine's own popup path. Each test ends by checking that no window of
/// this process became visible.
@MainActor
@Suite("Reader world and frames", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ReaderFramesTests {
    init() { _ = NSApplication.shared }

    /// The window names of the fixture's frames; the main frame's is empty.
    static let fixtureFrames: Set<String> = [
        "", "same", "cross", "cross-inner", "blank", "blank-src", "srcdoc", "sandboxed", "data-url", "javascript-url",
        "object", "rewrite", "shadow", "dyn-src", "dyn-blank", "dyn-written",
    ]

    /// Generous bounds, so the fixture's 15 subframes and two levels all fit.
    static let maximumSubframes = 32

    // MARK: The world

    @Test("the agent world makes JS handles, reads closed shadow roots, has autofill scripting and no legacy builtin overrides",
          .runLimit(.minutes(1)))
    func agentWorld() async throws {
        FixtureServer.inlinePages.withLock {
            $0["reader-world.html"] = """
                <!doctype html><title>world</title>
                <form name="querySelector"></form><form name="someForm"></form>
                <div id="host"></div><input id="field"><details id="more"><summary>more</summary>inside</details>
                <script>
                  window.__closedRoot = document.getElementById('host').attachShadow({ mode: 'closed' });
                  window.__closedRoot.innerHTML = '<b>closed</b>';
                </script>
                """
        }
        let server = try await FixtureServer.start()
        defer { server.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(server.url("reader-world.html")))

        let probe = """
            return {
              handles: !!(window.webkit && typeof window.webkit.createJSHandle === 'function'),
              closedRoot: (document.getElementById('host').shadowRoot || {}).mode || null,
              inputRoot: (document.getElementById('field').shadowRoot || {}).mode || null,
              detailsRoot: (document.getElementById('more').shadowRoot || {}).mode || null,
              autofill: 'autofilled' in HTMLInputElement.prototype,
              querySelector: typeof document.querySelector,
              namedForm: typeof document.someForm,
              reader: typeof globalThis.offstageReader,
            };
            """
        let agent = try #require(try await page.webView.callAsyncJavaScript(probe, in: nil, contentWorld: WebViewFactory.agentWorld) as? [String: Any])
        // The world the agent had before ofs-vhe.2: plain and named.
        let plain = try #require(try await page.webView.callAsyncJavaScript(probe, in: nil, contentWorld: .world(name: "offstage-plain-probe")) as? [String: Any])
        let pageWorld = try #require(try await page.pageScript(probe) as? [String: Any])
        print("READER-WORLD agent=\(agent) plain=\(plain) page=\(pageWorld) defaultLegacyOverrides=\(WKContentWorld.Configuration().legacyBuiltinOverridesEnabled)")

        #expect(agent["handles"] as? Bool == true)
        #expect(agent["closedRoot"] as? String == "closed")
        #expect(agent["inputRoot"] as? String == "user-agent", "user-agent roots are exposed too; the reader skips them")
        #expect(agent["autofill"] as? Bool == true)
        #expect(agent["querySelector"] as? String == "function", "a <form name=querySelector> does not shadow the method here")
        #expect(agent["namedForm"] as? String == "object", "named access that shadows no builtin still works")
        #expect(agent["reader"] as? String == "object", "the factory's user script installed the reader")
        #expect(pageWorld["reader"] as? String == "undefined")
        #expect(pageWorld["closedRoot"] is NSNull)
        #expect(pageWorld["querySelector"] as? String == "object", "the page world keeps the legacy override")
        #expect(plain["querySelector"] as? String == "object", "the old plain world was clobbered too")
        #expect(plain["reader"] as? String == "undefined")

        // The element marker's finder now reaches an element inside a closed shadow root.
        _ = try await page.pageScript("window.__closedRoot.querySelector('b').setAttribute('\(ElementMarker.attribute)', 'closed-mark'); return true")
        let found = try await ElementMarker.run("return element ? element.textContent : null", marker: "closed-mark", in: page.webView)
        #expect(found as? String == "closed")
        await ElementMarker.removeMarker("closed-mark", in: page.webView)
        #expect(try await page.pageScript("return window.__closedRoot.querySelector('[\(ElementMarker.attribute)]') === null") as? Bool == true)

        let scripts = page.webView.configuration.userContentController.userScripts.filter { $0.source == ReaderScript.source }
        #expect(scripts.count == 1)
        #expect(scripts.first?.injectionTime == .atDocumentStart)
        #expect(scripts.first?.isForMainFrameOnly == false)
        try recordMeasurement("agent-world", ["agentWorld": agent, "plainNamedWorld": plain, "pageWorld": pageWorld])
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: Every frame, every navigation

    /// One frame's state after a step: which route supplied the reader, and what each world sees.
    struct FrameState {
        let name: String
        let key: String
        let url: String
        let origin: String
        let crossOrigin: Bool
        let present: Bool
        let version: Int?
        let pageType: String?
        let text: String

        func supply(restoredFromCache: Bool) -> String {
            present ? (restoredFromCache ? "kept" : "injected") : "lazy"
        }
    }

    /// Enumerates the frames (the first call into any frame since the step began, so `readerWasPresent` tells
    /// injection from the lazy path), then asks each frame's private and page worlds what they see.
    private func frameStates(in webView: WKWebView, world: WKContentWorld = WebViewFactory.agentWorld) async throws -> [FrameState] {
        let reader = ReaderFrames(webView: webView, world: world)
        let list = try await reader.enumerate(maximumSubframes: Self.maximumSubframes, timeout: .seconds(30))
        #expect(list.isComplete, "\(list.omitted) frames left out")
        var states: [FrameState] = []
        for frame in list.frames {
            let reply = try await reader.call("""
                ({ name: window.name, version: offstageReader.version,
                   text: (document.body ? document.body.innerText : '').trim().slice(0, 60) })
                """, in: frame) as? [String: Any]
            let pageType = try? await webView.callAsyncJavaScript("return typeof offstageReader", in: frame.info, contentWorld: .page) as? String
            states.append(FrameState(name: reply?["name"] as? String ?? "?", key: frame.key, url: frame.url?.absoluteString ?? "",
                                     origin: frame.origin, crossOrigin: frame.isCrossOrigin, present: frame.readerWasPresent,
                                     version: (reply?["version"] as? NSNumber)?.intValue, pageType: pageType,
                                     text: reply?["text"] as? String ?? ""))
        }
        return states
    }

    /// Checks that every fixture frame answers in the private world and is undefined in the page world.
    private func expectEveryFrameAnswers(_ states: [FrameState], expected: Set<String> = Self.fixtureFrames, step: String) {
        #expect(Set(states.map(\.name)) == expected, "\(step): frames \(states.map(\.name).sorted())")
        #expect(Set(states.map(\.key)).count == states.count, "\(step): every frame has its own key")
        for state in states {
            #expect(state.version == ReaderScript.version, "\(step) \(state.name): version \(String(describing: state.version))")
            #expect(state.pageType == "undefined", "\(step) \(state.name): page world sees \(String(describing: state.pageType))")
        }
    }

    private func row(_ step: String, _ states: [FrameState], restoredFromCache: Bool) -> [String: Any] {
        var frames: [String: Any] = [:]
        for state in states {
            frames[state.name.isEmpty ? "main" : state.name] = [
                "supply": state.supply(restoredFromCache: restoredFromCache), "url": state.url, "origin": state.origin,
                "crossOrigin": state.crossOrigin, "text": state.text,
            ]
        }
        return ["step": step, "restoredFromCache": restoredFromCache, "frames": frames]
    }

    @Test("every frame kind gets the reader after a load, a navigation, back and forward, by injection or lazy reinstall",
          .runLimit(.minutes(1)))
    func everyFrameEveryNavigation() async throws {
        let (first, second) = try await FixtureServer.startPair()
        defer { first.stop(); second.stop() }
        let page = try await ReaderPage.make()
        var rows: [[String: Any]] = []
        var stamps: [String: String] = [:]

        /// Runs one step: waits for the fixture, reads the main page's stamp, then checks every frame.
        func step(_ name: String, document: String) async throws -> (states: [FrameState], restored: Bool) {
            #expect(try await page.waitForTitle("ready"), "\(name): the fixture never became ready")
            let stamp = try await page.pageScript("return window.__stamp") as? String ?? ""
            let restored = stamps[document] == stamp
            stamps[document] = stamp
            let states = try await frameStates(in: page.webView)
            expectEveryFrameAnswers(states, step: name)
            rows.append(row(name, states, restoredFromCache: restored))
            return (states, restored)
        }

        let one = first.url("reader-frames.html?step=1")
        let two = first.url("reader-frames.html?step=2")
        #expect(try await page.load(one))
        let loaded = try await step("load", document: "one")

        // document.open/write on frames the reader is already in: the document and its window stay (HTML's current
        // document.open), so the reader stays too.
        let rewriteFrames = """
            for (const name of ['rewrite', 'dyn-written']) {
              const doc = document.querySelector('iframe[name="' + name + '"]').contentDocument;
              doc.open(); doc.write('<!doctype html><p>rewritten again: ' + name + '</p>'); doc.close();
            }
            return true;
            """
        _ = try await page.pageScript(rewriteFrames)
        // Every frame has the reader by now, so only the two rewritten frames tell anything here.
        let rewritten = try await frameStates(in: page.webView)
        expectEveryFrameAnswers(rewritten, step: "rewrite after read")
        var afterRewrite: [String: Any] = [:]
        for name in ["rewrite", "dyn-written"] {
            let before = loaded.states.first { $0.name == name }
            let after = rewritten.first { $0.name == name }
            afterRewrite[name] = ["present": after?.present ?? false, "sameDocumentId": before?.key == after?.key]
            #expect(after?.present == true, "\(name): document.open kept the reader")
        }
        rows.append(["step": "rewrite after read", "frames": afterRewrite])
        // Once more with no read before the page is left: document.open() erases the reader's pageshow listener and
        // no documentId read re-arms it, so only the reader's document observer can. The back step below checks that
        // these frames still get new document ids on the restore.
        _ = try await page.pageScript(rewriteFrames)

        #expect(try await page.load(two))
        _ = try await step("navigate", document: "two")
        #expect(try await page.goBack())
        #expect(page.webView.url == one)
        let back = try await step("back", document: "one")
        #expect(try await page.goForward())
        #expect(page.webView.url == two)
        let forward = try await step("forward", document: "two")
        #expect(back.restored, "back restored the first document from the back-forward cache")
        // A restore starts a new document id in every frame (the reader's pageshow listener), so keys from before the
        // navigation are stale everywhere, in the two frames rewritten after the last read too.
        for state in back.states {
            let before = loaded.states.first { $0.name == state.name }
            #expect(before != nil && before?.key != state.key, "back \(state.name): the frame kept its document id")
        }
        let pageshows = try await page.pageScript("return window.__pageshows") as? [Bool]
        print("READER-FRAMES back restored=\(back.restored) forward restored=\(forward.restored) pageshows=\(pageshows ?? [])")

        rows.append(["step": "pageshows of the second document", "persisted": pageshows ?? []])

        // What an enumeration of the 16 frames costs with the reader present, and when it installs in every frame.
        let injectedStart = ContinuousClock.now
        _ = try await ReaderFrames(webView: page.webView).enumerate(maximumSubframes: Self.maximumSubframes)
        let injectedTime = ContinuousClock.now - injectedStart
        let lazyStart = ContinuousClock.now
        _ = try await ReaderFrames(webView: page.webView, world: ReaderPage.openRootsWorld).enumerate(maximumSubframes: Self.maximumSubframes)
        let lazyTime = ContinuousClock.now - lazyStart
        rows.append(["step": "enumeration time, 16 frames", "presentMilliseconds": injectedTime.milliseconds,
                     "installingMilliseconds": lazyTime.milliseconds])
        // Control: in a fresh world no user script covers, the lazy path supplies every frame it can reach. That world
        // cannot read closed shadow roots, so the frame inside one is not found.
        let control = try await frameStates(in: page.webView, world: WKContentWorld(configuration: {
            let configuration = WKContentWorld.Configuration()
            configuration.jsHandleCreationEnabled = true
            return configuration
        }()))
        var withoutShadow = Self.fixtureFrames
        withoutShadow.remove("shadow")
        expectEveryFrameAnswers(control, expected: withoutShadow, step: "control world")
        #expect(control.allSatisfy { !$0.present }, "control world: \(control.filter(\.present).map(\.name))")
        rows.append(row("control: a world without the user script", control, restoredFromCache: false))
        for row in rows { print("READER-FRAMES \(row)") }
        try recordMeasurement("frames", ["steps": rows, "refusedNavigations": page.refusedNavigations])
        #expect(page.refusedNavigations == 0)
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: Bounds

    @Test("the frame and depth bounds count below the main frame, and the frames they leave out are counted",
          .runLimit(.minutes(1)))
    func boundsCountLeftOutFrames() async throws {
        let (first, second) = try await FixtureServer.startPair()
        defer { first.stop(); second.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(first.url("reader-frames.html")))
        #expect(try await page.waitForTitle("ready"))
        let reader = ReaderFrames(webView: page.webView)

        let full = try await reader.enumerate(maximumSubframes: Self.maximumSubframes)
        #expect(full.frames.count == Self.fixtureFrames.count && full.omitted == 0, "\(full.frames.count) listed, \(full.omitted) left out")
        let direct = full.frames.filter { $0.path.count == 1 }
        let nested = full.frames.filter { $0.path.count == 2 }
        #expect(!nested.isEmpty && full.frames.allSatisfy { $0.path.count <= 2 }, "the fixture nests one level below the main frame's frames")

        // The defaults fit the fixture's 15 subframes and two levels.
        let defaults = try await reader.enumerate()
        #expect(defaults.frames.count == full.frames.count && defaults.isComplete)

        // One level: the main frame and its own frames; the frames inside those are left out and counted.
        let shallow = try await reader.enumerate(maximumSubframes: Self.maximumSubframes, maximumDepth: 1)
        #expect(shallow.frames.count == 1 + direct.count)
        #expect(shallow.omitted == nested.count)

        // Three subframes: the main frame plus the first three of its frames. The rest of its frames are left out, and
        // so are the frames inside the three listed ones.
        let capped = try await reader.enumerate(maximumSubframes: 3)
        #expect(capped.frames.count == 4 && capped.frames[0].isMainFrame)
        let listed = Set(capped.frames.dropFirst().map(\.path))
        #expect(listed == Set(direct.prefix(3).map(\.path)))
        let nestedUnderListed = nested.filter { listed.contains([$0.path[0]]) }.count
        #expect(capped.omitted == direct.count - 3 + nestedUnderListed, "\(capped.omitted) left out")
        #expect(!capped.isComplete)
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: The lazy path

    @Test("a stale version is replaced per frame, and a call into a frame that changed documents fails as stale",
          .runLimit(.minutes(2)))
    func staleVersionAndDocument() async throws {
        let (first, second) = try await FixtureServer.startPair()
        defer { first.stop(); second.stop() }
        let page = try await ReaderPage.make()
        #expect(try await page.load(first.url("reader-frames.html")))
        #expect(try await page.waitForTitle("ready"))
        let reader = ReaderFrames(webView: page.webView)
        let frames = try await reader.enumerate(maximumSubframes: Self.maximumSubframes).frames
        #expect(frames.count == Self.fixtureFrames.count)

        // An older version in three frames: main, the cross-origin frame and the srcdoc frame.
        var names: [String: ReaderFrame] = [:]
        for frame in frames {
            names[try await reader.call("window.name", in: frame) as? String ?? "?"] = frame
        }
        let staled = ["", "cross", "srcdoc"]
        for name in staled {
            let frame = try #require(names[name], "frame \(name)")
            _ = try await page.webView.callAsyncJavaScript("""
                Object.defineProperty(globalThis, 'offstageReader',
                  { value: Object.freeze({ version: 1, documentId: 'old' }), configurable: true, enumerable: false, writable: false });
                return true;
                """, in: frame.info, contentWorld: WebViewFactory.agentWorld)
        }
        let again = try await reader.enumerate(maximumSubframes: Self.maximumSubframes).frames
        for frame in again {
            let name = try await reader.call("window.name", in: frame) as? String ?? "?"
            #expect(frame.readerWasPresent == !staled.contains(name), "\(name): present \(frame.readerWasPresent)")
            #expect(try await reader.call("offstageReader.version", in: frame) as? Int == ReaderScript.version)
            #expect(frame.key != "old")
        }

        // The same-origin frame navigates: its enumerated key no longer matches, and a call says so.
        let same = try #require(again.first { $0.path == names["same"]?.path })
        _ = try await page.pageScript("document.querySelector('iframe[name=\"same\"]').src = 'reader-frames-child.html?kind=moved'; return true")
        var stale: EngineError?
        for _ in 0..<100 {
            do {
                _ = try await reader.call("offstageReader.version", in: same)
            } catch {
                stale = error
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let error = try #require(stale, "the moved frame kept answering under its old key")
        #expect(ReaderFrames.isStaleDocument(error), "\(error)")
        let moved = try await reader.enumerate(maximumSubframes: Self.maximumSubframes).frames
        let movedSame = try #require(moved.first { $0.path == same.path })
        #expect(movedSame.key != same.key)
        #expect(movedSame.url?.query == "kind=moved")
        #expect(try await reader.call("offstageReader.version", in: movedSame) as? Int == ReaderScript.version)

        // The join's frame key is the enumerated key: the main frame's candidates (its button and frames) and the
        // cross-origin frame's (the frame inside it).
        let join = ReaderJoin(webView: page.webView)
        for frame in [moved[0], try #require(moved.first { $0.path == names["cross"]?.path })] {
            let attributes = try await join.tagCandidates(in: frame, token: "frames-test")
            #expect(!attributes.isEmpty)
            #expect(attributes.allSatisfy { ReaderJoin.tag(from: $0.value)?.frameKey == frame.key })
            #expect(try await join.release(frame: frame.info, token: "frames-test"))
        }
        #expect(ReaderPage.noWindowVisible)
    }

    // MARK: Popups

    private func firstPopup(in events: AsyncStream<EngineEvent>, openedBy opener: TabID) async -> TabID? {
        for await event in events {
            if case .tabOpened(let popup, let by) = event, by == opener { return popup }
        }
        return nil
    }

    private func waitForTitle(_ title: String, of webView: WKWebView, timeout: Duration = .seconds(20)) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline, webView.title != title { try await Task.sleep(for: .milliseconds(50)) }
        return webView.title == title
    }

    @Test("a popup tab from the product's popup path gets the reader in every frame and stays hidden", .runLimit(.minutes(2)))
    func popupFromTrustedClick() async throws {
        let (first, second) = try await FixtureServer.startPair()
        defer { first.stop(); second.stop() }
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let events = try await engine.events(for: session)
        _ = try await engine.navigate(tab, to: .url(first.url("reader-frames.html")), timeout: .seconds(15))
        #expect(try await waitForTitle("ready", of: engine.webView(of: tab)))

        // A trusted click on the page's button: its handler calls window.open (a user gesture, ofs-deg).
        _ = try await engine.perform(.click(.point(x: 50, y: 30)), in: tab, timeout: .seconds(10))
        let popup = try #require(await firstPopup(in: events, openedBy: tab))
        let popupView = try engine.webView(of: popup)
        #expect(popupView.configuration.userContentController.userScripts.filter { $0.source == ReaderScript.source }.count == 1)
        #expect(popupView.configuration.userContentController !== (try engine.webView(of: tab)).configuration.userContentController)
        #expect(try await waitForTitle("ready", of: popupView))
        #expect(popupView.url?.query == "step=popup")

        let states = try await frameStates(in: popupView)
        var expected = Self.fixtureFrames
        expected.remove("")
        expected.insert("reader-popup")
        expectEveryFrameAnswers(states, expected: expected, step: "popup")
        let record = row("popup (trusted click)", states, restoredFromCache: false)
        print("READER-FRAMES \(record)")
        try recordMeasurement("frames-popup", record)

        #expect(popupView.window == nil)
        #expect(try engine.webView(of: tab).window == nil)
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
    }

    @Test("an about:blank popup the opener writes into gets the reader, by injection or lazy reinstall", .runLimit(.minutes(2)))
    func blankPopupWrittenByOpener() async throws {
        let (first, second) = try await FixtureServer.startPair()
        defer { first.stop(); second.stop() }
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let events = try await engine.events(for: session)
        _ = try await engine.navigate(tab, to: .url(first.url("reader-frames.html")), timeout: .seconds(15))
        #expect(try await waitForTitle("ready", of: engine.webView(of: tab)))

        // evaluate carries a user gesture, as the popup tab tests rely on.
        _ = try await engine.evaluate("""
            const w = window.open('', 'reader-blank-popup');
            w.document.open();
            w.document.write('<!doctype html><title>written</title><p>written popup</p>'
              + '<iframe name="inner-srcdoc" srcdoc="<p>inner</p>"></iframe>'
              + '<iframe name="inner-src" src="/reader-frames-child.html?kind=inner-src" onload="document.title = \\'ready\\'"></iframe>');
            w.document.close();
            return null;
            """, arguments: [:], in: tab, timeout: .seconds(10))
        let popup = try #require(await firstPopup(in: events, openedBy: tab))
        let popupView = try engine.webView(of: popup)
        #expect(try await waitForTitle("ready", of: popupView))

        let states = try await frameStates(in: popupView)
        expectEveryFrameAnswers(states, expected: ["reader-blank-popup", "inner-srcdoc", "inner-src"], step: "blank popup")
        let record = row("popup (about:blank, written by the opener)", states, restoredFromCache: false)
        print("READER-FRAMES \(record)")
        try recordMeasurement("frames-blank-popup", record)

        #expect(popupView.window == nil)
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
    }

    // MARK: Records

    private func recordMeasurement(_ name: String, _ values: [String: Any]) throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/reader-script", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var record = values
        record["recordedAt"] = ISO8601DateFormatter().string(from: Date())
        record["macOS"] = ProcessInfo.processInfo.operatingSystemVersionString
        let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent("\(name).json"))
    }
}

private extension Duration {
    var milliseconds: Double { Double(components.seconds) * 1000 + Double(components.attoseconds) / 1e15 }
}
