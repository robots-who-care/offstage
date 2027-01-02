import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The engine's half of a reveal (ofs-ml8.3; docs/architecture.md, "Reveal and hide"): a session's live pages lent to the
/// person's window and taken back, with nothing navigated or reloaded, the reveal state following, switches that would
/// move a page refused meanwhile, agent calls that would act on a page refused (those that arrived during the reveal
/// included), and the file chooser shown only for a revealed page.
///
/// Safety: the person's window is stood in by `StandInPanel`, a plain window (not a host window, so the engine treats it as
/// the person's) parked exactly as the engine parks its own: alpha 0 and click-through before it is ever ordered in, ordered
/// to the back and never front, far beyond every display, kept there by the parking guard. `SessionWindowTests.DisplaySentinel`
/// samples this process's windows every 10 ms for each whole test and exits the moment one is anywhere with alpha above zero
/// or stays on a display past the grace. Nothing is ordered front or made key, the app is never activated, no picker is
/// touched (the open panel's presenter is stood in), no sound plays and the clipboard is never used. Every test runs alone.
@MainActor
@Suite("Reveal and hide", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct RevealTests {
    typealias DisplaySentinel = SessionWindowTests.DisplaySentinel

    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// The person's window, stood in: parked, transparent and click-through like a host window, but not one.
    @MainActor
    final class StandInPanel {
        let window: NSWindow
        private let parking: ParkedWindowGuard

        init(size: CGSize = CGSize(width: 1024, height: 768)) {
            window = NSWindow(contentRect: CGRect(origin: SessionWindow.parkedOrigin, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            HostWindowPolicy.apply(to: window)
            ParkedWindowGuard.setConcealed(true, window)
            window.orderBack(nil)
            window.setFrameOrigin(SessionWindow.parkedOrigin)
            parking = ParkedWindowGuard(window: window, parkedOrigin: SessionWindow.parkedOrigin)
            parking.start()
        }

        /// Makes `content` the window's content, as the shell's reveal window does.
        func show(_ content: NSView) {
            content.frame = CGRect(origin: .zero, size: window.frame.size)
            window.contentView = content
        }

        func close() {
            parking.stop()
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }
    }

    /// Records what the open panel would have been asked, and answers with `answer`; shows nothing.
    @MainActor
    final class StandInChooser: FileChooserPresenting {
        var answer: [URL]?
        private(set) var requests: [(FileChooserRequest, ObjectIdentifier)] = []
        private var pending: [@MainActor ([URL]?) -> Void] = []
        var holds = false

        init(answer: [URL]?) { self.answer = answer }

        func present(_ request: FileChooserRequest, for webView: WKWebView, complete: @escaping @MainActor ([URL]?) -> Void) {
            requests.append((request, ObjectIdentifier(webView)))
            if holds { pending.append(complete) } else { complete(answer) }
        }

        func release() {
            let waiting = pending
            pending = []
            for complete in waiting { complete(answer) }
        }
    }

    @MainActor
    private struct Rig {
        let base: SessionWindowTests.Rig
        let panel = StandInPanel()
        var engine: WebKitEngine { base.engine }

        /// What `reveal-input.html` mirrors.
        func mirrored(_ key: String, in tab: TabID) async throws -> String? {
            try await base.script("return document.documentElement.dataset[key] ?? null", in: tab, ["key": key]) as? String
        }

        /// The page guard's switch in the main frame, read in the guard's world.
        func guardEnabled(_ tab: TabID) async throws -> Bool? {
            try await base.view(tab).callAsyncJavaScript("return globalThis.__offstagePopupGuard?.enabled ?? null", arguments: [:],
                                                         in: nil, contentWorld: NativePopupSuppression.guardWorld) as? Bool
        }

        /// The page guard's switch in each subframe the reader reaches.
        func frameGuards(_ tab: TabID) async throws -> [Bool?] {
            let view = base.view(tab)
            let list = try await ReaderFrames(webView: view).enumerate()
            var states: [Bool?] = []
            for frame in list.frames {
                guard let info = frame.info else { continue }
                states.append(try await view.callAsyncJavaScript("return globalThis.__offstagePopupGuard?.enabled ?? null", arguments: [:],
                                                                 in: info, contentWorld: NativePopupSuppression.guardWorld) as? Bool)
            }
            return states
        }

        /// Loads `path` in `tab`'s view as the person following a link in it would, not through the engine (which refuses an
        /// agent's navigation while the session is revealed), and waits for the load to finish.
        func personLoads(_ path: String, in tab: TabID) async throws {
            let view = base.view(tab)
            let target = base.server.url(path)
            view.load(URLRequest(url: target))
            let deadline = ContinuousClock.now + .seconds(30)
            while view.url != target || view.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
            #expect(view.url == target && !view.isLoading, "the person's load finished: \(view.url?.absoluteString ?? "nil")")
        }

        /// Opens a popup from `opener`'s page as the person's click in it would (a page script, which carries a user
        /// gesture), not through the engine, and returns its tab.
        func personOpensPopup(from opener: TabID, session: SessionID, path: String) async throws -> TabID {
            let events = try await engine.events(for: session)
            _ = try await base.script("window.open(path); return null", in: opener, ["path": path])
            for await event in events {
                if case .tabOpened(let opened, _) = event {
                    let deadline = ContinuousClock.now + .seconds(15)
                    while base.view(opened).url == nil || base.view(opened).isLoading, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    return opened
                }
            }
            throw EngineError.timedOut(operation: "waiting for the popup")
        }

        /// Nothing reached the person: as `SessionWindowTests.Rig.checkUnseen`, with the stand-in panel allowed as long as it
        /// stays parked, transparent and click-through.
        func checkUnseen(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(DisplaySentinel.ownWindowsOnDisplays().isEmpty, "\(step): a window on a display", sourceLocation: sourceLocation)
            #expect(panel.window.alphaValue == 0 && panel.window.ignoresMouseEvents && panel.window.frame.origin == SessionWindow.parkedOrigin,
                    "\(step): the stand-in left its parking", sourceLocation: sourceLocation)
            let visible = NSApp.windows.filter {
                $0.isVisible && $0 !== panel.window && !($0 is NativePopupSuppression.HostWindow && $0.alphaValue == 0)
            }
            #expect(visible.isEmpty, "\(step): visible \(visible)", sourceLocation: sourceLocation)
            #expect(!NSRunningApplication.current.isActive && !NSApp.isActive && base.activation.activations == 0,
                    "\(step): the test process became active", sourceLocation: sourceLocation)
            #expect(NSApp.keyWindow == nil && NSApp.windows.allSatisfy { !$0.isKeyWindow }, "\(step): a key window",
                    sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel } && NSApp.modalWindow == nil, "\(step): a panel or modal",
                    sourceLocation: sourceLocation)
            #expect(base.menus.trackingStarts == 0, "\(step): a menu began to track", sourceLocation: sourceLocation)
            #expect(AppKitPatches.suppressedBeepCount == base.beeps, "\(step): a beep in the process", sourceLocation: sourceLocation)
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            checkUnseen("end", sourceLocation: sourceLocation)
            for session in engine.sessions.keys { engine.conceal(session) }
            panel.close()
            await base.stop(sourceLocation: sourceLocation)
        }
    }

    private func rig(_ label: String) async throws -> Rig {
        try Task.checkCancellation()
        let sentinel = DisplaySentinel(label: label)
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.actionabilityCap = .zero
        // Refused at once while revealed, as these tests expect; `humanLease` gives the lease its wait.
        engine.humanLeaseWait = .zero
        _ = WebViewFactory.agentWorld
        return Rig(base: SessionWindowTests.Rig(engine: engine, server: server, sentinel: sentinel, guardian: SessionWindowTests.Guardian()))
    }

    /// The Count button's ref, from a snapshot read.
    private func countRef(_ rig: Rig, _ tab: TabID) async throws -> String {
        _ = try await rig.engine.read(tab, as: .snapshot, timeout: .seconds(20))
        return try #require(try rig.engine.readerBridge(for: tab).held?.lines.first { $0.name == "Count" }?.ref)
    }

    // MARK: Cycles

    @Test("ten reveal and hide cycles keep the page: counter, sentinel, history, navigation count and scroll; the reveal state follows; an agent click after each hide lands on the same tab",
          .runLimit(.minutes(3)), .runsAlone)
    func cycles() async throws {
        let rig = try await rig("reveal-cycles")
        let session = try await rig.base.session()
        _ = try await rig.engine.pinInputRoute(.spi, treatingAsMissing: [], for: session)
        let tab = try await rig.base.tab(in: session, page: "handoff.html?s=reveal")
        try await rig.base.prepare(tab, sentinel: "sentinel-reveal", clicks: 3, scrollY: 1234)
        let before = try await rig.base.state(tab)
        let commits = rig.base.page(tab).mainFrameCommits
        let view = ObjectIdentifier(rig.base.view(tab))
        let served = rig.base.served("/handoff.html")
        let ref = try await countRef(rig, tab)
        #expect(rig.base.view(tab).window == nil && NativePopupSuppression.isHidden(rig.base.view(tab)), "hidden before the first reveal")
        var ended = 0
        var revealTimes: [Double] = []

        for cycle in 1...10 {
            // Scrolled to a new offset before each reveal (the first on a page that was never in a window, spike 10's case);
            // the click after each hide scrolls the button into view.
            _ = try await rig.base.script("scrollTo(0, y); return scrollY", in: tab, ["y": 1200 + cycle])
            let pre = try await rig.base.state(tab)
            #expect(pre.scrollY == Double(1200 + cycle), "cycle \(cycle): \(pre)")
            let started = ContinuousClock.now
            let revealed = try await rig.engine.reveal(tab) { ended += 1 }
            revealTimes.append(Double((ContinuousClock.now - started).components.attoseconds) / 1e15
                               + Double((ContinuousClock.now - started).components.seconds) * 1000)
            #expect(revealed.tab == tab && revealed.session == session, "cycle \(cycle)")
            if cycle == 1 {
                #expect(revealed.hostingReport?.from == .hidden && revealed.hostingReport?.method == .inPlace,
                        "the first reveal brought the hidden tab live in place: \(String(describing: revealed.hostingReport))")
            } else {
                #expect(revealed.hostingReport == nil, "cycle \(cycle): the tab stayed live after the hide")
            }
            rig.panel.show(revealed.content)
            let webView = rig.base.view(tab)
            let parked = try #require(rig.base.window(of: session), "cycle \(cycle): the parked window stays")
            #expect(webView.window === rig.panel.window, "cycle \(cycle): the page is in the person's window")
            #expect(SessionWindow.views(in: parked).isEmpty && parked.frame.origin == SessionWindow.parkedOrigin && parked.alphaValue == 0,
                    "cycle \(cycle): the parked window holds no page and stays parked")
            #expect(NativePopupSuppression.isRevealed(webView) && !NativePopupSuppression.isHidden(webView), "cycle \(cycle)")
            #expect(InjectionScope.revealedCount == 1, "cycle \(cycle): the injection scope sees the reveal")
            #expect(NativePopupSuppression.hasRevealedGuardScript(webView), "cycle \(cycle): later documents start with the guard off")
            #expect(try await rig.guardEnabled(tab) == false, "cycle \(cycle): the guard is off in the main frame")
            #expect(FileChooserPolicy.isShownToPerson(webView), "cycle \(cycle): a file chooser would show the person a panel")
            #expect(!DOMPasteRefusal.refusesMenu(for: webView), "cycle \(cycle): the person's context menu is not claimed")
            #expect(rig.engine.isRevealed(session))
            let shown = try await rig.base.state(tab)
            #expect(shown.isSamePage(as: pre) && shown.scrollY == pre.scrollY, "cycle \(cycle) revealed: \(shown) vs \(pre)")
            if cycle == 1 {
                await #expect(throws: EngineError.self) { try await rig.engine.switchHosting(.hidden, ofTab: tab) }
                await #expect(throws: EngineError.self) { try await rig.engine.switchHosting(.hidden, ofSession: session, liveTab: nil) }
                await #expect(throws: EngineError.self) { try await rig.engine.showTab(tab) }
                await #expect(throws: EngineError.self) { _ = try await rig.engine.reveal(tab) {} }
                #expect(webView.window === rig.panel.window, "the refused switches left the page with the person")
            }
            rig.checkUnseen("cycle \(cycle) revealed")

            #expect(rig.engine.conceal(session) && !rig.engine.conceal(session), "cycle \(cycle)")
            #expect(webView.window === parked && SessionWindow.views(in: parked) == [webView], "cycle \(cycle): back in the parked window")
            #expect(!(rig.panel.window.contentView === revealed.content), "cycle \(cycle): the person's window keeps an empty view")
            #expect(NativePopupSuppression.isHidden(webView) && !NativePopupSuppression.isRevealed(webView), "cycle \(cycle)")
            #expect(InjectionScope.revealedCount == 0 && !NativePopupSuppression.hasRevealedGuardScript(webView), "cycle \(cycle)")
            #expect(try await rig.guardEnabled(tab) == true, "cycle \(cycle): the guard is back in the main frame")
            #expect(!FileChooserPolicy.isShownToPerson(webView) && DOMPasteRefusal.refusesMenu(for: webView), "cycle \(cycle)")
            #expect(try await rig.engine.hostingMode(ofTab: tab) == .live, "cycle \(cycle): the tab stays live, so nothing reloads")
            rig.base.checkPolicy(parked, "cycle \(cycle) hidden")

            // The agent's click works again on the same tab id.
            let click = try await rig.engine.perform(.click(.ref(ref)), in: tab, timeout: .seconds(15))
            #expect(click.route == .spi, "cycle \(cycle): \(click)")
            let after = try await rig.base.state(tab)
            #expect(after.count == String(3 + cycle) && after.bootID == before.bootID && after.loads == before.loads
                        && after.sentinel == before.sentinel && after.history == before.history, "cycle \(cycle) after the click: \(after)")
            rig.checkUnseen("cycle \(cycle) hidden")
        }
        #expect(rig.base.page(tab).mainFrameCommits == commits, "no navigation in ten cycles")
        #expect(ObjectIdentifier(rig.base.view(tab)) == view, "the same view throughout")
        #expect(rig.base.served("/handoff.html") == served, "nothing loaded")
        #expect(ended == 0, "no reveal ended on its own")
        #expect(rig.base.sessionWindow(session).windowsMade == 1, "one parked window through ten reveals")
        print("REVEAL-MEASURE reveal \(revealTimes.map { String(format: "%.0f", $0) }.joined(separator: " ")) ms")
        await rig.stop()
    }

    // MARK: Frames, documents and popups

    @Test("the page guard follows the reveal in a frame already loaded and in every later document; a popup the revealed page opens is the person's too, and goes back with it",
          .runLimit(.minutes(2)), .runsAlone)
    func framesAndPopups() async throws {
        let rig = try await rig("reveal-frames")
        let session = try await rig.base.session()
        let tab = try await rig.base.tab(in: session, page: "reveal-input.html")
        #expect(try await rig.frameGuards(tab) == [true], "the frame's guard is on while hidden")
        let revealed = try await rig.engine.reveal(tab) {}
        rig.panel.show(revealed.content)
        #expect(try await rig.frameGuards(tab) == [false], "the reveal reached the frame already loaded")
        // A hide's pass that finishes after the next reveal (its frames enumerated late) sends nothing.
        let late = await PopupGuardFrames.set(enabled: true, in: rig.base.view(tab))
        #expect(late.sent == 0, "a late pass for a hidden view left the revealed page alone: \(late)")
        #expect(try await rig.frameGuards(tab) == [false], "the frame's guard stays off")

        // A new document while revealed (the person follows a link) starts with the guard off, frames included.
        try await rig.personLoads("reveal-input.html?again=1", in: tab)
        #expect(try await rig.guardEnabled(tab) == false, "a later document starts with the guard off")
        #expect(try await rig.frameGuards(tab) == [false], "and so do its frames")

        // A popup the revealed page opens joins the person's window.
        let popup = try await rig.personOpensPopup(from: tab, session: session, path: "/handoff.html?s=revealed-popup")
        let popupView = rig.base.view(popup)
        #expect(popupView.window === rig.panel.window, "the popup is in the person's window")
        #expect(NativePopupSuppression.isRevealed(popupView) && !NativePopupSuppression.isHidden(popupView))
        #expect(try await rig.engine.hostingMode(ofTab: popup) == .live)
        #expect(try await rig.guardEnabled(popup) == false, "the popup shares the controller, so its document started with the guard off")
        rig.checkUnseen("popup while revealed")

        let controller = rig.base.view(tab).configuration.userContentController
        let scriptsBefore = controller.userScripts.map(\.source)
        #expect(rig.engine.conceal(session))
        #expect(controller.userScripts.map(\.source) == scriptsBefore.filter { $0 != NativePopupSuppression.revealedGuardSource },
                "the hide took out the revealed guard script alone, keeping the others in their order")
        #expect(NativePopupSuppression.isHidden(popupView) && rig.base.view(tab).window === rig.base.window(of: session))
        let guards = (opener: try await rig.guardEnabled(tab), popup: try await rig.guardEnabled(popup))
        #expect(guards.opener == true && guards.popup == true, "\(guards)")
        // The frames get the guard back shortly after (best effort, the app-side gates meanwhile).
        let deadline = ContinuousClock.now + .seconds(3)
        var frames = try await rig.frameGuards(tab)
        while frames != [true], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            frames = try await rig.frameGuards(tab)
        }
        #expect(frames == [true], "the frame's guard is back after the hide")
        #expect(!NativePopupSuppression.hasRevealedGuardScript(rig.base.view(tab)))
        _ = try await rig.engine.navigate(tab, to: .url(rig.base.server.url("reveal-input.html?after=1")), timeout: .seconds(30))
        let afterHide = (main: try await rig.guardEnabled(tab), frames: try await rig.frameGuards(tab))
        #expect(afterHide.main == true && afterHide.frames == [true], "a document after the hide has the guard: \(afterHide)")
        await rig.stop()
    }

    // MARK: The human lease (ofs-ml8.4)

    @Test("the human lease: an action waits briefly for the hand-back, then is refused; a hand-back during the wait lets it land once; a call that bound the hand-back limit waits up to it and reports the wait",
          .runLimit(.minutes(2)), .runsAlone)
    func humanLease() async throws {
        let rig = try await rig("reveal-lease")
        let session = try await rig.base.session()
        _ = try await rig.engine.pinInputRoute(.spi, treatingAsMissing: [], for: session)
        try rig.engine.session(session).humanLeaseWait = .milliseconds(400)
        let tab = try await rig.base.tab(in: session, page: "handoff.html?s=lease")
        try await rig.base.prepare(tab, sentinel: "sentinel-lease", clicks: 1, scrollY: 0)
        let ref = try await countRef(rig, tab)
        let before = try await rig.base.state(tab)

        let revealed = try await rig.engine.reveal(tab) {}
        rig.panel.show(revealed.content)
        var started = ContinuousClock.now
        await #expect(throws: EngineError.humanActive) { try await rig.engine.perform(.click(.ref(ref)), in: tab, timeout: .seconds(15)) }
        #expect(ContinuousClock.now - started >= .milliseconds(400), "the click waited the lease before its refusal")
        started = ContinuousClock.now
        await #expect(throws: EngineError.humanActive) { try await rig.engine.closeTab(tab) }
        #expect(ContinuousClock.now - started >= .milliseconds(400), "a close waits the lease too")
        #expect(try await rig.base.state(tab).count == before.count, "nothing reached the page")
        rig.checkUnseen("refused after the lease")

        // The person hands the page back while the click waits: it lands, once.
        let click = Task { @MainActor in try await rig.engine.perform(.click(.ref(ref)), in: tab, timeout: .seconds(15)) }
        try await Task.sleep(for: .milliseconds(120))
        #expect(rig.engine.conceal(session))
        let landed = try await click.value
        #expect(landed.route == .spi, "\(landed)")
        #expect(try await rig.base.state(tab).count == String((Int(before.count) ?? -100) + 1), "the click landed once")

        // A credential fill the person approved while the window is open binds its own limit: it waits past the lease for
        // the hand-back, and hears how long.
        let again = try await rig.engine.reveal(tab) {}
        rig.panel.show(again.content)
        let waits = WaitsSeen()
        let script = Task { @MainActor in
            try await PersonHandBack.$limit.withValue(.seconds(10)) {
                try await PersonHandBack.$waited.withValue({ waited in Task { @MainActor in waits.seen.append(waited) } }) {
                    try await rig.engine.evaluate("return 7", arguments: [:], world: .page, in: tab, timeout: .seconds(10))
                }
            }
        }
        try await Task.sleep(for: .milliseconds(900))
        #expect(rig.engine.conceal(session), "the person hands back after the lease would have run out")
        let value = try await script.value
        #expect("\(value)".contains("7"), "\(value)")
        try await Task.sleep(for: .milliseconds(50))
        #expect(waits.seen.count == 1 && (waits.seen.first ?? .zero) >= .milliseconds(800), "\(waits.seen)")

        // Past its own limit it is refused as any action is.
        let third = try await rig.engine.reveal(tab) {}
        rig.panel.show(third.content)
        started = ContinuousClock.now
        await #expect(throws: EngineError.humanActive) {
            try await PersonHandBack.$limit.withValue(.milliseconds(600)) {
                _ = try await rig.engine.evaluate("return 1", arguments: [:], world: .page, in: tab, timeout: .seconds(10))
            }
        }
        #expect(ContinuousClock.now - started >= .milliseconds(600))
        await rig.stop()
    }

    @MainActor
    final class WaitsSeen {
        var seen: [Duration] = []
    }

    // MARK: The person shows another tab (ofs-ml8.4)

    @Test("the person shows another tab while revealed: a hidden tab is brought live into the window with its page kept, a live one is reordered to the front, the agent cannot reach it, and after the hand-back both go back parked",
          .runLimit(.minutes(2)), .runsAlone)
    func personShowsAnotherTab() async throws {
        let rig = try await rig("reveal-show-tab")
        let session = try await rig.base.session()
        let first = try await rig.base.tab(in: session, page: "handoff.html?s=first")
        let second = try await rig.base.tab(in: session, page: "handoff.html?s=second")
        try await rig.base.prepare(second, sentinel: "sentinel-second", clicks: 2, scrollY: 600)
        let secondBefore = try await rig.base.state(second)
        let commits = rig.base.page(second).mainFrameCommits
        #expect(try await rig.engine.hostingMode(ofTab: second) == .hidden)
        await #expect(throws: EngineError.self) { try await rig.engine.showRevealedTab(second) }
        #expect(rig.engine.revealedTabs(of: session).isEmpty, "no list while not revealed")

        let revealed = try await rig.engine.reveal(first) {}
        rig.panel.show(revealed.content)
        var tabs = rig.engine.revealedTabs(of: session)
        #expect(tabs.map(\.tab) == [first, second])
        #expect(tabs.first?.isLive == true && tabs.first?.isShown == true && tabs.last?.isLive == false && tabs.last?.isShown == false)

        // A hidden tab: brought live in place into the person's window, its page kept, its guard off.
        let report = try await rig.engine.showRevealedTab(second)
        #expect(report?.from == .hidden && report?.to == .live, "\(String(describing: report))")
        let secondView = rig.base.view(second)
        #expect(secondView.window === rig.panel.window && rig.base.page(second).isShownInSessionWindow)
        #expect(NativePopupSuppression.isRevealed(secondView) && !NativePopupSuppression.isHidden(secondView))
        #expect(try await rig.guardEnabled(second) == false, "the guard is off in the shown tab")
        let secondShown = try await rig.base.state(second)
        #expect(secondShown.isSamePage(as: secondBefore) && secondShown.count == secondBefore.count, "\(secondShown) vs \(secondBefore)")
        #expect(rig.base.page(second).mainFrameCommits == commits, "no navigation or reload")
        #expect(rig.engine.revealedAddress(of: session) == secondView.url && revealed.address() == secondView.url,
                "the window's address follows the page in front")
        tabs = rig.engine.revealedTabs(of: session)
        #expect(tabs.allSatisfy(\.isLive) && tabs.last?.isShown == true && tabs.first?.isShown == false)
        rig.checkUnseen("a hidden tab shown")

        // A live tab: a reorder, no switch.
        #expect(try await rig.engine.showRevealedTab(first) == nil)
        #expect(rig.base.page(first).isShownInSessionWindow && !rig.base.page(second).isShownInSessionWindow)
        #expect(rig.base.view(first).window === rig.panel.window && secondView.window === rig.panel.window)
        #expect(revealed.address() == rig.base.view(first).url)

        // The agent's actions in either are still the person's to refuse.
        await #expect(throws: EngineError.humanActive) {
            _ = try await rig.engine.evaluate("return 1", arguments: [:], world: .page, in: second, timeout: .seconds(10))
        }
        rig.checkUnseen("a live tab reordered")

        // The hand-back takes both pages back to the parked window; the tab the person brought live stays live.
        #expect(rig.engine.conceal(session))
        let parked = try #require(rig.base.window(of: session))
        #expect(secondView.window === parked && rig.base.view(first).window === parked)
        #expect(NativePopupSuppression.isHidden(secondView) && !NativePopupSuppression.isRevealed(secondView))
        #expect(try await rig.guardEnabled(second) == true, "the guard is back on")
        #expect(try await rig.engine.hostingMode(ofTab: second) == .live)
        await #expect(throws: EngineError.self) { try await rig.engine.showRevealedTab(first) }
        #expect(try await rig.base.state(second).isSamePage(as: secondBefore))
        await rig.stop()
    }

    // MARK: The reveal ends with the page

    @Test("the reveal ends when its last page goes: closing the tab and unloading the session each call the end once",
          .runLimit(.minutes(2)), .runsAlone)
    func endsWithThePage() async throws {
        let rig = try await rig("reveal-ends")
        let first = try await rig.base.session()
        let tab = try await rig.base.tab(in: first, page: "handoff.html?s=end-1")
        var ended = 0
        let revealed = try await rig.engine.reveal(tab) { ended += 1 }
        rig.panel.show(revealed.content)
        // An agent's close is refused while the person has the page; the page closing itself (`tabWindowDidClose`) is not.
        await #expect(throws: EngineError.humanActive) { try await rig.engine.closeTab(tab) }
        #expect(ended == 0 && rig.engine.isRevealed(first), "the refused close left the reveal as it was")
        try rig.engine.session(first).closeTab(tab)
        #expect(ended == 1 && !rig.engine.isRevealed(first) && rig.base.window(of: first) == nil)
        #expect(InjectionScope.revealedCount == 0)

        let second = try await rig.base.session()
        let other = try await rig.base.tab(in: second, page: "handoff.html?s=end-2")
        var endedSecond = 0
        let again = try await rig.engine.reveal(other) { endedSecond += 1 }
        rig.panel.show(again.content)
        try await rig.engine.unload(second, depth: .releasePages)
        #expect(endedSecond == 1 && !rig.engine.isRevealed(second) && InjectionScope.revealedCount == 0)
        #expect(ended == 1)
        await rig.stop()
    }

    // MARK: Running calls and new tabs

    @Test("a call that arrives while the reveal moves its page waits for it, then is refused if it would act, nothing reaching the person's window; a read waiting with it runs; after the hide the same click lands",
          .runLimit(.minutes(2)), .runsAlone)
    func callsArrivingDuringTheReveal() async throws {
        let rig = try await rig("reveal-arriving")
        let session = try await rig.base.session()
        _ = try await rig.engine.pinInputRoute(.spi, treatingAsMissing: [], for: session)
        let tab = try await rig.base.tab(in: session, page: "handoff.html?s=arriving")
        try await rig.base.prepare(tab, sentinel: "sentinel-arriving", clicks: 2, scrollY: 0)
        let ref = try await countRef(rig, tab)
        let before = try await rig.base.state(tab)
        let commits = rig.base.page(tab).mainFrameCommits
        let address = rig.base.view(tab).url
        let switches = try rig.engine.session(session).hostingSwitches

        // The tab is hidden, so the reveal switches it live first (about 0.6 s), and page calls into it wait meanwhile.
        let reveal = Task { @MainActor in
            let revealed = try await rig.engine.reveal(tab) {}
            rig.panel.show(revealed.content)
        }
        let moving = ContinuousClock.now + .seconds(5)
        while !switches.isMoving(tab), ContinuousClock.now < moving { await Task.yield() }
        try #require(switches.isMoving(tab), "the reveal began moving the page")
        let click = Task { @MainActor in try await rig.engine.perform(.click(.ref(ref)), in: tab, timeout: .seconds(15)) }
        let script = Task { @MainActor in
            try await rig.engine.evaluate("document.getElementById('counter').click(); return 1", arguments: [:], world: .page, in: tab,
                                          timeout: .seconds(10))
        }
        let navigation = Task { @MainActor in
            try await rig.engine.navigate(tab, to: .url(rig.base.server.url("nav-target.html")), timeout: .seconds(30))
        }
        let read = Task { @MainActor in try await rig.engine.read(tab, as: .text, timeout: .seconds(20)) }
        try await Task.sleep(for: .milliseconds(50))
        if switches.isMoving(tab) {
            #expect(!rig.base.page(tab).hasPageCallRunning, "the calls wait for the reveal, none inside the page")
        }
        try await reveal.value

        func failure<Value>(_ task: Task<Value, any Error>) async -> EngineError? {
            do {
                _ = try await task.value
                return nil
            } catch {
                return error as? EngineError
            }
        }
        #expect(await failure(click) == .humanActive, "the click waited, then was refused")
        #expect(await failure(script) == .humanActive, "the script waited, then was refused")
        #expect(await failure(navigation) == .humanActive, "the navigation waited, then was refused")
        let content = try await read.value
        #expect(!content.body.isEmpty, "the read that waited with them ran")
        let shown = try await rig.base.state(tab)
        #expect(shown.count == before.count && shown.isSamePage(as: before), "nothing reached the page: \(shown) vs \(before)")
        #expect(rig.base.page(tab).mainFrameCommits == commits && rig.base.view(tab).url == address, "no navigation")

        // Calls made while revealed are refused at once the same way; reads run.
        await #expect(throws: EngineError.humanActive) { try await rig.engine.perform(.click(.ref(ref)), in: tab, timeout: .seconds(15)) }
        await #expect(throws: EngineError.humanActive) { try await rig.engine.answerDialog(.dismiss, in: tab) }
        _ = try await rig.engine.screenshot(.viewport, in: tab, timeout: .seconds(20))
        #expect(try await rig.base.state(tab).count == before.count)
        rig.checkUnseen("calls refused while revealed")

        #expect(rig.engine.conceal(session))
        let after = try await rig.engine.perform(.click(.ref(ref)), in: tab, timeout: .seconds(15))
        #expect(after.route == .spi, "\(after)")
        #expect(try await rig.base.state(tab).count == String((Int(before.count) ?? -100) + 1), "the click after the hide landed once")
        await rig.stop()
    }

    @Test("a reveal waits for a running call and refuses after its wait; a session that opens tabs live opens them hidden while revealed",
          .runLimit(.minutes(2)), .runsAlone)
    func callsAndNewTabs() async throws {
        let rig = try await rig("reveal-calls")
        let session = try await rig.base.session()
        let tab = try await rig.base.tab(in: session, page: "handoff.html?s=calls")
        let running = Task { @MainActor in
            try await rig.engine.evaluate("await new Promise(done => setTimeout(done, 1500)); return 1", arguments: [:], in: tab,
                                          timeout: .seconds(10))
        }
        try await Task.sleep(for: .milliseconds(200))
        await #expect(throws: EngineError.self) { _ = try await rig.engine.reveal(tab, callWait: .milliseconds(200)) {} }
        #expect(!rig.engine.isRevealed(session) && rig.base.view(tab).window == nil, "a refused reveal moved nothing")
        let started = ContinuousClock.now
        let revealed = try await rig.engine.reveal(tab, callWait: .seconds(10)) {}
        #expect(ContinuousClock.now - started >= .milliseconds(500), "it waited for the call to end")
        _ = try await running.value
        rig.panel.show(revealed.content)

        // A session-level switch to live before the reveal would open the next tab live; while revealed it opens hidden.
        try rig.engine.session(session).opensTabsLive = true
        let next = try await rig.engine.openTab(in: session)
        #expect(try await rig.engine.hostingMode(ofTab: next) == .hidden && rig.base.view(next).window == nil)
        #expect(rig.base.view(tab).window === rig.panel.window, "the page the person sees stayed")
        rig.checkUnseen("new tab while revealed")
        await rig.stop()
    }

    @Test("a reveal runs onWaiting once when it begins waiting for a running call, whether the wait ends in the reveal or its refusal, and never when no call runs (ofs-2wl)",
          .runLimit(.minutes(2)), .runsAlone)
    func waitingHook() async throws {
        let rig = try await rig("reveal-waiting")
        let session = try await rig.base.session()
        let tab = try await rig.base.tab(in: session, page: "handoff.html?s=waiting")
        #expect(try await rig.engine.hostingMode(ofTab: tab) == .hidden, "the reveal moves the tab, so it waits for its calls")
        let running = Task { @MainActor in
            try await rig.engine.evaluate("await new Promise(done => setTimeout(done, 2500)); return 1", arguments: [:], in: tab,
                                          timeout: .seconds(10))
        }
        let entered = ContinuousClock.now + .seconds(5)
        while !rig.base.page(tab).hasPageCallRunning, ContinuousClock.now < entered { try await Task.sleep(for: .milliseconds(10)) }
        try #require(rig.base.page(tab).hasPageCallRunning, "the call is running in the page")

        // The wait runs out (several passes of the wait's loop): one call, made while nothing was shown, then the refusal
        // the row explains as the agent's step.
        var refusedWaits: [Bool] = []
        let refusal = await #expect(throws: EngineError.self) {
            _ = try await rig.engine.reveal(tab, callWait: .milliseconds(300), onEnd: {},
                                            onWaiting: { refusedWaits.append(rig.engine.isRevealed(session)) })
        }
        #expect(refusedWaits == [false], "once, before anything was shown: \(refusedWaits)")
        #expect(refusal.map(WebKitEngine.isCallWaitRefusal) == true, "\(String(describing: refusal))")
        #expect(rig.base.page(tab).hasPageCallRunning && !rig.engine.isRevealed(session), "the refusal left the call running")

        // The call ends within the wait: one call though the wait lasted many passes, then the reveal.
        var shownWaits: [Bool] = []
        let revealed = try await rig.engine.reveal(tab, callWait: .seconds(10), onEnd: {},
                                                   onWaiting: { shownWaits.append(rig.engine.isRevealed(session)) })
        #expect(shownWaits == [false], "once, before anything was shown: \(shownWaits)")
        _ = try await running.value
        rig.panel.show(revealed.content)
        let again = await #expect(throws: EngineError.self) { _ = try await rig.engine.reveal(tab) {} }
        #expect(again.map(WebKitEngine.isCallWaitRefusal) == false, "a reveal of a shown session is refused otherwise")
        #expect(shownWaits.count == 1)

        // No call running: a reveal that moves two pages (a new hidden tab, and the first, live since its reveal) never
        // calls it.
        #expect(rig.engine.conceal(session))
        let quiet = try await rig.base.tab(in: session, page: "handoff.html?s=quiet")
        #expect(try await rig.engine.hostingMode(ofTab: quiet) == .hidden && rig.base.page(tab).hostingMode == .live)
        var quietWaits = 0
        let next = try await rig.engine.reveal(quiet, callWait: .seconds(10), onEnd: {}, onWaiting: { quietWaits += 1 })
        rig.panel.show(next.content)
        #expect(quietWaits == 0 && rig.engine.isRevealed(session))
        rig.checkUnseen("after the reveals")
        await rig.stop()
    }

    @Test("a reveal of a tab that is live already waits for a call running in it like any other: onWaiting once, then the reveal or the call-wait refusal, the call ending in its own page; with no call running it is unchanged (ofs-23q)",
          .runLimit(.minutes(2)), .runsAlone)
    func liveTabWaits() async throws {
        let rig = try await rig("reveal-live-waiting")
        let session = try await rig.base.session()
        let tab = try await rig.base.tab(in: session, page: "handoff.html?s=livewait")
        // Bring the tab live through a reveal and a hide.
        let first = try await rig.engine.reveal(tab, callWait: .seconds(10), onEnd: {})
        rig.panel.show(first.content)
        #expect(rig.engine.conceal(session))
        #expect(try await rig.engine.hostingMode(ofTab: tab) == .live, "the tab is live before the reveal under test")

        // No call running: unchanged, onWaiting never runs.
        var quietWaits = 0
        let quiet = try await rig.engine.reveal(tab, callWait: .seconds(10), onEnd: {}, onWaiting: { quietWaits += 1 })
        rig.panel.show(quiet.content)
        #expect(quietWaits == 0 && rig.engine.isRevealed(session))
        #expect(rig.engine.conceal(session))

        let running = Task { @MainActor in
            try await rig.engine.evaluate("await new Promise(done => setTimeout(done, 2500)); return 1", arguments: [:], in: tab,
                                          timeout: .seconds(10))
        }
        let entered = ContinuousClock.now + .seconds(5)
        while !rig.base.page(tab).hasPageCallRunning, ContinuousClock.now < entered { try await Task.sleep(for: .milliseconds(10)) }
        try #require(rig.base.page(tab).hasPageCallRunning, "the call is running in the live page")

        var refusedWaits: [Bool] = []
        let refusal = await #expect(throws: EngineError.self) {
            _ = try await rig.engine.reveal(tab, callWait: .milliseconds(300), onEnd: {},
                                            onWaiting: { refusedWaits.append(rig.engine.isRevealed(session)) })
        }
        #expect(refusedWaits == [false], "once, before anything was shown: \(refusedWaits)")
        #expect(refusal.map(WebKitEngine.isCallWaitRefusal) == true, "\(String(describing: refusal))")
        #expect(rig.base.page(tab).hasPageCallRunning && !rig.engine.isRevealed(session), "the refusal left the call running")

        var shownWaits: [Bool] = []
        let revealed = try await rig.engine.reveal(tab, callWait: .seconds(10), onEnd: {},
                                                   onWaiting: { shownWaits.append(rig.engine.isRevealed(session)) })
        #expect(shownWaits == [false], "once, before anything was shown: \(shownWaits)")
        #expect(!rig.base.page(tab).hasPageCallRunning, "the call ended before the page moved")
        let value = try await running.value
        #expect("\(value)".contains("1"), "the call finished in its own page: \(value)")
        rig.panel.show(revealed.content)
        #expect(rig.engine.isRevealed(session))
        rig.checkUnseen("after the live reveals")
        await rig.stop()
    }

    // MARK: File chooser

    @Test("a revealed page's file chooser shows the person a panel and the page gets the chosen file's name and size; hidden, it is held for the agent",
          .runLimit(.minutes(2)), .runsAlone)
    func fileChooser() async throws {
        let rig = try await rig("reveal-file-chooser")
        let file = FileManager.default.temporaryDirectory.appending(path: "offstage-reveal-\(UUID().uuidString).txt")
        try Data("offstage reveal fixture".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let chooser = StandInChooser(answer: [file])
        let previous = TabUIDelegate.fileChooserPresenter
        TabUIDelegate.fileChooserPresenter = chooser
        defer { TabUIDelegate.fileChooserPresenter = previous }

        let session = try await rig.base.session()
        let tab = try await rig.base.tab(in: session, page: "reveal-input.html")
        let delegate = try #require(rig.base.view(tab).uiDelegate as? TabUIDelegate)
        let request = FileChooserRequest(allowsMultipleSelection: false, allowsDirectories: false, acceptedTypes: [])

        // Hidden: held for the agent, the presenter never asked; the page is not answered until the chooser ends.
        var answers: [[URL]?] = []
        delegate.answerFileChooser(request, for: rig.base.view(tab), frame: nil) { answers.append($0) }
        #expect(answers.isEmpty && chooser.requests.isEmpty && delegate.fileChoosers.openChoosers.count == 1)
        #expect(rig.base.page(tab).openFileChoosers == 0, "a held chooser holds no panel")
        delegate.fileChoosers.dismissAll(because: .tabClosed)
        #expect(answers.count == 1 && answers[0] == nil && delegate.refusedFileChoosers == 1)

        // Revealed: the person's panel, held open until they answer.
        let revealed = try await rig.engine.reveal(tab) {}
        rig.panel.show(revealed.content)
        chooser.holds = true
        delegate.answerFileChooser(request, for: rig.base.view(tab), frame: nil) { answers.append($0) }
        #expect(chooser.requests.count == 1 && answers.count == 1, "the panel is open")
        #expect(rig.base.page(tab).openFileChoosers == 1 && delegate.shownFileChoosers == 1)
        chooser.release()
        #expect(answers.count == 2 && answers[1] == [file] && rig.base.page(tab).openFileChoosers == 0)
        #expect(delegate.refusedFileChoosers == 1, "nothing more was refused")

        // The page's own file input, clicked in the revealed page: the chosen file's name and size reach it.
        chooser.holds = false
        _ = try await rig.base.script("document.getElementById('file').click(); return true", in: tab)
        let deadline = ContinuousClock.now + .seconds(5)
        var chosen = try await rig.mirrored("file", in: tab)
        while chosen == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            chosen = try await rig.mirrored("file", in: tab)
        }
        print("REVEAL-MEASURE file input in a revealed page: \(chosen ?? "no change event") after \(chooser.requests.count) panel requests")
        let fields = try JSONSerialization.jsonObject(with: Data((chosen ?? "{}").utf8)) as? [String: Any]
        #expect(fields?["name"] as? String == file.lastPathComponent && fields?["size"] as? Int == 23, "\(chosen ?? "nil")")

        // Hidden again: held, not shown.
        rig.engine.conceal(session)
        delegate.answerFileChooser(request, for: rig.base.view(tab), frame: nil) { answers.append($0) }
        #expect(answers.count == 2 && delegate.fileChoosers.openChoosers.count == 1)
        delegate.fileChoosers.dismissAll(because: .tabClosed)
        #expect(answers.count == 3 && answers[2] == nil && delegate.refusedFileChoosers == 2)
        #expect(chooser.requests.count == 2, "the presenter was asked only while revealed")
        rig.checkUnseen("file chooser")
        await rig.stop()
    }
}
