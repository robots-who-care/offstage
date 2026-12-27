import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Targeting by role and name, or by text (ofs-vhe.12), in hidden product tabs (`WebKitEngine`, windowless views from
/// `WebViewFactory` with beep and native popup suppression) fenced to loopback, on `harness/fixtures/pages/targeting.html`
/// served on a pair of origins, so its cross-origin frames are real (and `targeting-frame.html?nest=4`, whose deepest
/// frame a read cannot reach). A role or text target is resolved against a new read
/// taken for the action, then acted on as a ref; the page records what was clicked (`state.clicked`, and each frame's
/// clicks under its window name). No test touches a `<select>`. Each test runs under the suite's `.registryIsolated` trait, since
/// its reads join by client attributes and the selector path, which a stubbing test elsewhere changes (ofs-faf.34), and ends checking
/// that no window of this process was visible and the app never became active.
@MainActor
@Suite("Targeting", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct TargetingTests {
    init() { _ = NSApplication.shared }

    // MARK: Rig

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let servers: [FixtureServer]

        /// The agent's snapshot read, as the read tool makes it.
        @discardableResult
        func read() async throws -> PageSnapshot {
            try #require(try await engine.read(tab, as: .snapshot, timeout: .seconds(20)).snapshot)
        }

        /// The ref of the first line with this role and name in `snapshot`.
        func ref(_ snapshot: PageSnapshot, _ role: String, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            try #require(snapshot.lines.first { $0.role == role && $0.name == name }?.ref, "no \(role) \"\(name)\" with a ref",
                         sourceLocation: sourceLocation)
        }

        @discardableResult
        func perform(_ action: PageAction) async throws(EngineError) -> ActionOutcome {
            try await engine.perform(action, in: tab, timeout: .seconds(15))
        }

        func resolve(_ target: ElementTarget) async throws(EngineError) -> ResolvedTarget {
            try await engine.resolveTarget(target.locator!, in: tab, timeout: .seconds(15))
        }

        /// The error `action` fails with; records an issue when it does not fail.
        func failure(of action: PageAction, sourceLocation: SourceLocation = #_sourceLocation) async -> EngineError? {
            do {
                let outcome = try await perform(action)
                Issue.record("\(action) did not fail: \(outcome)", sourceLocation: sourceLocation)
                return nil
            } catch {
                return error
            }
        }

        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        /// What the page recorded: `state.clicked`, `state.click_total`, whether every click event was trusted, the
        /// shadow root's input and the work email field.
        func state() async throws -> [String: Any] {
            let json = try await page("""
                const r = __fixture.report();
                return JSON.stringify({ clicked: r.state.clicked ?? null, total: r.state.click_total ?? 0,
                  trusted: r.events.click ? r.events.click.isTrusted : null, untrusted: r.events.click ? r.events.click.untrusted : 0,
                  shadow: r.state.shadow_clicked ?? false, shadowValue: r.state.shadow_value, workEmail: r.state.work_email,
                  frames: Object.fromEntries(Object.entries(r.frames).map(([k, v]) => [k, v['frame-click-handler'] ? v['frame-click-handler'].count : 0])) });
                """) as? String ?? "{}"
            return try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] ?? [:]
        }

        func clicked() async throws -> String? { try await state()["clicked"] as? String }

        func reset() async throws { _ = try await page("__fixture.reset(); return true") }

        func stop() {
            for server in servers { server.stop() }
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.isActive)
        }
    }

    /// targeting.html is ready once a read reaches its four script-inserted frames and their buttons.
    nonisolated static func targetingReady(_ snapshot: PageSnapshot) -> Bool {
        snapshot.frames.count == 5 && snapshot.lines.contains { $0.name == "Lima frame button" && $0.ref != nil }
    }

    private func rig(router: InputRouter = .standard, page: String, ready: (PageSnapshot) -> Bool) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let (first, second) = try await FixtureServer.startPair()
        let engine = WebKitEngine()
        engine.inputRouter = router
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(first.url(page)), timeout: .seconds(60))
        let rig = Rig(engine: engine, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), servers: [first, second])
        // The frames are script-inserted: wait until a read reaches them.
        for _ in 0..<50 {
            if ready(try await rig.read()) { return rig }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("the fixture's frames did not all load")
        return rig
    }

    private func run(router: InputRouter = .standard, page: String = "targeting.html", ready: (PageSnapshot) -> Bool = TargetingTests.targetingReady,
                     _ body: (Rig) async throws -> Void) async throws {
        try await RegistrySwap.unstubbed {
            let rig = try await rig(router: router, page: page, ready: ready)
            defer { rig.stop() }
            try await body(rig)
        }
    }

    // MARK: Tests

    @Test("{ref}, {role, name} and {text} each resolve to the right element, the click lands on it, and the outcome names the ref")
    func eachForm() async throws {
        try await run { rig in
            let snapshot = try await rig.read()
            let golf = try rig.ref(snapshot, "button", "Golf")
            let byRef = try await rig.perform(.click(.ref(golf)))
            #expect(try await rig.clicked() == "b7")
            #expect(byRef.resolvedTarget == nil, "a ref target resolves nothing")

            let byRole = try await rig.perform(.click(.role("button", name: "Bravo")))
            #expect(try await rig.clicked() == "b2")
            let bravo = try rig.ref(snapshot, "button", "Bravo")
            #expect(byRole.resolvedTarget == ResolvedTarget(locator: .role("button", name: "Bravo", exact: false),
                                                            element: TargetCandidate(ref: bravo, role: "button", name: "Bravo", frame: 0, isInView: true)))
            #expect(byRole.route == .spi && byRole.failedRoutes.isEmpty)

            let byText = try await rig.perform(.click(.text("Juliet")))
            #expect(try await rig.clicked() == "b10")
            #expect(byText.resolvedTarget?.ref == (try rig.ref(snapshot, "button", "Juliet")))
            let state = try await rig.state()
            #expect(state["total"] as? Int == 3 && state["trusted"] as? Bool == true, "\(state)")
        }
    }

    @Test("role button name Save matches two buttons: nothing is clicked, both come back with refs, and clicking one by ref next works")
    func ambiguousSave() async throws {
        try await run { rig in
            let snapshot = try await rig.read()
            let saves = snapshot.lines.filter { $0.role == "button" && $0.name == "Save" }.compactMap(\.ref)
            #expect(saves.count == 2)
            let before = try #require(rig.bridge.held).sequence
            let error = await rig.failure(of: .click(.role("button", name: "Save")))
            guard case .ambiguousTarget(let ambiguity)? = error else { Issue.record("not ambiguous: \(String(describing: error))"); return }
            #expect(ambiguity.total == 2)
            #expect(ambiguity.candidates == saves.map { TargetCandidate(ref: $0, role: "button", name: "Save", frame: 0, isInView: true) })
            #expect(ambiguity.locator == .role("button", name: "Save", exact: false))
            let description = error?.description ?? ""
            #expect(description.contains("2 elements match role button named \"Save\"") && description.contains(saves.joined(separator: ", ")),
                    "\(description)")
            #expect(try #require(rig.bridge.held).sequence == before + 1, "the read taken for the action is the held read now")
            let state = try await rig.state()
            #expect(state["clicked"] is NSNull && state["total"] as? Int == 0, "nothing was clicked: \(state)")

            let exact = await rig.failure(of: .click(.role("button", name: "Save", exact: true)))
            if case .ambiguousTarget(let again)? = exact { #expect(again.total == 2) } else { Issue.record("exact Save: \(String(describing: exact))") }

            try await rig.perform(.click(.ref(ambiguity.candidates[1].ref)))
            #expect(try await rig.clicked() == "b8")
            #expect(try await rig.state()["total"] as? Int == 1)
        }
    }

    @Test("names and text match as case-insensitive substrings by default and as the whole string, case-sensitively, with exact")
    func exactAndCase() async throws {
        try await run { rig in
            let snapshot = try await rig.read()
            let alpha = try rig.ref(snapshot, "button", "Alpha")
            let centauri = try rig.ref(snapshot, "button", "Alpha Centauri")
            do throws(EngineError) {
                _ = try await rig.resolve(.role("button", name: "alpha"))
                Issue.record("alpha resolved")
            } catch {
                guard case .ambiguousTarget(let ambiguity) = error else { Issue.record("\(error)"); return }
                #expect(ambiguity.candidates.map(\.ref) == [alpha, centauri])
            }
            #expect(try await rig.resolve(.role("button", name: "Alpha", exact: true)).ref == alpha)
            await #expect(throws: EngineError.targetNotFound(TargetNotFound(locator: .role("button", name: "alpha", exact: true), reason: .noMatch))) {
                _ = try await rig.resolve(.role("button", name: "alpha", exact: true))
            }
            try await rig.perform(.click(.role("button", name: "ALPHA   centauri")))
            #expect(try await rig.clicked() == "alphaLong")

            let card = try #require(snapshot.lines.first { $0.role == "generic" && $0.ref != nil }?.ref)
            let sentence = "The QUARTERLY figures are ready for review, with notes from the finance team attached below."
            #expect(try await rig.resolve(.text("quarterly   FIGURES")).ref == card, "whitespace collapsed, case ignored")
            #expect(try await rig.resolve(.text(sentence, exact: true)).ref == card)
            await #expect(throws: EngineError.targetNotFound(TargetNotFound(locator: .text(sentence.lowercased(), exact: true), reason: .noMatch))) {
                _ = try await rig.resolve(.text(sentence.lowercased(), exact: true))
            }
            await #expect(throws: EngineError.targetNotFound(TargetNotFound(locator: .text("QUARTERLY figures", exact: true), reason: .noMatch)),
                          "exact is the whole string, not a part") {
                _ = try await rig.resolve(.text("QUARTERLY figures", exact: true))
            }
        }
    }

    @Test("a role and name inside the open shadow root, the same-origin frame and the cross-origin frame resolve there and the click lands")
    func shadowAndFrames() async throws {
        try await run { rig in
            let snapshot = try await rig.read()
            let shadow = try await rig.perform(.click(.role("button", name: "FxShadowButton")))
            #expect(try await rig.state()["shadow"] as? Bool == true)
            #expect(shadow.resolvedTarget?.element.frame == 0)

            let sameFrame = try #require(snapshot.frames.firstIndex { $0.url?.absoluteString.hasSuffix("label=Kilo") == true })
            let crossFrame = try #require(snapshot.frames.firstIndex { $0.url?.absoluteString.hasSuffix("label=Lima") == true })
            #expect(!snapshot.frames[sameFrame].isCrossOrigin && snapshot.frames[crossFrame].isCrossOrigin)
            let kilo = try await rig.perform(.click(.role("button", name: "kilo")))
            #expect(kilo.resolvedTarget?.element.frame == sameFrame)
            #expect(kilo.resolvedTarget?.ref == (try rig.ref(snapshot, "button", "Kilo frame button")))
            let lima = try await rig.perform(.click(.text("Lima frame")))
            #expect(lima.resolvedTarget?.element.frame == crossFrame)
            for _ in 0..<20 where ((try await rig.state()["frames"] as? [String: Int])?["crossNamed"] ?? 0) == 0 {
                try await Task.sleep(for: .milliseconds(50))
            }
            let frames = try #require(try await rig.state()["frames"] as? [String: Int])
            #expect(frames["sameNamed"] == 1 && frames["crossNamed"] == 1 && (frames["same"] ?? 0) == 0 && (frames["cross"] ?? 0) == 0, "\(frames)")

            do throws(EngineError) {
                _ = try await rig.resolve(.role("button", name: "FrameButton", exact: true))
                Issue.record("FrameButton resolved")
            } catch {
                guard case .ambiguousTarget(let ambiguity) = error else { Issue.record("\(error)"); return }
                let frameIndexes = ambiguity.candidates.compactMap(\.frame)
                #expect(frameIndexes.count == 2 && frameIndexes.contains { snapshot.frames[$0].isCrossOrigin }
                        && frameIndexes.contains { !snapshot.frames[$0].isCrossOrigin },
                        "one candidate in the same-origin frame and one in the cross-origin frame: \(frameIndexes)")
            }
        }
    }

    @Test("a text line without a ref stands for the element it is inside; text inside no element with a ref fails by name, with nothing clicked")
    func textInsideAnElement() async throws {
        try await run { rig in
            let snapshot = try await rig.read()
            let cardIndex = try #require(snapshot.lines.firstIndex { $0.role == "generic" && $0.ref != nil })
            let card = try #require(snapshot.lines[cardIndex].ref)
            #expect(snapshot.lines[cardIndex + 1].role == "heading" && snapshot.lines[cardIndex + 1].ref == nil)
            #expect(snapshot.lines[cardIndex + 2].isText && snapshot.lines[cardIndex + 2].ref == nil)

            let outcome = try await rig.perform(.click(.text("quarterly figures")))
            #expect(outcome.resolvedTarget?.element == TargetCandidate(ref: card, role: "generic", name: "", frame: 0, isInView: true, match: .inside))
            #expect(try await rig.clicked() == "card")
            let both = try await rig.resolve(.text("Quarterly"))
            #expect(both.ref == card, "the heading and the paragraph are both inside the card: one candidate")

            try await rig.reset()
            await #expect(throws: EngineError.targetNotFound(TargetNotFound(locator: .text("plain words", exact: false), reason: .noRef(matches: 1)))) {
                _ = try await rig.perform(.click(.text("plain words")))
            }
            let state = try await rig.state()
            #expect(state["clicked"] is NSNull && state["trusted"] is NSNull, "no click at all, at any point: \(state)")
        }
    }

    @Test("fill by role textbox and name types into that field, in the page and in the open shadow root")
    func fillByRole() async throws {
        try await run { rig in
            let outcome = try await rig.perform(.fill(.role("textbox", name: "work email"), text: "fx-work-value", replacing: true))
            #expect(outcome.resolvedTarget?.element.name == "Work email")
            try await rig.perform(.fill(.role("textbox", name: "FxShadowInput", exact: true), text: "fx-shadow-value", replacing: true))
            let state = try await rig.state()
            #expect(state["workEmail"] as? String == "fx-work-value" && state["shadowValue"] as? String == "fx-shadow-value", "\(state)")
        }
    }

    @Test("a page change after the agent's read is seen; refs from that read stay good while their element is in the page, uid and script refs alike")
    func pageChangeSeen() async throws {
        try await run { rig in
            let agentRead = try await rig.read()
            let alpha = try rig.ref(agentRead, "button", "Alpha")
            let bravo = try rig.ref(agentRead, "button", "Bravo")
            let tab = try rig.ref(agentRead, "tab", "Oscar tab")
            #expect(tab.hasPrefix("s"), "the role=tab has a script ref")
            _ = try await rig.page("""
                document.getElementById('b2').remove();
                const mike = document.createElement('button'); mike.id = 'mike'; mike.textContent = 'Mike';
                mike.addEventListener('click', () => __fixture.set('clicked', 'mike'));
                document.getElementById('card').before(mike); return true
                """)
            let outcome = try await rig.perform(.click(.role("button", name: "Mike")))
            #expect(try await rig.clicked() == "mike")
            let mike = try #require(outcome.resolvedTarget?.ref)
            #expect(!agentRead.lines.contains { $0.ref == mike }, "the button came after the agent's read")
            #expect(try await rig.engine.checkedResolve(alpha, in: rig.tab).name == "Alpha", "a uid from the agent's read still resolves")
            #expect(try await rig.engine.checkedResolve(tab, in: rig.tab).name == "Oscar tab", "a script ref from the agent's read still resolves")
            await #expect(throws: EngineError.staleRef(bravo, reason: .notInLatestRead)) { _ = try await rig.engine.checkedResolve(bravo, in: rig.tab) }
            await #expect(throws: EngineError.targetNotFound(TargetNotFound(locator: .role("button", name: "Bravo", exact: false), reason: .noMatch))) {
                _ = try await rig.resolve(.role("button", name: "Bravo"))
            }
        }
    }

    @Test("no match, and a bad role or text, fail before anything is sent; the bad ones before any read")
    func noMatchAndInvalid() async throws {
        try await run { rig in
            let error = await rig.failure(of: .click(.role("button", name: "Zulu")))
            #expect(error == .targetNotFound(TargetNotFound(locator: .role("button", name: "Zulu", exact: false), reason: .noMatch)))
            #expect(error?.description == "no element matches role button named \"Zulu\" in a new read of the page, so nothing was sent")
            let sequence = try #require(rig.bridge.held).sequence
            for target in [ElementTarget.role("Button", name: "Save"), .role("text"), .role("button name"), .text("  \u{200B} "),
                           .role("button", name: " ")] {
                let refused = await rig.failure(of: .click(target))
                guard case .invalidRequest? = refused else { Issue.record("\(target): \(String(describing: refused))"); continue }
            }
            #expect(try #require(rig.bridge.held).sequence == sequence, "an invalid locator takes no read")
            let state = try await rig.state()
            #expect(state["clicked"] is NSNull && state["trusted"] is NSNull, "\(state)")
        }
    }

    @Test("a text target means the innermost match: the button inside a link whose name holds the button's text, not the link")
    func innermostText() async throws {
        try await run { rig in
            let snapshot = try await rig.read()
            let link = try #require(snapshot.lines.first { $0.role == "link" && $0.name.contains("winter prices") })
            let keep = try rig.ref(snapshot, "button", "Keep offer")
            #expect(link.name.contains("Keep offer"), "the link's name holds the button's text, so both lines match: \(link.name)")
            let outcome = try await rig.perform(.click(.text("keep offer")))
            #expect(try await rig.clicked() == "offerKeep")
            #expect(outcome.resolvedTarget?.ref == keep && outcome.resolvedTarget?.element.role == "button")
            try await rig.perform(.click(.text("winter prices")))
            #expect(try await rig.clicked() == "offer", "text only the link holds is the link")
            #expect(try await rig.resolve(.role("link", name: "keep offer")).ref == link.ref, "a role target keeps the link")
            let state = try await rig.state()
            #expect(state["total"] as? Int == 2 && state["trusted"] as? Bool == true, "\(state)")
        }
    }

    @Test("a read that cannot reach a frame still resolves on what it holds, and the outcome and the miss say what it left out")
    func incompleteRead() async throws {
        // The page is targeting-frame.html with a chain of four frames; the fourth, cross-origin, is past the reader's 3 levels.
        try await run(page: "targeting-frame.html?label=Top&nest=4", ready: { snapshot in
            snapshot.omittedFrames > 0 && snapshot.lines.contains { $0.name == "Level 3 frame button" && $0.ref != nil }
        }) { rig in
            let snapshot = try await rig.read()
            #expect(snapshot.omittedFrames == 1 && snapshot.frames.count == 4, "\(snapshot.omittedFrames) omitted, \(snapshot.frames.count) read")
            #expect(!snapshot.lines.contains { $0.name.contains("Level 4") }, "the left-out frame's button is not in the read")
            let gap = try #require(snapshot.incompleteRead)
            #expect(gap.omittedFrames == 1)

            let outcome = try await rig.perform(.click(.role("button", name: "Level 3 frame button", exact: true)))
            #expect(outcome.resolvedTarget?.incompleteRead == gap)
            #expect(outcome.resolvedTarget?.element.frame == 3)
            #expect(outcome.route == .spi)

            let level4 = ElementLocator.role("button", name: "Level 4 frame button", exact: true)
            let miss = await rig.failure(of: .click(.role("button", name: "Level 4 frame button", exact: true)))
            #expect(miss == .targetNotFound(TargetNotFound(locator: level4, reason: .noMatch, incompleteRead: gap)))
            #expect(miss?.description.hasSuffix("; the read was incomplete (\(gap)), so what it left out could not be matched") == true,
                    "\(String(describing: miss))")
        }
    }

    @Test("on the script route a role target is resolved the same way: the route sees the ref, and the outcome names it")
    func scriptRoute() async throws {
        try await run(router: .scriptOnly) { rig in
            let snapshot = try await rig.read()
            let outcome = try await rig.perform(.click(.role("button", name: "India")))
            #expect(outcome.route == .script)
            #expect(outcome.resolvedTarget?.ref == (try rig.ref(snapshot, "button", "India")))
            let state = try await rig.state()
            #expect(state["clicked"] as? String == "b9" && state["trusted"] as? Bool == false, "\(state)")
        }
    }

    @Test("the widget roles that never stand for their ancestor are the reader's interactive and actionable roles")
    func widgetRolesAgree() {
        #expect(ElementLocator.widgetRoles == ReaderRenderer.interactiveRoles.union(ReaderRenderer.actionableRoles))
    }
}

