import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Going live on demand (ofs-57v.15; docs/architecture.md, "Going live on demand") on the loopback fixture
/// `frame-callbacks.html`, whose code input ("Security digits", aria-label "Enter code") is added only from one kind of
/// callback. With `goesLiveOnDemand` on (the app's setting), a hidden tab whose page waits on rendering goes live in place
/// when a read, a condition wait, an action whose target is missing or a settle finds the wait, and a page on a listed host
/// goes live as it loads; the read, wait, action or settle then sees the input with no wait call, the session's next notices
/// say the tab went live, and `automaticSwitches` lists the switch with its cause. A page with no frame dependency stays
/// hidden. A tab live on demand goes back to hidden, in place, with its live popups, when it loads a page on another host
/// that is not listed. An action carrying a secret is never tried again live, and nothing moves while the person has the
/// session's window open.
///
/// Safety: every test orders a parked window in (the session window, alpha 0, off every display, never key) and runs
/// alone; a sentinel samples this process's on-screen windows every 10 ms (`HostingModeRig`), and each step checks that no
/// window is on screen or key and the process never became active.
@MainActor
@Suite("Going live on demand", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct LiveOnDemandTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    private static func onDemand(_ engine: WebKitEngine) {
        engine.goesLiveOnDemand = true
    }

    private static func hasInput(_ rig: HostingModeRig) async throws -> Bool {
        try await rig.page("return !!document.querySelector('input[name=otc]')") as? Bool == true
    }

    /// Polls the page until the input is there or `wait` passes; whether it came.
    private static func inputArrives(_ rig: HostingModeRig, within wait: Duration) async throws -> Bool {
        let started = ContinuousClock.now
        repeat {
            if try await hasInput(rig) { return true }
            try await Task.sleep(for: .milliseconds(100))
        } while ContinuousClock.now - started < wait
        return false
    }

    /// The session's notices that say a tab went live, taking every notice.
    private static func wentLive(_ rig: HostingModeRig) async throws -> [LiveOnDemand] {
        try await rig.engine.takePageNotices(in: rig.session).events.compactMap { if case .wentLive(let live) = $0 { live } else { nil } }
    }

    private static func switches(_ rig: HostingModeRig) throws -> [HostingSwitchReport] {
        try rig.engine.session(rig.session).automaticSwitches
    }

    /// The rig's engine with `localhost` listed as a stalling host, so a page there goes live as it loads and a page on
    /// `127.0.0.1` (the fixture server's own address) is on another host.
    private static func listingLocalhost(_ engine: WebKitEngine) {
        engine.goesLiveOnDemand = true
        engine.stallingHosts = StallingHosts(entries: [.init(host: "localhost", why: "the test's listed host")])
    }

    /// The fixture page at `page` on `localhost`, the listed host.
    private static func listed(_ rig: HostingModeRig, _ page: String) throws -> URL {
        try #require(URL(string: "http://localhost:\(rig.server.port)/\(page)"))
    }

    private static func mode(_ rig: HostingModeRig, _ tab: TabID) async throws -> HostingMode {
        try await rig.engine.hostingMode(ofTab: tab)
    }

    /// Opens a popup from `opener`'s page by a page script (which carries a user gesture) and returns its tab once its
    /// first page has loaded.
    private static func openPopup(_ rig: HostingModeRig, from opener: TabID, to address: URL) async throws -> TabID {
        let before = Set(try await rig.engine.tabs(in: rig.session).map(\.tab))
        _ = try await rig.engine.evaluate("window.open(address); return null", arguments: ["address": .string(address.absoluteString)],
                                          world: .page, in: opener, timeout: .seconds(10))
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if let popup = try await rig.engine.tabs(in: rig.session).map(\.tab).first(where: { !before.contains($0) }) {
                let view = try rig.engine.webView(of: popup)
                while view.url != address || view.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
                #expect(view.url == address && !view.isLoading, "the popup's page did not load: \(view.url?.absoluteString ?? "nil")")
                return popup
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw EngineError.timedOut(operation: "waiting for the popup")
    }

    @Test("a read: a page whose input comes from requestAnimationFrame goes live in place and the read finds the input; a timer page stays hidden",
          .runLimit(.minutes(2)), .runsAlone)
    func read() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-read", firstPage: "frame-callbacks.html?variant=timer",
                                                configure: Self.onDemand)
        // No frame dependency: the read finds the input in the hidden tab, and nothing switches.
        #expect(try await Self.inputArrives(rig, within: .seconds(2)), "the timer page's input never came")
        let plain = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        #expect(plain.body.contains("Security digits") && plain.renderingWait == nil, "\(plain)")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden, "a page with no frame dependency went live")
        #expect(try Self.switches(rig).isEmpty)
        #expect(try await Self.wentLive(rig).isEmpty)

        try await rig.navigate("frame-callbacks.html?variant=raf")
        #expect(try await Self.hasInput(rig) == false, "the input came in a hidden tab")
        let started = ContinuousClock.now
        let content = try await rig.engine.read(rig.tab, as: .snapshot, timeout: .seconds(15))
        let took = ContinuousClock.now - started
        #expect(content.snapshot?.lines.contains { $0.role == "textbox" && $0.name == "Enter code" && $0.ref != nil } == true,
                "the read lacks the input: \(content.body)")
        #expect(content.renderingWait == nil, "a live read reports no rendering wait: \(String(describing: content.renderingWait))")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live, "the tab did not go live")
        let notices = try await Self.wentLive(rig)
        #expect(notices.count == 1 && notices.first?.trigger == .read && notices.first?.tab == rig.tab, "\(notices)")
        #expect(notices.first?.cause == .renderingWait(RenderingWait(framesAsked: 1, heldAnimations: 0)), "\(notices)")
        let kept = try Self.switches(rig)
        #expect(kept.count == 1 && kept.first?.method == .inPlace && kept.first?.to == .live, "\(kept)")
        #expect(kept.first?.reason?.hasPrefix("live on demand (read): the hidden page asked for 1 animation frame, which a hidden tab never runs") == true,
                "\(String(describing: kept.first?.reason))")
        #expect(try rig.engine.tab(rig.tab).liveOnDemand != nil)
        print("LIVE-ON-DEMAND read took=\(took) switch=\(kept.first?.elapsedMilliseconds ?? -1) ms fps=\(kept.first?.framesPerSecond ?? -1)")
        rig.checkUnseen("read")
        await rig.stop()
    }

    @Test("an action whose role target is missing: the tab goes live in place and the fill finds the input, with no read or wait first",
          .runLimit(.minutes(2)), .runsAlone)
    func action() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-action", firstPage: "frame-callbacks.html?variant=animationend",
                                                configure: Self.onDemand)
        #expect(try await Self.hasInput(rig) == false, "the input came in a hidden tab")
        let outcome = try await rig.engine.perform(.fill(.role("textbox", name: "Enter code"), text: "246810", replacing: true),
                                                   in: rig.tab, timeout: .seconds(15))
        #expect(outcome.resolvedTarget != nil, "\(outcome)")
        #expect(try await rig.page("return document.querySelector('input[name=otc]').value") as? String == "246810")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)
        let notices = try await Self.wentLive(rig)
        #expect(notices.map(\.trigger) == [.action], "\(notices)")
        #expect(notices.first?.cause == .renderingWait(RenderingWait(framesAsked: 0, heldAnimations: 1)), "\(notices)")
        // A target that is not on the page at all, once live, is still not found.
        await #expect(throws: EngineError.self) {
            try await rig.engine.perform(.click(.role("button", name: "No such button")), in: rig.tab, timeout: .seconds(5))
        }
        rig.checkUnseen("action")
        await rig.stop()
    }

    @Test("a condition wait: the tab goes live in place and the wait is met long before its timeout",
          .runLimit(.minutes(2)), .runsAlone)
    func wait() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-wait", firstPage: "frame-callbacks.html?variant=raf-after-fetch",
                                                configure: Self.onDemand)
        let outcome = try await rig.engine.waitForCondition(PageCondition(text: "Security digits"), in: rig.tab, timeout: .seconds(10))
        #expect(outcome.end == .met && outcome.elapsed < .seconds(4) && outcome.renderingWait == nil, "\(outcome)")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)
        #expect(try await Self.wentLive(rig).map(\.trigger) == [.wait])
        print("LIVE-ON-DEMAND wait met after \(outcome.elapsed)")
        rig.checkUnseen("wait")
        await rig.stop()
    }

    @Test("a settle: a wait that ends on a page holding a script animation takes the tab live in place and settles it again",
          .runLimit(.minutes(2)), .runsAlone)
    func settle() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-settle", firstPage: "frame-callbacks.html?variant=waapi",
                                                configure: Self.onDemand)
        let outcome = try await rig.engine.waitForSettle(in: rig.tab, .decided)
        #expect(outcome.isSettled && outcome.renderingWait == nil, "\(outcome)")
        #expect(outcome.request == .decided)
        #expect(try await Self.hasInput(rig), "the input is not there after the settle")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)
        #expect(try await Self.wentLive(rig).map(\.trigger) == [.settle])
        // A snapshot of the signals (a zero cap) reads nothing and switches nothing.
        let plain = try await HostingModeRig.open(.hidden, label: "live-on-demand-snapshot", firstPage: "frame-callbacks.html?variant=raf",
                                                  configure: Self.onDemand)
        _ = try await plain.engine.waitForSettle(in: plain.tab, .snapshot())
        #expect(try await plain.engine.hostingMode(ofTab: plain.tab) == .hidden)
        print("LIVE-ON-DEMAND settle took \(outcome.elapsed)")
        rig.checkUnseen("settle")
        plain.checkUnseen("snapshot")
        // The live rig first: each rig's stop checks that no host window is left.
        await rig.stop()
        await plain.stop()
    }

    @Test("a listed host goes live as it loads, with no read, and a page on another host takes the tab back to hidden in place",
          .runLimit(.minutes(2)), .runsAlone)
    func listedHost() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-host", firstPage: "frame-callbacks.html?variant=timer",
                                                configure: Self.listingLocalhost)
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden, "127.0.0.1 is not listed")
        _ = try await rig.engine.navigate(rig.tab, to: .url(try #require(URL(string: "http://localhost:\(rig.server.port)/frame-callbacks.html?variant=raf"))),
                                          timeout: .seconds(30))
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live, "the listed host did not take the tab live on load")
        #expect(try await Self.inputArrives(rig, within: .seconds(2)), "the page did not render once live")
        let notices = try await Self.wentLive(rig)
        #expect(notices.map(\.trigger) == [.load] && notices.first?.cause == .stallingHost("localhost"), "\(notices)")
        let loaded = try Self.switches(rig)
        #expect(loaded.last?.reason?.hasPrefix("live on demand (load): localhost is listed") == true, "\(loaded)")
        // Another document on the same listed host keeps it live.
        _ = try await rig.engine.navigate(rig.tab, to: .url(try #require(URL(string: "http://localhost:\(rig.server.port)/frame-callbacks.html?variant=timer"))),
                                          timeout: .seconds(30))
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)

        // A page on a host that is not listed: back to hidden in place at the end of the navigation, no reload.
        try await rig.navigate("frame-callbacks.html?variant=timer")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden, "the tab stayed live on an unlisted host")
        let back = try #require(try Self.switches(rig).last)
        #expect(back.from == .live && back.to == .hidden && back.method == .inPlace && back.reason == WebKitSession.backToHiddenReason, "\(back)")
        #expect(try rig.engine.tab(rig.tab).replacedViews == 0, "the view was replaced")
        #expect(try rig.engine.tab(rig.tab).liveOnDemand == nil)
        // The page there reports hidden again.
        var visibility = ""
        for _ in 0..<20 {
            visibility = try await rig.page("return document.visibilityState") as? String ?? "?"
            if visibility == "hidden" { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(visibility == "hidden")
        // A frame wait there takes it live again, by the read.
        try await rig.navigate("frame-callbacks.html?variant=raf")
        let read = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        #expect(read.body.contains("Security digits") && read.renderingWait == nil, "\(read)")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)
        rig.checkUnseen("listed host")
        await rig.stop()
    }

    @Test("a switch that cannot be made: the read keeps the rendering wait and says why, and the tab stays hidden",
          .runLimit(.minutes(2)), .runsAlone)
    func refused() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-refused", firstPage: "frame-callbacks.html?variant=timer",
                                                configure: Self.onDemand)
        // A second tab, live through the switch, with a script call running: making the first tab live would take it out of
        // the session window, which a running call refuses.
        let other = try await rig.engine.openTab(in: rig.session)
        _ = try await rig.engine.navigate(other, to: .url(rig.server.url("frame-callbacks.html?variant=timer")), timeout: .seconds(30))
        _ = try await rig.engine.switchHosting(.live, ofTab: other)
        let engine = rig.engine
        let running = Task { @MainActor in
            try await engine.evaluate("await new Promise(done => setTimeout(done, 5000)); return 1", arguments: [:], world: .page,
                                      in: other, timeout: .seconds(10))
        }
        try await Task.sleep(for: .milliseconds(300))
        try await rig.navigate("frame-callbacks.html?variant=raf")
        let read = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        #expect(read.renderingWait?.framesAsked == 1, "\(read)")
        #expect(read.renderingWait?.stayedHiddenBecause?.contains("has a call running") == true,
                "\(String(describing: read.renderingWait?.stayedHiddenBecause))")
        #expect(!read.body.contains("Security digits"))
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden)
        #expect(try await Self.wentLive(rig).isEmpty)
        _ = try? await running.value
        rig.checkUnseen("refused")
        await rig.stop()
    }

    @Test("an action that carries a secret is never tried again live: its missing target stays not found, the tab stays hidden and no notice says it went live",
          .runLimit(.minutes(2)), .runsAlone)
    func secretAction() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-secret", firstPage: "frame-callbacks.html?variant=animationend",
                                                configure: Self.onDemand)
        #expect(try await Self.hasInput(rig) == false, "the input came in a hidden tab")
        // A stand-in, never a real credential.
        let secret = "fx-Stand-in-2468"
        do throws(EngineError) {
            let outcome = try await rig.engine.perform(.fill(.role("textbox", name: "Enter code"), text: secret, replacing: true),
                                                       sensitivity: .carriesSecret, in: rig.tab, timeout: .seconds(10))
            Issue.record("a fill carrying a secret was tried again after the tab went live: \(outcome)")
        } catch .targetNotFound(let miss) {
            #expect(miss.locator == .role("textbox", name: "Enter code", exact: false) && miss.renderingWait == nil, "\(miss)")
        } catch {
            Issue.record("the fill failed otherwise: \(error)")
        }
        // The page does wait on rendering (the held animation), so only the secret kept the tab hidden.
        let session = try rig.engine.session(rig.session)
        let wait = await session.renderingWaitAsCall(of: try rig.engine.tab(rig.tab))
        #expect(wait?.heldAnimations == 1, "\(String(describing: wait))")
        #expect(try await Self.mode(rig, rig.tab) == .hidden, "a fill carrying a secret took the tab live")
        #expect(try rig.engine.tab(rig.tab).liveOnDemand == nil)
        let kept = try Self.switches(rig)
        #expect(kept.isEmpty, "\(kept)")
        #expect(try await Self.wentLive(rig).isEmpty)
        #expect(try await Self.hasInput(rig) == false, "the input came, so the page rendered")
        rig.checkUnseen("secret action")
        await rig.stop()
    }

    @Test("while the person has the session's window open nothing moves: a read keeps the rendering wait and says why, and a tab live on demand stays in their window on a page on another host",
          .runLimit(.minutes(2)), .runsAlone)
    func revealed() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-revealed", firstPage: "frame-callbacks.html?variant=timer",
                                                configure: Self.listingLocalhost)
        // A second tab goes live on demand on the listed host; the first waits on a frame, hidden, on 127.0.0.1.
        let shown = try await rig.engine.openTab(in: rig.session)
        _ = try await rig.engine.navigate(shown, to: .url(try Self.listed(rig, "frame-callbacks.html?variant=timer")), timeout: .seconds(30))
        #expect(try await Self.mode(rig, shown) == .live, "the listed host did not take the second tab live on load")
        #expect(try await Self.wentLive(rig).map(\.tab) == [shown])
        try await rig.navigate("frame-callbacks.html?variant=raf")
        #expect(try await Self.hasInput(rig) == false, "the input came in a hidden tab")
        let before = try Self.switches(rig).count

        // The person opens the session's window on the second tab. The stage is lent to no window here, so the revealed
        // pages are in no window at all and nothing can reach a display.
        let revealed = try await rig.engine.reveal(shown) {}
        #expect(rig.engine.isRevealed(rig.session))
        let read = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        #expect(read.renderingWait?.framesAsked == 1, "\(read)")
        #expect(read.renderingWait?.stayedHiddenBecause?.contains("the person has this session's window open") == true,
                "\(String(describing: read.renderingWait?.stayedHiddenBecause))")
        #expect(!read.body.contains("Security digits"))
        #expect(try await Self.mode(rig, rig.tab) == .hidden, "a read moved a tab while the person had the window open")

        // The person follows a link in their window to a page on another host, which is not listed: the tab live on demand
        // would go back to hidden at once with no call running, but it stays in their window.
        let view = try rig.engine.webView(of: shown)
        let elsewhere = rig.server.url("frame-callbacks.html?variant=timer")
        view.load(URLRequest(url: elsewhere))
        let deadline = ContinuousClock.now + .seconds(30)
        while view.url != elsewhere || view.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(view.url == elsewhere && !view.isLoading, "the person's load did not finish: \(view.url?.absoluteString ?? "nil")")
        var modes: Set<HostingMode> = []
        for _ in 0..<30 {
            modes.insert(try await Self.mode(rig, shown))
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(modes == [.live], "the tab left the person's window: \(modes)")
        #expect(view.superview === revealed.content, "the page is not on the stage lent to the person's window")
        let kept = try Self.switches(rig)
        #expect(kept.count == before, "a switch was made while the person had the window open: \(kept.dropFirst(before))")
        #expect(try await Self.wentLive(rig).isEmpty)
        #expect(rig.engine.conceal(rig.session))
        rig.checkUnseen("revealed")
        await rig.stop()
    }

    @Test("a tab live on demand takes its live popups back to hidden with it, in place, once no call into any of them runs",
          .runLimit(.minutes(2)), .runsAlone)
    func popups() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-popups", firstPage: "frame-callbacks.html?variant=timer",
                                                configure: Self.listingLocalhost)
        let listedPage = try Self.listed(rig, "frame-callbacks.html?variant=timer")
        let isBackToHidden = { (report: HostingSwitchReport) in report.reason == WebKitSession.backToHiddenReason }

        // No call running: the page on 127.0.0.1 takes the opener and its popup back to hidden at the navigation's end.
        _ = try await rig.engine.navigate(rig.tab, to: .url(listedPage), timeout: .seconds(30))
        #expect(try await Self.mode(rig, rig.tab) == .live, "the listed host did not take the tab live on load")
        let first = try await Self.openPopup(rig, from: rig.tab, to: listedPage)
        #expect(try await Self.mode(rig, first) == .live, "a live page's popup opened hidden")
        #expect(try rig.engine.tab(first).liveOnDemand == nil, "the popup is live with its opener, not on demand")
        try await rig.navigate("frame-callbacks.html?variant=timer")
        #expect(try await Self.mode(rig, rig.tab) == .hidden, "the opener stayed live on an unlisted host")
        #expect(try await Self.mode(rig, first) == .hidden, "the popup stayed live when its opener went back to hidden")
        let back = try Self.switches(rig).filter(isBackToHidden)
        #expect(back.count == 2 && Set(back.map(\.tab)) == [rig.tab, first], "\(back)")
        #expect(back.allSatisfy { $0.from == .live && $0.to == .hidden && $0.method == .inPlace && !$0.willSuspend }, "\(back)")
        #expect(try rig.engine.tab(rig.tab).replacedViews == 0, "the opener's view was replaced")
        #expect(try rig.engine.tab(first).replacedViews == 0, "the popup's view was replaced")

        // A call running in the popup holds the return back, and its end makes it.
        _ = try await rig.engine.navigate(rig.tab, to: .url(listedPage), timeout: .seconds(30))
        #expect(try await Self.mode(rig, rig.tab) == .live, "the listed host did not take the tab live on load again")
        let second = try await Self.openPopup(rig, from: rig.tab, to: listedPage)
        #expect(try await Self.mode(rig, second) == .live)
        #expect(try await Self.mode(rig, first) == .hidden, "the earlier popup came back live")
        let engine = rig.engine
        let running = Task { @MainActor in
            try await engine.evaluate("await new Promise(done => setTimeout(done, 2000)); return 1", arguments: [:], world: .page,
                                      in: second, timeout: .seconds(10))
        }
        try await Task.sleep(for: .milliseconds(300))
        try await rig.navigate("frame-callbacks.html?variant=timer")
        #expect(try await Self.mode(rig, rig.tab) == .live, "the opener left the session window while its popup had a call running")
        #expect(try await Self.mode(rig, second) == .live, "the popup left the session window during its own call")
        #expect(try rig.engine.tab(rig.tab).pendingHostingChange == .returnToHidden)
        #expect(try await running.value == .number(1))
        #expect(try await Self.mode(rig, rig.tab) == .hidden, "the opener stayed live after its popup's call ended")
        #expect(try await Self.mode(rig, second) == .hidden, "the popup stayed live after its call ended")
        let backAgain = try Self.switches(rig).filter(isBackToHidden).dropFirst(2)
        #expect(backAgain.count == 2 && Set(backAgain.map(\.tab)) == [rig.tab, second], "\(backAgain)")
        rig.checkUnseen("popups")
        await rig.stop()
    }
}
