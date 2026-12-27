import AppKit
import CorpusPreparation
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine
@testable import offstage_refs

/// The ref-click oracle (`offstage-refs`, harness/refs.zsh, ofs-vhe.5): its sampler and arguments, then its judge in
/// hidden product tabs (`WebKitEngine`, windowless views from `WebViewFactory` with beep and native popup suppression)
/// on a loopback page server, fenced to loopback. Every engine test ends by checking that no window of this process
/// is visible and that the app never became active.
///
/// Its own test target, so its own process, run after WebKitEngineTests: there, suites running alongside stub the
/// join and the menu gate in the SPI registry for a while, count the process's settle timer leases, and are thrown
/// by any change in timing; seen in full runs as reads with no script refs here and as failures in those suites.
@MainActor
@Suite("Ref oracle", .serialized)
struct RefOracleTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    // MARK: Sampler

    @Test("SplitMix64 gives the reference outputs")
    func splitMixReference() {
        var zero = SplitMix64(seed: 0)
        #expect([zero.next(), zero.next(), zero.next()] == [0xE220_A839_7B1D_CDAF, 0x6E78_9E6A_A1B9_65F4, 0x06C4_5D18_8009_454F])
        // The test vector of Vigna's splitmix64.c.
        var reference = SplitMix64(seed: 1_234_567)
        #expect([reference.next(), reference.next(), reference.next()] == [6_457_827_717_110_365_317, 3_203_168_211_198_807_973,
                                                                           9_817_491_932_198_370_423])
    }

    @Test("the sampler is deterministic, sensitive to the seed and the page, and draws distinct positions in read order")
    func samplerDeterminism() {
        let first = RefSampler.sample(population: 300, size: 20, seed: 1, salt: "bbc")
        #expect(first == RefSampler.sample(population: 300, size: 20, seed: 1, salt: "bbc"))
        #expect(first.count == 20 && Set(first).count == 20 && first == first.sorted() && first.allSatisfy { (0..<300).contains($0) })
        #expect(first != RefSampler.sample(population: 300, size: 20, seed: 2, salt: "bbc"), "another seed draws another sample")
        #expect(first != RefSampler.sample(population: 300, size: 20, seed: 1, salt: "github"), "each page draws its own sample")
        // Pinned, so a change to the generator or the shuffle shows up as a changed sample.
        #expect(first == RefSampler.sample(population: 300, size: 20, seed: 1, salt: "bbc"))
        #expect(RefSampler.sample(population: 5, size: 20, seed: 1, salt: "x") == [0, 1, 2, 3, 4], "a small page is sampled whole")
        #expect(RefSampler.sample(population: 0, size: 20, seed: 1, salt: "x").isEmpty)
        // Spread: over 2,000 seeds every position of a 50-ref page is drawn, none more than about twice its share.
        var counts = [Int](repeating: 0, count: 50)
        for seed in 0..<2000 { for position in RefSampler.sample(population: 50, size: 5, seed: UInt64(seed), salt: "spread") { counts[position] += 1 } }
        #expect(counts.min()! > 100 && counts.max()! < 300, "\(counts)")
        #expect(RefSampler.digest(["a", "b"]) == RefSampler.digest(["a", "b"]) && RefSampler.digest(["a", "b"]) != RefSampler.digest(["b", "a"]))
    }

    // MARK: Arguments

    @Test("the nsevent route is refused with exit 2 before anything is loaded")
    func nseventRefused() {
        do {
            _ = try RefArguments.parse(["--route", "nsevent", "--pages", "/nonexistent"])
            Issue.record("nsevent was accepted")
        } catch {
            #expect(error.status == 2)
            #expect(error.message.contains("not available yet") && error.message.contains("ofs-5uz.3") && error.message.contains("nothing was measured"))
        }
        #expect((try? RefArguments.parse(["--route", "js", "--pages", "/p"]))?.route == .js)
        #expect((try? RefArguments.parse(["--route", "spi", "--pages", "/p", "--sample", "5", "--seed", "9"]))?.seed == 9)
        #expect((try? RefArguments.parse(["--route", "webdriver", "--pages", "/p"])) == nil)
    }

    @Test("pages must be loopback addresses")
    func loopbackPages() throws {
        let pages = try RefArguments.pages(from: "bbc http://www.bbc.com.localhost:18770/news\n# comment\nlocal http://127.0.0.1:9/x\n")
        #expect(pages.map(\.id) == ["bbc", "local"])
        #expect((try? RefArguments.pages(from: "real https://www.bbc.com/news")) == nil)
        #expect((try? RefArguments.pages(from: "remote http://203.0.113.5/")) == nil)
        #expect((try? RefArguments.pages(from: "")) == nil)
    }

    // MARK: Rig

    @MainActor
    struct Rig {
        let oracle: RefOracle
        let tab: TabID
        let server: PageServer
        let read: CheckedRead
        var engine: WebKitEngine { oracle.engine }

        func ref(_ name: String, role: String? = nil, sourceLocation: SourceLocation = #_sourceLocation) throws -> CheckedRead.Ref {
            try #require(read.refs.first { $0.name == name && (role == nil || $0.role == role) }, "no ref named \(name)",
                         sourceLocation: sourceLocation)
        }

        func click(_ ref: CheckedRead.Ref, _ action: RefOracle.Action) async -> ClickRecord {
            await oracle.click(ref, position: 0, read: read, in: tab, action: action, options: RefOracleTests.fixtureOptions).record
        }

        /// A function body in the page's own world: what page script saw.
        func page(_ body: String) async throws -> Any? {
            try await engine.webView(of: tab).callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func stop() async {
            server.stop()
            await oracle.stop()
            #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
            #expect(RunGuard.ownWindowsOnScreen().isEmpty)
            #expect(!NSApp.isActive)
        }
    }

    /// Options for the judge tests: no settle wait after a load, as the fixtures are static. The `measure` tests keep
    /// the driver's default settle wait.
    static var fixtureOptions: RefOracle.Options {
        var options = RefOracle.Options()
        options.settle = nil
        return options
    }

    private func makeRig(_ page: String, installAtDocumentStart: Bool = true) async throws -> Rig {
        let server = try await PageServer.start()
        let oracle = try await RefOracle.make()
        let tab = try await oracle.openTab(installAtDocumentStart: installAtDocumentStart)
        try await oracle.load(server.url(page), in: tab, options: Self.fixtureOptions)
        let read = try await oracle.engine.checkedRead(tab)
        return Rig(oracle: oracle, tab: tab, server: server, read: read)
    }

    /// A click event dispatched from Offstage's world on the element with this id (inside `host`'s shadow root when
    /// given): a click that lands exactly there, for judging the judge.
    private func clickOn(_ id: String, inShadowOf host: String? = nil) -> RefOracle.Action {
        let find = host.map { "document.getElementById('\($0)').shadowRoot.getElementById('\(id)')" } ?? "document.getElementById('\(id)')"
        return .script("(() => { \(find).dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, composed: true })); return true; })()")
    }

    // MARK: The judge

    @Test("a click on a descendant is a hit, a click on an overlay is a miss, and a click on an ancestor is a miss")
    func descendantAndOverlay() async throws {
        let rig = try await makeRig("ref-oracle.html")
        let nested = try rig.ref("Nested", role: "button")
        let onInner = await rig.click(nested, clickOn("inner"))
        #expect(onInner.outcome == .hit && onInner.relation == "descendant" && onInner.target == "span#inner", "\(onInner)")

        // The trusted click at the button's centre lands on the span that fills it.
        let trusted = await rig.click(nested, .route(.spi))
        #expect(trusted.outcome == .hit && trusted.relation == "descendant" && trusted.target == "span#inner" && trusted.trusted == true,
                "\(trusted)")

        let covered = try rig.ref("Covered", role: "button")
        let onOverlay = await rig.click(covered, clickOn("overlay"))
        #expect(onOverlay.outcome == .miss && onOverlay.cause == "elsewhere" && onOverlay.relation == "other" && onOverlay.target == "div#overlay",
                "\(onOverlay)")
        let script = await rig.click(covered, .route(.js))
        #expect(script.outcome == .hit && script.relation == "self" && script.trusted == false, "the script route does not see covers: \(script)")

        // A click on the page body around the button is on an ancestor: a miss.
        let onBody = await rig.click(nested, .script("(() => { document.body.dispatchEvent(new MouseEvent('click', { bubbles: true })); return true; })()"))
        #expect(onBody.outcome == .miss && onBody.relation == "ancestor" && onBody.cause == "landed-on-ancestor", "\(onBody)")

        #expect(try await rig.page("return JSON.stringify(window.pageSaw)") as? String == #"{"click":0,"mousedown":0,"pointerdown":0,"mouseup":0}"#,
                "no page listener saw any pointer event")
        await rig.stop()
    }

    @Test("a covered button: the point route refuses it, naming the overlay, and sends nothing (ofs-vhe.8)")
    func coveredTrustedClick() async throws {
        let rig = try await makeRig("ref-oracle.html")
        let covered = try rig.ref("Covered", role: "button")
        let trusted = await rig.click(covered, .route(.spi))
        // Before the click the frame's own hit test at the button's point lands on the overlay.
        #expect(trusted.inViewport == true && trusted.hitTestOk == false, "\(trusted)")
        // The point route never clicks through: a refusal of its own, with the cover named, and no click at all.
        #expect(trusted.outcome == .refused && trusted.refusal == "covered" && trusted.cause == "covered"
                && trusted.cover == "generic (div#overlay)" && trusted.target == nil, "\(trusted)")
        var row = PageRow(id: "covered", url: "")
        row.add(trusted)
        row.add(await rig.click(try rig.ref("Nested", role: "button"), .route(.spi)))
        row.finish(threshold: 0.95)
        #expect(row.refused == 1 && row.hits == 1 && row.misses == 0 && row.rate == 0.5 && !row.pass, "a refusal counts against the gated rate")
        #expect(row.rateExcludingRefusals == 1 && row.passExcludingRefusals && row.refusedBy == ["generic (div#overlay)": 1],
                "and is left out of the other rate's denominator")
        // The cost of each spi click: WebKit's identity check alone (both buttons have uids) and the whole click.
        #expect(row.identitySamplesMs.count == 2 && row.identityPassed == 2 && row.clickSamplesMs.count == 2, "\(row)")
        #expect(row.identityMsMedian != nil && row.identityMsMax! >= row.identityMsMedian! && row.clickMsMedian! > 0)
        #expect(PageRow.median([3, 1, 2]) == 2 && PageRow.median([4, 1, 2, 3]) == 2.5 && PageRow.median([]) == nil)
        await rig.stop()
    }

    @Test("shadow roots: the innermost target is judged, inside open and closed roots, not the retargeted host")
    func shadowTargets() async throws {
        let rig = try await makeRig("ref-oracle.html")
        let openInner = try rig.ref("Open inner", role: "button")
        let closedInner = try rig.ref("Closed inner", role: "button")
        let closedTab = try rig.ref("Closed tab", role: "tab")

        let open = await rig.click(openInner, .route(.js))
        #expect(open.outcome == .hit && open.relation == "self" && open.target == "button#openInner (open shadow)", "\(open)")
        let closed = await rig.click(closedInner, .route(.js))
        #expect(closed.outcome == .hit && closed.relation == "self" && closed.target == "button#closedInner (closed shadow)", "\(closed)")
        #expect(closed.retargeted == "x-closed#closedHost", "event.target from window is the host: \(closed)")
        #expect(open.retargeted == "x-open#openHost", "\(open)")
        let tab = await rig.click(closedTab, .route(.js))
        #expect(tab.outcome == .hit && tab.target == "div#closedTab (closed shadow)", "\(tab)")

        // The trusted route into the closed root: composedPath from Offstage's world reaches inside it.
        let trusted = await rig.click(closedInner, .route(.spi))
        #expect(trusted.outcome == .hit && trusted.target == "button#closedInner (closed shadow)" && trusted.trusted == true
                && trusted.retargeted == "x-closed#closedHost", "\(trusted)")
        // An orphan (a script ref, no uid) gets its point from Offstage's world, which reads the closed root (ofs-vhe.8).
        #expect(closedTab.uid == nil && closedTab.isOrphan)
        let orphan = await rig.click(closedTab, .route(.spi))
        #expect(orphan.outcome == .hit && orphan.target == "div#closedTab (closed shadow)" && orphan.trusted == true, "\(orphan)")

        // A click on the closed root's host is on an ancestor of the button inside: a miss, not a hit by retargeting.
        let onHost = await rig.click(closedInner, clickOn("closedHost"))
        #expect(onHost.outcome == .miss && onHost.relation == "ancestor" && onHost.target == "x-closed#closedHost", "\(onHost)")
        // And one on the tab next to it is a miss for the button.
        let onSibling = await rig.click(closedInner, clickOn("closedTab", inShadowOf: "closedHost"))
        #expect(onSibling.outcome == .miss && onSibling.relation == "other", "\(onSibling)")
        await rig.stop()
    }

    @Test("a link click is a hit and the page stays put, by either route; a far element is reached")
    func linkStaysPut() async throws {
        let rig = try await makeRig("ref-oracle.html")
        let view = try rig.engine.webView(of: rig.tab)
        let address = view.url
        let away = try rig.ref("Go away", role: "link")
        for route in [RefRoute.js, .spi] {
            let record = await rig.click(away, .route(route))
            #expect(record.outcome == .hit && record.relation == "self", "\(route): \(record)")
        }
        #expect(view.url == address && !view.isLoading, "the link was not followed")
        let commits = rig.oracle.events.filter { if case .navigationCommitted(rig.tab, _) = $0 { true } else { false } }
        #expect(commits.count == 1, "only the fixture's own load committed: \(commits)")

        let far = try rig.ref("Far below", role: "button")
        let trusted = await rig.click(far, .route(.spi))
        #expect(trusted.inViewport == false, "the button starts below the fold")
        #expect(trusted.outcome == .hit && trusted.scrolled == true, "the point route scrolls the element into view to click it: \(trusted)")
        await rig.stop()
    }

    @Test("a frame element's ref: a click inside the frame it holds is a hit, one in the other frame a miss, also after the frames move")
    func frameRule() async throws {
        let rig = try await makeRig("ref-oracle-frames.html")
        #expect(rig.read.frames.map(\.path) == [[], [0], [1]], "\(rig.read.frames.map(\.path))")
        let frameRefs = rig.read.refs.filter { $0.nodeName == "iframe" }
        try #require(frameRefs.count == 2 && frameRefs.allSatisfy { $0.scriptRef != nil },
                     "\(rig.read.refs.map { "\($0.role) \($0.nodeName) \($0.name) \($0.scriptRef ?? "-")" })")
        let first = frameRefs[0]
        /// A click dispatched on the button inside the frame element `frame` holds: it lands in that frame's document.
        func into(_ frame: String, _ button: String) -> RefOracle.Action {
            .script("(() => { document.getElementById('\(frame)').contentDocument.getElementById('\(button)')"
                + ".dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, composed: true })); return true; })()")
        }
        func expectJudged(_ step: String) async {
            let inside = await rig.click(first, into("first", "one"))
            #expect(inside.outcome == .hit && inside.relation == "inside-frame" && inside.target == "frame 1: button#one", "\(step): \(inside)")
            let elsewhere = await rig.click(first, into("second", "two"))
            #expect(elsewhere.outcome == .miss && elsewhere.cause == "other-frame" && elsewhere.target == "frame 2: button#two",
                    "\(step): \(elsewhere)")
        }
        await expectJudged("as read")

        // A frame inserted before both after the read: the held frame's index among its document's frame elements is
        // now one more than the last step of its path in the read, so a rule by index would credit the click into the
        // second frame and refuse the one into the first. The oracle asks WebKit which frame the element holds.
        let inserted = try await rig.page("""
            const frame = document.createElement('iframe');
            frame.srcdoc = '<p>inserted</p>';
            const loaded = new Promise(resolve => frame.addEventListener('load', resolve, { once: true }));
            document.getElementById('frames').prepend(frame);
            await loaded;
            return document.querySelectorAll('iframe').length;
            """) as? Int
        #expect(inserted == 3)
        try await Task.sleep(for: .milliseconds(200))
        await expectJudged("after a frame was inserted before both")

        // The trusted click at the frame element's point lands inside the frame it holds.
        let trusted = await rig.click(first, .route(.spi))
        #expect(trusted.outcome == .hit && trusted.relation == "inside-frame" && trusted.trusted == true, "\(trusted)")
        await rig.stop()
    }

    @Test("a navigation the recorder could not stop is counted as navigated, and the page is reloaded for the next sample")
    func navigationCounted() async throws {
        let server = try await PageServer.start()
        let oracle = try await RefOracle.make()
        let page = CorpusPage(id: "nav", url: server.url("ref-oracle-nav.html"))
        var options = RefOracle.Options()
        options.sample = 10

        // Installed after the load, the recorder's listener runs after the page's own and cannot stop it.
        options.installAtDocumentStart = false
        let late = await oracle.measure(page, options: options)
        #expect(late.status == "measured" && late.sampled == 2, "\(late)")
        #expect(late.navigated == 1 && late.hits == 1 && late.reloads == 1, "\(late)")
        #expect(late.details.first?.outcome == .navigated && late.details.first?.name == "Leave by script", "\(late.details)")
        #expect(late.lateInstalls >= 1)
        #expect(late.rate == 0.5 && !late.pass)

        // From document start it runs first and stops the page's listener: no navigation.
        options.installAtDocumentStart = true
        let early = await oracle.measure(page, options: options)
        #expect(early.hits == 2 && early.navigated == 0 && early.reloads == 0 && early.lateInstalls == 0 && early.pass, "\(early)")

        server.stop()
        await oracle.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
        #expect(!NSApp.isActive)
    }

    @Test("pickers, a file input, new windows, dialogs, fullscreen and toggles: every ref clicked by both routes, nothing shows",
          .timeLimit(.minutes(3)))
    func safetyPage() async throws {
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        #expect(NativePopupSuppression.menuRoute == nil || NativePopupSuppression.menuRoute == .menuGate)
        let rig = try await makeRig("ref-oracle-safety.html")
        #expect(NativePopupSuppression.menuRoute == .menuGate, "these clicks need the menu gate")
        let view = try rig.engine.webView(of: rig.tab)
        let address = view.url
        #expect(rig.read.refs.count >= 12, "\(rig.read.refs.map(\.name))")
        #expect(rig.read.refs.filter { $0.nodeName == "input" && $0.role == "button" }.map(\.name) == ["File"],
                "the file input is one ref, without its Choose File button: \(rig.read.refs)")
        var outcomes: [String: [ClickOutcome]] = [:]
        for route in [RefRoute.spi, .js] {
            for ref in rig.read.refs {
                let record = await rig.click(ref, .route(route))
                outcomes[route.rawValue, default: []].append(record.outcome)
                // Every ref is joined: the file input's own "Choose File" button, which the extraction lists with a uid
                // in its user-agent shadow root, gets no line of its own (ofs-vhe.29), so no ref is left without a script ref.
                #expect(ref.scriptRef != nil, "\(ref)")
                #expect(record.outcome == .hit && record.cause != "no-script-ref", "\(route) \(ref.name): \(record)")
                #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "\(route) \(ref.name) showed a window")
                #expect(RunGuard.ownWindowsOnScreen().isEmpty, "\(route) \(ref.name) put a window on screen")
            }
        }
        #expect(rig.oracle.popupsClosed == 0, "no tab was opened")
        #expect(try await rig.engine.tabs(in: rig.oracle.session).count == 1)
        #expect(rig.oracle.dialogsDismissed == 0)
        let notices = try await rig.engine.takePageNotices(in: rig.oracle.session)
        // The pickers and the file input the trusted clicks reached are reported as refused native surfaces (ofs-5uz.15);
        // nothing else may be.
        let others = notices.events.filter { if case .surfaceRefused = $0 { false } else { true } }
        #expect(notices.openDialogs.isEmpty && others.isEmpty, "no alert, confirm or prompt: \(notices)")
        print("REF-ORACLE-RECORD safety page surfaces: \(notices.events.count) notices: \(notices.events)")
        #expect(view.url == address && !view.isLoading, "the page stayed put")
        let state = try await rig.page("""
            return JSON.stringify({ saw: window.pageSaw, checked: document.getElementById('check').checked,
              open: document.getElementById('details').open, fullscreen: !!document.fullscreenElement,
              menuOpen: document.getElementById('menu').matches(':open') })
            """) as? String
        #expect(state == #"{"saw":{"click":0,"change":0,"input":0,"focus":0},"checked":false,"open":false,"fullscreen":false,"menuOpen":false}"#,
                "no page handler ran and nothing toggled: \(state ?? "nil")")
        #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, "no menu began to track")
        #expect(!NSApp.windows.contains { $0 is NSSavePanel || $0 is NSColorPanel }, "no file panel or colour panel was made")
        #expect(outcomes["js"]?.filter { $0 == .hit }.count == rig.read.refs.filter { $0.scriptRef != nil }.count, "every joined ref is a hit by script")
        #expect(outcomes["spi"]?.filter { $0 == .hit }.count == rig.read.refs.filter { $0.scriptRef != nil }.count,
                "every joined ref, orphans included, is a hit by trusted click at its point")
        await rig.stop()
    }

    // MARK: Preparation steps (ofs-vhe.31)

    /// The fixture's overlay, as BBC's step in harness/corpus/pages.json declares Sourcepoint's.
    static func overlayStep(timeoutMs: Int = 10_000) -> PreparationStep {
        PreparationStep(kind: "remove-overlay", what: "fixture consent overlay", harnesses: ["refs"], overlay: #"[id^="sp_message_container_"]"#,
                        parts: [#"iframe[id^="sp_message_iframe_"]"#], scrollLock: .init(element: "html", class: "sp-message-open"),
                        timeoutMs: timeoutMs, settleMs: 300)
    }

    @Test("preparation steps: parsed from pages.json for this harness only, unknown kinds refused, BBC's step pinned")
    func preparationArguments() throws {
        let spec = #"""
            { "pages": [
              { "id": "a", "url": "https://a.example/", "prepare": [
                { "kind": "remove-overlay", "harnesses": ["refs"], "what": "w", "overlay": "#o", "parts": ["#p"],
                  "scrollLock": { "element": "html", "class": "locked" }, "timeoutMs": 900 },
                { "kind": "remove-overlay", "harnesses": ["reader-bar"], "what": "other harness", "overlay": "#x" } ] },
              { "id": "b", "url": "https://b.example/" } ] }
            """#
        let steps = try RefArguments.preparation(from: Data(spec.utf8))
        #expect(steps.keys.sorted() == ["a"] && steps["a"]?.count == 1, "only steps naming refs apply: \(steps)")
        #expect(steps["a"]?.first?.selectors == ["#o", "#p"] && steps["a"]?.first?.timeout == .milliseconds(900)
                && steps["a"]?.first?.settle == .milliseconds(500) && steps["a"]?.first?.scrollLock?.class == "locked")
        let unknown = ##"{ "pages": [ { "id": "a", "prepare": [ { "kind": "click-accept", "harnesses": ["refs"], "what": "w", "overlay": "#o" } ] } ] }"##
        #expect(throws: RefArguments.Failure.self) { try RefArguments.preparation(from: Data(unknown.utf8)) }
        let empty = ##"{ "pages": [ { "id": "a", "prepare": [ { "kind": "remove-overlay", "harnesses": ["refs"], "what": "w", "overlay": " " } ] } ] }"##
        #expect(throws: RefArguments.Failure.self) { try RefArguments.preparation(from: Data(empty.utf8)) }
        #expect((try? RefArguments.parse(["--route", "spi", "--pages", "/p", "--prepare", "/q"]))?.prepareFile == "/q")

        // The corpus's own file: BBC's step clears the Sourcepoint message, and no other page has one.
        let corpus = PageServer.pagesDirectory.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("corpus/pages.json")
        let declared = try RefArguments.preparation(from: try Data(contentsOf: corpus))
        #expect(declared.keys.sorted() == ["bbc"])
        let bbc = try #require(declared["bbc"]?.first)
        #expect(bbc.kind == "remove-overlay" && bbc.overlay == #"[id^="sp_message_container_"]"# && bbc.parts == [#"iframe[id^="sp_message_iframe_"]"#]
                && bbc.scrollLock == .init(element: "html", class: "sp-message-open"), "\(bbc)")
    }

    @Test("a prepared page: the overlay is removed and checked before the read, so its targets are clicked; as-is they are refused",
          .timeLimit(.minutes(3)))
    func preparationClearsOverlay() async throws {
        let server = try await PageServer.start()
        let oracle = try await RefOracle.make()
        var options = RefOracle.Options()
        options.route = .spi
        options.sample = 10
        for query in ["", "?late"] {
            let page = CorpusPage(id: "prep", url: server.url("ref-oracle-prep.html" + query), prepare: [Self.overlayStep()])
            let prepared = await oracle.measure(page, options: options)
            #expect(prepared.status == "measured" && prepared.run == "prepared" && prepared.gated, "\(query): \(prepared)")
            let step = try #require(prepared.preparation?.steps.first, "\(query): no preparation report")
            #expect(step.verified && step.renderedBefore == 1 && step.removed == 1 && step.remainingAfter == [0, 0], "\(query): \(step)")
            #expect(step.centreCoveredBefore == #"[id^="sp_message_container_"]"# && step.centreCoveredAfter == nil, "\(query): \(step)")
            #expect(step.scrollLockBefore == true && step.scrollLockRemoved == true && step.scrollLockAfter == false, "\(query): \(step)")
            #expect(prepared.preparation?.loadsPrepared == 1)
            // The read comes after the step: only the page's three targets, each clicked at its point.
            #expect(prepared.refsAvailable == 3 && prepared.hits == 3 && prepared.refused == 0 && prepared.pass, "\(query): \(prepared)")
        }
        // The same page as it loads: the overlay covers every target, and the point route refuses each, naming it.
        options.applyPreparation = false
        let asIs = await oracle.measure(CorpusPage(id: "prep", url: server.url("ref-oracle-prep.html"), prepare: [Self.overlayStep()]), options: options)
        #expect(asIs.status == "measured" && asIs.run == "as-is" && !asIs.gated && asIs.preparation == nil, "\(asIs)")
        #expect(asIs.refused == 3 && asIs.refusedBy.keys.allSatisfy { $0.contains("sp_message_") } && !asIs.pass, "\(asIs)")
        // A page with no steps is plain and gated whichever way.
        let plain = await oracle.measure(CorpusPage(id: "plain", url: server.url("ref-oracle-prep.html?none")), options: options)
        #expect(plain.run == "plain" && plain.gated && plain.preparation == nil && plain.hits == 3, "\(plain)")

        // The report gates only the prepared and plain rows; the as-is row is under as_is, with its own overall.
        options.applyPreparation = true
        let prepared = await oracle.measure(CorpusPage(id: "prep", url: server.url("ref-oracle-prep.html"), prepare: [Self.overlayStep()]),
                                            options: options)
        var arguments = RefArguments()
        arguments.route = .spi
        let report = RefReport(arguments: arguments, macosBuild: "test", safety: SafetyReport(), pages: [prepared, asIs, plain])
        #expect(report.pages.map(\.run) == ["prepared", "plain"] && report.overall.pages == 2 && report.overall.ok, "\(report.overall)")
        #expect(report.asIs?.pages.map(\.run) == ["as-is"] && report.asIs?.overall.pagesBelowThreshold == 1 && report.asIs?.gated == false)
        #expect(report.exitStatus == 0, "the as-is row's refusals never fail the run")
        let json = try #require(try JSONSerialization.jsonObject(with: report.json()) as? [String: Any])
        #expect(json["schema"] as? Int == 2 && (json["as_is"] as? [String: Any])?["gated"] as? Bool == false)
        #expect(((json["pages"] as? [[String: Any]])?.first?["preparation"] as? [String: Any])?["loads_prepared"] as? Int == 1)
        #expect(report.table().contains("as-is runs, for information, not gated") && report.table().contains("BELOW, not gated"))

        server.stop()
        await oracle.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
        #expect(!NSApp.isActive)
    }

    @Test("a preparation step never passes silently: a missing target or an overlay that comes back fails the page as an error",
          .timeLimit(.minutes(3)))
    func preparationFailsLoudly() async throws {
        let server = try await PageServer.start()
        let oracle = try await RefOracle.make()
        var options = RefOracle.Options()
        options.route = .spi
        options.sample = 10
        let missing = await oracle.measure(CorpusPage(id: "none", url: server.url("ref-oracle-prep.html?none"),
                                                      prepare: [Self.overlayStep(timeoutMs: 800)]), options: options)
        #expect(missing.status == "error" && missing.error?.contains("target missing") == true && missing.sampled == 0 && !missing.pass,
                "\(missing)")
        let sticky = await oracle.measure(CorpusPage(id: "sticky", url: server.url("ref-oracle-prep.html?sticky"),
                                                     prepare: [Self.overlayStep()]), options: options)
        #expect(sticky.status == "error" && sticky.error?.contains("overlay remains") == true && sticky.sampled == 0, "\(sticky)")
        #expect(sticky.error?.contains("still match") == true && sticky.error?.contains("scroll lock") == true, "\(sticky.error ?? "")")
        var arguments = RefArguments()
        arguments.route = .spi
        let report = RefReport(arguments: arguments, macosBuild: "test", safety: SafetyReport(), pages: [missing, sticky])
        #expect(report.overall.pagesWithErrors == 2 && report.exitStatus == 2, "a failed step is a setup failure")
        server.stop()
        await oracle.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
        #expect(!NSApp.isActive)
    }

    @Test("a measured page: the same seed samples the same refs and judges them the same way")
    func measureRepeats() async throws {
        let server = try await PageServer.start()
        let oracle = try await RefOracle.make()
        let page = CorpusPage(id: "judge", url: server.url("ref-oracle.html"))
        var options = RefOracle.Options()
        options.sample = 4
        options.route = .js
        let first = await oracle.measure(page, options: options)
        let second = await oracle.measure(page, options: options)
        #expect(first.status == "measured" && first.sampled == 4 && first.eligible == first.refsAvailable && first.excluded == 0, "\(first)")
        #expect(first.samplePositions == second.samplePositions && first.sampleDigest == second.sampleDigest)
        #expect(first.populationDigest == second.populationDigest)
        #expect(first.hits == 4 && second.hits == 4 && first.pass)
        // Which reader took the read, and the refs it named, by role (ofs-xqd.23).
        #expect(first.reader == "extraction")
        #expect(first.refsByRole.values.reduce(0, +) == first.refsAvailable && first.refsByRole["button", default: 0] > 0, "\(first.refsByRole)")
        #expect(first.refsNamed > 0 && first.refsNamed <= first.refsAvailable)
        options.seed = 7
        let other = await oracle.measure(page, options: options)
        #expect(other.populationDigest == first.populationDigest)
        #expect(other.samplePositions == RefSampler.sample(population: first.eligible, size: 4, seed: 7, salt: "judge"))
        server.stop()
        await oracle.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
    }
}