/// What resolving a role or text target costs on the five recorded corpus pages (ofs-vhe.12): the new read, the snapshot
/// built from it and the match, against an element in view that a role and exact name pick out alone. Opt-in
/// (`OFFSTAGE_MEASURE_TARGETING=1`): a debug test build, so the Swift phases are unoptimised; rank, do not budget. Writes
/// `build/targeting/corpus.json` and prints one `TARGETING` line per page.
@MainActor
@Suite("Targeting cost", .serialized, .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_TARGETING"] == "1"), .registryIsolated, .timeLimit(.hangBackstop))
struct TargetingMeasureTests {
    init() { _ = NSApplication.shared }

    @Test("resolving a role or text target on the five corpus pages", .runLimit(.seconds(90)),
          .enabled(if: CorpusServer.recordingAvailable, CorpusServer.missing))
    func corpus() async throws {
        try await RegistrySwap.unstubbed {
            let server = try #require(CorpusServer(port: 18777), "the corpus recording is missing (harness/corpus/data)")
            defer { server.stop() }
            let addresses = try await server.pageURLs()
            #expect(addresses.count == 5)
            var pages: [[String: Any]] = []
            for address in addresses {
                let ids = ["wikipedia": "wikipedia", "github": "github", "bbc": "bbc", "mozilla": "mdn", "mdn": "mdn", "react": "react"]
                let id = ids.first { address.lowercased().contains($0.key) }?.value ?? "page\(pages.count + 1)"
                AppKitPatches.suppressAlertBeeps()
                let engine = WebKitEngine()
                let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
                let tab = try await engine.openTab(in: session)
                let view = try engine.webView(of: tab)
                view.configuration.userContentController.add(try await ReaderPage.fence())
                _ = try await engine.navigate(tab, to: .url(try #require(URL(string: address))), timeout: .seconds(60))
                try await waitForStableText(view)
                let snapshot = try #require(try await engine.read(tab, as: .snapshot, timeout: .seconds(20)).snapshot)
                let bridge = try engine.readerBridge(for: tab)
                let pick = snapshot.lines.first { line in
                    guard let _ = line.ref, !line.name.isEmpty, ElementLocator.widgetRoles.contains(line.role), snapshot.isInView(line) else { return false }
                    return (try? snapshot.matches(for: .role(line.role, name: line.name, exact: true)).candidates.count) == 1
                }
                let line = try #require(pick, "\(id): no element in view that a role and exact name pick out alone")
                let locator = ElementLocator.role(line.role, name: line.name, exact: true)
                _ = try await engine.resolveTarget(locator, in: tab, timeout: .seconds(20))
                var walls: [Double] = []
                var reads: [Double] = []
                for _ in 0..<5 {
                    let start = ContinuousClock.now
                    let resolved = try await engine.resolveTarget(locator, in: tab, timeout: .seconds(20))
                    walls.append(milliseconds(since: start))
                    reads.append(try #require(bridge.held).timings.total)
                    #expect(resolved.ref == line.ref, "\(id): the same element each time")
                }
                let held = try #require(bridge.held)
                var converts: [Double] = []
                var matches: [Double] = []
                var broad: [Double] = []
                var broadCount = 0
                for _ in 0..<5 {
                    var start = ContinuousClock.now
                    let rebuilt = PageSnapshot(held, viewport: view.bounds.size)
                    converts.append(milliseconds(since: start))
                    start = ContinuousClock.now
                    _ = try rebuilt.resolve(locator)
                    matches.append(milliseconds(since: start))
                    start = ContinuousClock.now
                    broadCount = try rebuilt.matches(for: .text("the", exact: false)).candidates.count
                    broad.append(milliseconds(since: start))
                }
                let record: [String: Any] = [
                    "page": id, "lines": held.lines.count, "refs": held.refIndex.count, "target": "role \(line.role), exact name",
                    "omittedFrames": held.omittedFrames, "frames": held.frames.count, "degraded": held.degraded,
                    "resolveMs": ["median": median(walls), "max": walls.max() ?? 0, "runs": walls.map(rounded)],
                    "readMs": ["median": median(reads), "max": reads.max() ?? 0],
                    "snapshotMs": median(converts), "matchMs": median(matches),
                    "broadTextThe": ["candidates": broadCount, "matchMs": median(broad)],
                ]
                print("TARGETING page=\(id) lines=\(held.lines.count) frames=\(held.frames.count) omittedFrames=\(held.omittedFrames) resolveMedianMs=\(median(walls)) resolveMaxMs=\(rounded(walls.max() ?? 0)) "
                      + "readMedianMs=\(median(reads)) snapshotMs=\(median(converts)) matchMs=\(median(matches)) broadThe=\(broadCount)/\(median(broad))ms")
                pages.append(record)
                try await engine.unload(session, depth: .releasePages)
                #expect(ReaderPage.noWindowVisible)
            }
            let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("build/targeting", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: ["pages": pages, "build": "debug test build", "runsPerPage": 5,
                                                                   "recordedAt": ISO8601DateFormatter().string(from: Date())],
                                                  options: [.prettyPrinted, .sortedKeys])
            try data.write(to: directory.appendingPathComponent("corpus.json"))
            #expect(!NSApp.isActive)
        }
    }

    private func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now - start
        return Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private func median(_ values: [Double]) -> Double { rounded(values.sorted()[values.count / 2]) }

    private func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    /// Waits until the body text reads the same three times, 250 ms apart (20 s at most).
    private func waitForStableText(_ view: WKWebView) async throws {
        var previous: String?
        var unchanged = 0
        for _ in 0..<80 {
            let current = try await ReaderScript.call("document.body ? document.body.innerText : ''", in: view, timeout: .seconds(10)) as? String
            unchanged = current == previous && !(current ?? "").isEmpty ? unchanged + 1 : 0
            if unchanged >= 3 { return }
            previous = current
            try await Task.sleep(for: .milliseconds(250))
        }
        Issue.record("the page text never settled")
    }
}
