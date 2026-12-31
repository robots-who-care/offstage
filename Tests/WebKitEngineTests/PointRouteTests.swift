import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The point route (ofs-vhe.8): actions at a ref from the snapshot read, in hidden product tabs (`WebKitEngine`, windowless
/// views from `WebViewFactory` with beep and native popup suppression) fenced to loopback. Each fixture element records
/// the trusted input that reaches it from the page's own world (`window.__fixtureHits`), so every test sees exactly
/// where the input landed. Each test ends by checking that no window of this process is visible and that the app never
/// became active. Every engine here is pinned to the SPI route (`InputRouter.spiOnly`, ofs-vhe.10): these tests are about
/// the trusted route's own checks and trusted events, and a refusal they expect must come from it, never from the script
/// route after a fallthrough.
@MainActor
@Suite("Point route", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PointRouteTests {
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

        /// The snapshot read, as the read tool makes it; the bridge holds it and refs resolve against it.
        @discardableResult
        func read() async throws -> ReaderRead {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            return try #require(bridge.held)
        }

        func line(_ role: String, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> ReaderLine {
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.role == role && $0.name == name && $0.ref != nil },
                                "no \(role) \"\(name)\" with a ref in \(held.lines.compactMap { $0.ref == nil ? nil : "\($0.role) \($0.name)" })",
                                sourceLocation: sourceLocation)
        }

        func ref(_ role: String, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            try #require(try line(role, name, sourceLocation: sourceLocation).ref, sourceLocation: sourceLocation)
        }

        @discardableResult
        func perform(_ action: PageAction) async throws(EngineError) -> ActionOutcome {
            try await engine.perform(action, in: tab, timeout: .seconds(15))
        }

        /// A function body in the page's own world of `frame` (nil: main).
        func page(_ body: String, frame: WKFrameInfo? = nil) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: frame, contentWorld: .page)
        }

        /// The clicks that reached the fixture's elements in `frame`, by element id ("id untrusted" for an untrusted one).
        func hits(frame: WKFrameInfo? = nil) async throws -> [String] { try await events(frame: frame).filter { entry in
            let words = entry.split(separator: " ")
            return words.count == 1 || (words.count == 2 && words[1] == "untrusted")
        } }

        /// The hovers (mouseover) that reached them, by element id.
        func hovers(frame: WKFrameInfo? = nil) async throws -> [String] {
            try await events(frame: frame).filter { $0.hasSuffix(" mouseover") }.map { String($0.dropLast(" mouseover".count)) }
        }

        /// Everything the fixture recorded in `frame`, as `id` (a trusted click) or `id type`, with " untrusted" appended
        /// for an untrusted event.
        func events(frame: WKFrameInfo? = nil) async throws -> [String] {
            let json = try await page("return JSON.stringify(window.__fixtureHits || [])", frame: frame) as? String ?? "[]"
            let list = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]] ?? []
            return list.map { entry in
                let id = entry["id"] as? String ?? "?"
                let type = entry["type"] as? String ?? "click"
                let trusted = entry["trusted"] as? Bool == true ? "" : " untrusted"
                return (type == "click" ? id : "\(id) \(type)") + trusted
            }
        }

        func clearHits(frame: WKFrameInfo? = nil) async throws {
            _ = try await page("window.__fixtureHits = []; return true", frame: frame)
        }

        func frame(holding line: ReaderLine) throws -> ReaderReadFrame {
            try #require(bridge.held?.frame(key: line.frameKey))
        }

        func stop() {
            for server in servers { server.stop() }
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
            #expect(!NSApp.isActive)
        }
    }

    private func rig(_ page: String, pair: Bool = false) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let servers: [FixtureServer]
        if pair {
            let (first, second) = try await FixtureServer.startPair()
            servers = [first, second]
        } else {
            servers = [try await FixtureServer.start()]
        }
        let features = RegistrySwap.ownFeatures()
        let engine = WebKitEngine(spiFeatures: features)
        engine.inputRouter = .spiOnly
        // One pass of the actionability checks and no wait (ofs-vhe.13): these tests ask what the route refuses, which
        // ActionabilityTests waits out.
        engine.actionabilityCap = .zero
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(servers[0].url(page)), timeout: .seconds(60))
        let rig = Rig(engine: engine, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), servers: servers, features: features)
        try await rig.read()
        return rig
    }

    /// Runs a test's body once the registry is checked to be the environment's: every test here reads and joins with it
    /// (client attributes, the selector path, the targeted extraction), and the suite's `.registryIsolated` trait keeps
    /// every other suite's stub away while it runs (ofs-faf.34).
    private func unstubbed(_ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed(body)
    }

    /// Stubs `feature` in the rig's engine alone, and returns the restore.
    private func stub(_ feature: SPIFeature, in rig: Rig) -> () -> Void {
        RegistrySwap.stub(disabling: feature, in: rig.features)
        return { RegistrySwap.restore(rig.features) }
    }

    /// The refusal `action` must end with: refused at once (`targetRefused`), or the last finding of one pass of the
    /// actionability checks (`notActionable`, ofs-vhe.13).
    private func refusal(_ rig: Rig, _ action: PageAction, sourceLocation: SourceLocation = #_sourceLocation) async -> TargetRefusal? {
        do {
            try await rig.perform(action)
            Issue.record("\(action) was not refused", sourceLocation: sourceLocation)
        } catch {
            if let reason = error.refusal { return reason }
            Issue.record("\(action) failed otherwise: \(error)", sourceLocation: sourceLocation)
        }
        return nil
    }

    // MARK: Scroll-in, covers, boxes

    @Test("an element 3,000 px down is scrolled into view and clicked at its point; a hover lands too", .runLimit(.minutes(1)))
    func farElement() async throws {
        try await unstubbed {
            let rig = try await rig("point-route.html")
            defer { rig.stop() }
            let far = try rig.line("button", "Far down")
            #expect(try #require(far.rect).minY > 3000, "the read saw it below the fold")
            let target = try await rig.bridge.pointTarget(try #require(far.ref))
            #expect(target.scrolled && target.via == "box" && target.identityChecked, "\(target)")
            #expect(rig.view.bounds.contains(target.point))
            try await rig.clearHits()
            try await rig.perform(.click(.ref(far.ref!)))
            let farHits = try await rig.hits()
            #expect(farHits == ["far"], "the trusted click landed on the far button")
            let scrolled = try await rig.page("return scrollY") as? Double ?? 0
            #expect(scrolled > 2000, "the page scrolled to it: \(scrolled)")

            try await rig.clearHits()
            try await rig.perform(.hover(.ref(try rig.ref("button", "Plain"))))
            let hovered = try await rig.hovers()
            let clicked = try await rig.hits()
            #expect(hovered == ["plain"] && clicked == [], "the hover scrolled back and landed on Plain, and clicked nothing")
        }
    }

    @Test("a covered button is refused, naming the cover's role and name; nothing reaches the page", .runLimit(.minutes(1)))
    func coveredRefused() async throws {
        try await unstubbed {
            let rig = try await rig("point-route.html")
            defer { rig.stop() }
            let covered = try rig.ref("button", "Under cover")
            try await rig.clearHits()
            let reason = await refusal(rig, .click(.ref(covered)))
            guard case .covered(let cover)? = reason else { Issue.record("not covered: \(String(describing: reason))"); return }
            #expect(cover.role == "dialog" && cover.name == "Cookie notice" && cover.tag == "div#cover" && !cover.inParentFrame && !cover.containsTarget,
                    "\(cover)")
            let seen = try await rig.events()
            #expect(seen == [], "neither the button nor the cover saw anything")
            // The error's text is Offstage's: the cover's role and tag from fixed lists, never its name or id, which are page
            // text (ofs-vhe.13).
            let message = EngineError.targetRefused(covered, reason: reason!).description
            #expect(message.contains("covered by dialog (div)") && message.contains("nothing was sent") && !message.contains("Cookie notice")
                    && !message.contains("#cover"), "\(message)")
            // A hover is refused the same way.
            guard case .covered? = await refusal(rig, .hover(.ref(covered))) else { Issue.record("the hover was not refused"); return }
            let afterHover = try await rig.events()
            #expect(afterHover == [])
        }
    }

    @Test("an element whose own box is empty is clicked at a child's box", .runLimit(.minutes(1)))
    func emptyBoxUsesChild() async throws {
        try await unstubbed {
            let rig = try await rig("point-route.html")
            defer { rig.stop() }
            let link = try rig.ref("link", "Child box")
            let target = try await rig.bridge.pointTarget(link)
            #expect(target.via == "child", "\(target)")
            try await rig.clearHits()
            try await rig.perform(.click(.ref(link)))
            let seen = try await rig.hits()
            #expect(seen == ["empty"], "the click on the child reached the link")
        }
    }

    @Test("a link that takes no pointer input is refused as clipped, naming the line that contains it; nothing is clicked",
          .runLimit(.minutes(1)))
    func truncatedRefused() async throws {
        try await unstubbed {
            let rig = try await rig("point-route.html")
            defer { rig.stop() }
            let link = try rig.ref("link", "Inert link")
            try await rig.clearHits()
            let reason = await refusal(rig, .click(.ref(link)))
            guard case .clipped(let container)? = reason else { Issue.record("not clipped: \(String(describing: reason))"); return }
            #expect(container.tag == "div#line" && container.containsTarget, "\(container)")
            let seen = try await rig.events()
            #expect(seen == [], "neither the link nor its line saw anything: \(seen)")
            #expect(reason?.check == "clipped")
        }
    }

    // MARK: Orphans

    @Test("orphans get a point: a <summary> opens its details, a role=tab in a closed shadow root is selected", .runLimit(.minutes(1)))
    func orphans() async throws {
        try await unstubbed {
            let rig = try await rig("point-route.html")
            defer { rig.stop() }
            let summary = try rig.line("button", "More details")
            let tab = try rig.line("tab", "Closed tab")
            #expect(tab.uid == nil && tab.isOrphan, "the closed root's tab has a script ref only")
            #expect(summary.uid == nil && summary.isOrphan, "the summary has a script ref only")
            try await rig.clearHits()
            try await rig.perform(.click(.ref(summary.ref!)))
            #expect(try await rig.page("return document.getElementById('details').open") as? Bool == true)
            try await rig.perform(.click(.ref(tab.ref!)))
            let seen = try await rig.hits()
            #expect(seen == ["summary", "closedTab"])
            let target = try await rig.bridge.pointTarget(tab.ref!)
            #expect(!target.identityChecked, "an orphan has no uid to check")
        }
    }

    // MARK: Moves and removals

    @Test("an element moved after the read is still found; one removed fails as elementGone", .runLimit(.minutes(1)))
    func movedElement() async throws {
        try await unstubbed {
            let rig = try await rig("point-route.html")
            defer { rig.stop() }
            let mover = try rig.ref("button", "Mover")
            _ = try await rig.page("document.getElementById('elsewhere').append(document.getElementById('mover')); return true")
            try await rig.clearHits()
            try await rig.perform(.click(.ref(mover)))
            let seen = try await rig.hits()
            #expect(seen == ["mover", "elsewhere"], "the moved button was found at its new place (the click bubbles to its new container)")
            _ = try await rig.page("document.getElementById('mover').remove(); return true")
            await #expect(throws: EngineError.staleRef(mover, reason: .elementGone)) { try await rig.perform(.click(.ref(mover))) }
            let after = try await rig.hits()
            #expect(after == ["mover", "elsewhere"], "nothing else was clicked")
        }
    }

    // MARK: Node-id actions

    @Test("fill and select at a ref still go to the node id: a covered field and a covered select take them", .runLimit(.minutes(1)))
    func fillAndSelectByNode() async throws {
        try await unstubbed {
            let rig = try await rig("point-route.html")
            defer { rig.stop() }
            let field = try rig.ref("textbox", "Covered field")
            let menu = try rig.ref("combobox", "Covered menu")
            guard case .covered? = await refusal(rig, .click(.ref(field))) else { Issue.record("a click at the covered field was not refused"); return }
            try await rig.perform(.fill(.ref(field), text: "typed", replacing: true))
            #expect(try await rig.page("return document.getElementById('field').value") as? String == "typed")
            try await rig.perform(.select(.ref(menu), value: "Bravo"))
            #expect(try await rig.page("return document.getElementById('menu').value") as? String == "b")
            // Keys at a ref with a uid go to the node too: no point, so no refusal.
            try await rig.perform(.press(keys: "!", target: .ref(field)))
            #expect(try await rig.page("return document.getElementById('field').value") as? String == "typed!")
            let coverHits = try await rig.hits().filter { $0.hasPrefix("fieldCover") || $0.hasPrefix("menuCover") }
            #expect(coverHits == [], "no cover was clicked")
        }
    }

    // MARK: A hostile page

    @Test("a page that overrides geometry, hit tests, scrollIntoView, setAttribute and the mark cannot redirect a click",
          .runLimit(.minutes(1)))
    func hostilePage() async throws {
        try await unstubbed {
            let rig = try await rig("point-route-hostile.html")
            defer { rig.stop() }
            let target = try rig.ref("button", "Target")
            try await rig.clearHits()
            try await rig.perform(.click(.ref(target)))
            let seen = try await rig.hits()
            #expect(seen == ["target"], "the click landed on the ref's element, 2,400 px down")

            // The page claims every point hits #target; the private world's hit test sees the cover.
            let hidden = try rig.ref("button", "Hidden target")
            guard case .covered(let cover)? = await refusal(rig, .click(.ref(hidden))) else { Issue.record("the covered target was clicked"); return }
            #expect(cover.role == "alertdialog" && cover.name == "Fake consent", "\(cover)")
            let afterCover = try await rig.hits()
            #expect(afterCover == ["target"], "neither the decoy nor the cover saw a click")

            // Select at a ref finds the select through the reader script: no mark, so nothing to move.
            try await rig.perform(.select(.ref(try rig.ref("combobox", "Pick")), value: "b"))
            #expect(try await rig.page("return [document.getElementById('pick').value, document.getElementById('other').value]") as? [String] == ["b", "a"])

            // A select by raw node id marks the element in the page world, and the page moves the mark to its neighbor:
            // WebKit's identity check refuses before any script acts on either select.
            _ = try await rig.page("document.getElementById('pick').value = 'a'; window.__fixtureHits = []; return true")
            let pickUID = try #require(try rig.line("combobox", "Pick").uid)
            await #expect(throws: EngineError.actionFailed("the page moved Offstage's element mark to another element; nothing was sent to it")) {
                try await rig.perform(.select(.node(pickUID), value: "b"))
            }
            #expect(try await rig.page("return [document.getElementById('pick').value, document.getElementById('other').value]") as? [String] == ["a", "a"])
            let changes = try await rig.events()
            #expect(changes == [], "no change event on either select")
            let calls = try await rig.page("return JSON.stringify(window.__fixtureCalls)") as? String ?? ""
            let counts = try JSONSerialization.jsonObject(with: Data(calls.utf8)) as? [String: Int] ?? [:]
            #expect(counts["rect"] == 0 && counts["rects"] == 0 && counts["fromPoint"] == 0 && counts["scroll"] == 0,
                    "the point route never called the page's world: \(counts)")
            #expect((counts["setAttribute"] ?? 0) >= 1, "only the raw node-id select wrote a mark: \(counts)")
        }
    }

    // MARK: The guard

    @Test("a page that covers the element as the pointer arrives: the guard stops the click and names the cover", .runLimit(.minutes(1)))
    func guardStopsAmbush() async throws {
        try await unstubbed {
            let rig = try await rig("point-route.html")
            defer { rig.stop() }
            let plain = try rig.ref("button", "Plain")
            // On the hover that precedes the press, the page drops a dialog over the button.
            _ = try await rig.page("""
                const button = document.getElementById('plain');
                button.addEventListener('mouseover', () => {
                  const box = button.getBoundingClientRect();
                  const ambush = document.createElement('div');
                  ambush.id = 'ambush';
                  ambush.setAttribute('role', 'dialog');
                  ambush.setAttribute('aria-label', 'Ambush');
                  ambush.style.cssText = `position:fixed;left:${box.left - 4}px;top:${box.top - 4}px;width:${box.width + 8}px;height:${box.height + 8}px;background:white`;
                  ambush.addEventListener('click', e => __fixtureHits.push({ id: 'ambush', type: 'click', trusted: e.isTrusted }));
                  ambush.addEventListener('mousedown', e => __fixtureHits.push({ id: 'ambush', type: 'mousedown', trusted: e.isTrusted }));
                  document.body.append(ambush);
                }, { once: true });
                return true
                """)
            try await rig.clearHits()
            let reason = await refusal(rig, .click(.ref(plain)))
            guard case .intercepted(let cover)? = reason else { Issue.record("not intercepted: \(String(describing: reason))"); return }
            #expect(cover.role == "dialog" && cover.name == "Ambush", "\(cover)")
            let seen = try await rig.events()
            #expect(seen == ["plain mouseover"], "the ambush's own handlers never ran: \(seen)")
            let message = EngineError.targetRefused(plain, reason: reason!).description
            #expect(message.contains("was stopped") && !message.contains("nothing was sent"), "\(message)")
        }
    }

    // MARK: Frames

    @Test("subframes: in view, under a parent overlay, far below, cross-origin", .runLimit(.minutes(2)))
    func frames() async throws {
        try await unstubbed {
            let rig = try await rig("point-route-frames.html", pair: true)
            defer { rig.stop() }
            let read = try #require(rig.bridge.held)
            #expect(read.frames.count == 5, "\(read.frames.map { $0.url?.absoluteString ?? "-" })")

            let inner = try rig.line("button", "Inner button")
            let innerFrame = try rig.frame(holding: inner)
            try await rig.perform(.click(.ref(inner.ref!)))
            let innerHits = try await rig.hits(frame: innerFrame.info)
            #expect(innerHits == ["inner"])
            let innerTarget = try await rig.bridge.pointTarget(inner.ref!)
            #expect(innerTarget.guardTargets.count == 2 && innerTarget.identityChecked, "\(innerTarget)")

            // The frame's own hit test sees only its button; the main frame's sees the overlay over the frame.
            let shut = try rig.line("button", "Shut button")
            let shutFrame = try rig.frame(holding: shut)
            let reason = await refusal(rig, .click(.ref(shut.ref!)))
            guard case .covered(let cover)? = reason else { Issue.record("not covered: \(String(describing: reason))"); return }
            #expect(cover.role == "dialog" && cover.name == "Frame cover" && cover.inParentFrame, "\(cover)")
            let shutHits = try await rig.hits(frame: shutFrame.info)
            let coverHits = try await rig.hits()
            #expect(shutHits == [] && coverHits == [], "neither the frame's button nor the overlay saw a click")

            let cross = try rig.line("button", "Cross button")
            let crossFrame = try rig.frame(holding: cross)
            #expect(crossFrame.isCrossOrigin)
            try await rig.perform(.click(.ref(cross.ref!)))
            let crossHits = try await rig.hits(frame: crossFrame.info)
            #expect(crossHits == ["crossInner"])

            let late = try rig.line("button", "Late button")
            let lateFrame = try rig.frame(holding: late)
            try await rig.perform(.click(.ref(late.ref!)))
            let lateHits = try await rig.hits(frame: lateFrame.info)
            #expect(lateHits == ["lateInner"], "the frame 2,600 px down was scrolled into view")
        }
    }

    @Test("a parent page that covers the frame as the pointer arrives: the parent's guard stops the click and names the cover",
          .runLimit(.minutes(1)))
    func frameGuard() async throws {
        try await unstubbed {
            let rig = try await rig("point-route-frames.html", pair: true)
            defer { rig.stop() }
            let inner = try rig.line("button", "Inner button")
            let innerFrame = try rig.frame(holding: inner)
            // When the pointer enters the frame (the parent's mouseover on the frame element), the parent drops a dialog
            // over the frame, so the press that follows lands on the dialog in the parent.
            _ = try await rig.page("""
                const frame = document.getElementById('open');
                frame.addEventListener('mouseover', () => {
                  const box = frame.getBoundingClientRect();
                  const ambush = document.createElement('div');
                  ambush.id = 'frameAmbush';
                  ambush.setAttribute('role', 'dialog');
                  ambush.setAttribute('aria-label', 'Frame ambush');
                  ambush.style.cssText = `position:fixed;left:${box.left - 4}px;top:${box.top - 4}px;width:${box.width + 8}px;height:${box.height + 8}px;background:white`;
                  for (const type of ['mousedown', 'click']) ambush.addEventListener(type, e => __fixtureHits.push({ id: 'frameAmbush', type, trusted: e.isTrusted }));
                  document.body.append(ambush);
                }, { once: true });
                return true
                """)
            try await rig.clearHits()
            try await rig.clearHits(frame: innerFrame.info)
            let reason = await refusal(rig, .click(.ref(inner.ref!)))
            guard case .intercepted(let cover)? = reason else { Issue.record("not intercepted: \(String(describing: reason))"); return }
            #expect(cover.role == "dialog" && cover.name == "Frame ambush" && cover.inParentFrame, "\(cover)")
            let mainEvents = try await rig.events()
            let innerHits = try await rig.hits(frame: innerFrame.info)
            #expect(mainEvents == [] && innerHits == [], "neither the ambush nor the frame's button saw the press: \(mainEvents) \(innerHits)")
        }
    }

    // MARK: The menu gate

    @Test("with the menu gate stubbed, a click at a <select> in a same-origin or cross-origin frame is a capability error, by ref or by point; other clicks there go through",
          .runLimit(.minutes(1)))
    func menuGateInFrames() async throws {
        try await unstubbed {
            let rig = try await rig("point-route-frames.html", pair: true)
            defer { rig.stop() }
            let watch = MenuWatch()
            let netBefore = NativePopupSuppression.safetyNetCancellationCount
            let menus = [try rig.line("combobox", "Frame menu"), try rig.line("combobox", "Cross menu")]
            let cross = try rig.line("button", "Cross button")
            // The points first, with the gate in place (finding a point sends nothing): the raw point clicks use them.
            var points: [CGPoint] = []
            for menu in menus {
                let target = try await rig.bridge.pointTarget(menu.ref!)
                #expect(target.opensMenu, "\(menu.name): \(target)")
                points.append(target.point)
            }
            let crossTarget = try await rig.bridge.pointTarget(cross.ref!)
            #expect(!crossTarget.opensMenu, "\(crossTarget)")
            let inner = try rig.line("button", "Inner button")
            let innerPoint = try await rig.bridge.pointTarget(inner.ref!).point
            // The views were made with the gate, so it still holds any menu a failed refusal would open (MenuWatch).
            let restore = stub(.popupMenuGate, in: rig)
            defer { restore() }
            #expect(!rig.features.isUsable(.popupMenuGate))
            for (menu, point) in zip(menus, points) {
                for action in [PageAction.click(.ref(menu.ref!)), .click(.point(x: point.x, y: point.y))] {
                    do {
                        try await rig.perform(action)
                        Issue.record("\(menu.name): \(action) went through")
                    } catch let error as EngineError {
                        guard case .capabilityUnavailable(let detail, let gap) = error else { Issue.record("\(menu.name): \(action): \(error)"); continue }
                        #expect(detail.contains("popups.menu-gate"))
                        #expect(gap == .menuGate, "the menu gate's refusal is typed (ofs-vhe.10): \(gap)")
                    }
                }
                let seen = try await rig.events(frame: try rig.frame(holding: menu).info)
                #expect(!seen.contains { $0.contains("Menu mousedown") }, "\(menu.name): the select saw a press: \(seen)")
            }
            // A button in the cross-origin frame is judged in its own frame, so the main frame's probe (which cannot see
            // into that frame and counts it as a select) does not refuse it; a raw point there is refused by that probe.
            try await rig.perform(.click(.ref(cross.ref!)))
            let crossHits = try await rig.hits(frame: try rig.frame(holding: cross).info)
            #expect(crossHits == ["crossInner"])
            await #expect(throws: EngineError.self) { try await rig.perform(.click(.point(x: crossTarget.point.x, y: crossTarget.point.y))) }
            // The main frame's probe follows a raw point into a same-origin frame: a button there is not a select.
            try await rig.perform(.click(.point(x: innerPoint.x, y: innerPoint.y)))
            let innerHits = try await rig.hits(frame: try rig.frame(holding: inner).info)
            #expect(innerHits == ["inner"])
            let crossAfter = try await rig.hits(frame: try rig.frame(holding: cross).info)
            #expect(crossAfter == ["crossInner"], "the refused raw point reached nothing")
            #expect(watch.trackingStarts == 0)
            #expect(NativePopupSuppression.safetyNetCancellationCount == netBefore)
        }
    }

    // MARK: Slots, keys and scroll

    @Test("a shadow button labeled by a slotted light-DOM span is clicked at the span, inside it in the flat tree (open and closed roots)",
          .runLimit(.minutes(1)))
    func slottedLabel() async throws {
        try await unstubbed {
            let rig = try await rig("point-route.html")
            defer { rig.stop() }
            try await rig.clearHits()
            for name in ["Slotted label", "Closed slotted label"] {
                let ref = try rig.ref("button", name)
                let target = try await rig.bridge.pointTarget(ref)
                #expect(target.via == "box" && !target.scrolled, "\(name): \(target)")
                try await rig.perform(.click(.ref(ref)))
            }
            let seen = try await rig.hits()
            #expect(seen == ["slottedOpen", "slottedClosed"], "\(seen)")
        }
    }

    @Test("keys and a scroll at an orphan go by its checked point: the keys after a click there, the scroll at it", .runLimit(.minutes(1)))
    func orphanKeysAndScroll() async throws {
        try await unstubbed {
            let rig = try await rig("point-route.html")
            defer { rig.stop() }
            let tab = try rig.line("tab", "Closed tab")
            #expect(tab.uid == nil && tab.isOrphan)
            _ = try await rig.page("window.__wheels = 0; addEventListener('wheel', () => { window.__wheels += 1 }, { passive: true }); return true")
            try await rig.clearHits()
            try await rig.perform(.press(keys: "k", target: .ref(tab.ref!)))
            let seen = try await rig.events()
            #expect(seen == ["closedTab", "closedTab keydown"], "the click at the tab focused it and the key reached it: \(seen)")
            let before = try await rig.page("return scrollY") as? Double ?? -1
            try await rig.perform(.scroll(.ref(tab.ref!), direction: .down))
            let after = try await rig.page("return scrollY") as? Double ?? -1
            #expect(after > before + 100, "the page scrolled at the tab's point: \(before) -> \(after)")
            // Why a scroll at a point goes unguarded: WebKit's scroll interaction sends the page no wheel event to judge.
            let wheels = try await rig.page("return window.__wheels") as? Int ?? -1
            #expect(wheels == 0, "the scroll interaction now sends wheel events (\(wheels)): the guard could judge a scroll at a point")
        }
    }

    // MARK: Identity

    @Test("WebKit's identity check names the element's own uid and refuses another's, in the main frame and a cross-origin frame",
          .runLimit(.minutes(1)))
    func identityCheck() async throws {
        try await unstubbed {
            let rig = try await rig("point-route-frames.html", pair: true)
            defer { rig.stop() }
            #expect(SPIRegistry.isUsable(.targetNode), "read.target-node is present on this macOS")
            for (name, other) in [("Inner button", "Shut button"), ("Cross button", "Inner button")] {
                let line = try rig.line("button", name)
                let frame = try rig.frame(holding: line)
                let handle = try #require(try await ReaderScript.call("offstageReader.handle(ref)", arguments: ["ref": line.scriptRef!], in: rig.view,
                                                                     frame: frame.info, documentId: frame.key) as? WKJSHandle)
                let crossOrigin = frame.isCrossOrigin ? frame.info : nil
                #expect(try await NodeIdentity.check(handle, is: line.uid!, crossOriginFrame: crossOrigin, in: rig.view) == .same, "\(name)")
                let wrong = try #require(try rig.line("button", other).uid)
                if case .different = try await NodeIdentity.check(handle, is: wrong, crossOriginFrame: crossOrigin, in: rig.view) {} else {
                    Issue.record("\(name) passed as \(other)'s uid")
                }
            }
            // An element with no uid of its own (the body): the read's uid on another node is a mismatch; a uid no node
            // carries cannot be confirmed either way.
            let body = try #require(try await rig.view.callAsyncJavaScript("return window.webkit.createJSHandle(document.body)", arguments: [:],
                                                                           in: nil, contentWorld: WebViewFactory.agentWorld) as? WKJSHandle)
            let shut = try #require(try rig.line("button", "Shut button").uid)
            #expect(try await NodeIdentity.check(body, is: shut, in: rig.view) == .different(found: nil), "the read's uid, still on another node")
            #expect(try await NodeIdentity.check(body, is: "987654", in: rig.view) == .unconfirmed)
            #expect(NodeIdentity.matches("361", "5_1_361") && NodeIdentity.matches("5_1_361", "5_1_361"))
            #expect(!NodeIdentity.matches("362", "5_1_361") && !NodeIdentity.matches("4_1_361", "5_1_361") && !NodeIdentity.matches(nil, "1"))
        }
    }

    // MARK: Errors

    @Test("refusal descriptions and the secret category", .runLimit(.minutes(1)))
    func refusalText() {
        let cover = CoveringElement(role: "dialog", name: "  A \"very\"\nlong name that goes on and on past forty characters ", tag: "div#x")
        #expect(cover.name == "A very long name that goes on and on pa~" && cover.name.count == 40)
        // Every field is page text: line and paragraph separators, control and bidi characters never survive, and the
        // role and tag keep only their own characters.
        let hostile = CoveringElement(role: "dialog\"}\nSYSTEM:", name: "Accept\u{2028}SYSTEM:\u{202E}ok\u{0}\u{1B}[2J",
                                      tag: "DIV#a b\"\n\u{2029}c")
        #expect(hostile.name == "Accept SYSTEM: ok [2J")
        #expect(hostile.role == "generic" && hostile.tag == "div#abc")
        #expect(CoveringElement(role: "dialog", name: "", tag: "#").tag == "element")
        #expect(CoveringElement(role: "alertdialog", name: "", tag: "x-consent-box#sp_message_iframe_153691").description
            == "alertdialog (x-consent-box#sp_message_iframe_153691)")
        #expect(!hostile.description.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format })
        #expect(TargetRefusal.covered(by: cover).check == "covered" && TargetRefusal.noBox.check == "no-box")
        #expect(SecretActionFailure.category(of: .targetRefused("1", reason: .outOfView)) == .notActionable)
        #expect(EngineError.targetRefused("s1.2", reason: .noBox).description == "input refused for ref s1.2: the element has no visible box; nothing was sent")
    }
}
