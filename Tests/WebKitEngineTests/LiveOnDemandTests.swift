import AppKit
import Credentials
import FixtureCredentials
import Foundation
@testable import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Going live on demand (ofs-57v.15, ofs-24d; docs/architecture.md, "Going live on demand") on the loopback fixture
/// `frame-callbacks.html`, whose code input ("Security digits", aria-label "Enter code") is added only from one kind of
/// callback. With `goesLiveOnDemand` on (the app's setting), a hidden tab whose page waits on rendering goes live in place
/// only when something is missing or at stake: an action whose target is missing or not ready (tried again live), a
/// condition wait still unmet (it goes on live), a settle that reached its cap (settled again live), a screenshot (captured live) and an action
/// that fills a secret (it acts once, live); a page on a listed host goes live as it loads. A read, and a settle that
/// settled, leave it hidden, the read carrying the wait. The session's next notices say the tab went live, and
/// `automaticSwitches` lists the switch with its cause. A page with no frame dependency stays hidden throughout. A tab live
/// on demand goes back to hidden, in place, with its live popups, when it loads a page on another host that is not listed.
/// An action carrying a secret is never tried again, and nothing moves while the person has the session's window open.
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

    @Test("a read never takes the tab live: the requestAnimationFrame page reads hidden with the rendering wait, and a click by role then takes it live and lands; a timer page stays hidden throughout",
          .runLimit(.minutes(2)), .runsAlone)
    func read() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-read", firstPage: "frame-callbacks.html?variant=timer",
                                                configure: Self.onDemand)
        // No frame dependency: the read finds the input in the hidden tab, with no wait, and nothing switches.
        #expect(try await Self.inputArrives(rig, within: .seconds(2)), "the timer page's input never came")
        let plain = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        #expect(plain.body.contains("Security digits") && plain.renderingWait == nil, "\(plain)")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden, "a page with no frame dependency went live")
        #expect(try Self.switches(rig).isEmpty)
        #expect(try await Self.wentLive(rig).isEmpty)

        // The acceptance page of ofs-57v.15: its form is added only from requestAnimationFrame. A read alone reports the wait
        // and leaves the tab hidden, the input missing; reading again changes nothing.
        try await rig.navigate("frame-callbacks.html?variant=raf")
        #expect(try await Self.hasInput(rig) == false, "the input came in a hidden tab")
        for mode in [ReadMode.snapshot, .text] {
            let content = try await rig.engine.read(rig.tab, as: mode, timeout: .seconds(15))
            #expect(!content.body.contains("Security digits"), "\(mode): the read has the input: \(content.body)")
            #expect(content.renderingWait == RenderingWait(framesAsked: 1, heldAnimations: 0, goesLiveOnDemand: true, screenshotGoesLive: true),
                    "\(mode): \(String(describing: content.renderingWait))")
            #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden, "\(mode): a read took the tab live")
            // The read's reply line says what takes the tab live.
            let line = content.renderingWait.map(RenderingWaitReply.line(for:)) ?? ""
            #expect(line.hasPrefix("rendering: this tab is hidden, and its page asked for 1 animation frame, which a hidden tab never runs")
                    && line.hasSuffix("an action on something missing or not ready, a wait for it or a screenshot takes the tab live in place"),
                    "\(line)")
        }
        // An engine that does not render for screenshots: the read leaves the screenshot out of what takes the tab live.
        rig.engine.rendersForScreenshots = false
        let noShots = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        #expect(noShots.renderingWait == RenderingWait(framesAsked: 1, heldAnimations: 0, goesLiveOnDemand: true),
                "\(String(describing: noShots.renderingWait))")
        #expect(noShots.renderingWait.map(RenderingWaitReply.line(for:))?.hasSuffix("an action on something missing or not ready, or a wait "
                + "for it, takes the tab live in place") == true)
        rig.engine.rendersForScreenshots = true
        #expect(try Self.switches(rig).isEmpty, "a read kept a switch")
        #expect(try await Self.wentLive(rig).isEmpty, "a read queued a notice")
        #expect(try rig.engine.tab(rig.tab).liveOnDemand == nil)

        // A click by role on the missing input: not found hidden, so the tab goes live (the action trigger), the page adds the
        // input, and the click lands on it.
        let started = ContinuousClock.now
        let clicked = try await rig.engine.perform(.click(.role("textbox", name: "Enter code")), in: rig.tab, timeout: .seconds(15))
        let took = ContinuousClock.now - started
        #expect(clicked.resolvedTarget != nil, "\(clicked)")
        #expect(try await rig.page("return document.activeElement?.id ?? null") as? String == "otc", "the click did not land on the input")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live, "the tab did not go live")
        let notices = try await Self.wentLive(rig)
        #expect(notices.count == 1 && notices.first?.trigger == .action && notices.first?.tab == rig.tab, "\(notices)")
        #expect(notices.first?.cause == .renderingWait(RenderingWait(framesAsked: 1, heldAnimations: 0)), "\(notices)")
        let kept = try Self.switches(rig)
        #expect(kept.count == 1 && kept.first?.method == .inPlace && kept.first?.to == .live, "\(kept)")
        #expect(kept.first?.reason?.hasPrefix("live on demand (action): the hidden page asked for 1 animation frame, which a hidden tab never runs") == true,
                "\(String(describing: kept.first?.reason))")
        #expect(try rig.engine.tab(rig.tab).liveOnDemand != nil)
        // Live now: a read has the input and no wait.
        let live = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        #expect(live.body.contains("Security digits") && live.renderingWait == nil, "\(live)")
        print("LIVE-ON-DEMAND click took=\(took) switch=\(kept.first?.elapsedMilliseconds ?? -1) ms fps=\(kept.first?.framesPerSecond ?? -1)")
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

    @Test("a settle that settled leaves the tab hidden whatever the page waits on; one that reached its cap on a page waiting on a frame takes it live and settles it again",
          .runLimit(.minutes(2)), .runsAlone)
    func settle() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-settle", firstPage: "frame-callbacks.html?variant=waapi",
                                                configure: Self.onDemand)
        // The page holds a script animation and is otherwise quiet: the settle settles, reads nothing and switches nothing.
        let settled = try await rig.engine.waitForSettle(in: rig.tab, .decided)
        #expect(settled.isSettled && settled.renderingWait == nil, "\(settled)")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden, "a settle that settled took the tab live")
        #expect(try await Self.hasInput(rig) == false, "the input came in a hidden tab")
        #expect(try Self.switches(rig).isEmpty)
        #expect(try await Self.wentLive(rig).isEmpty)
        // The read after it reports the wait.
        let read = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        #expect(read.renderingWait?.heldAnimations == 1, "\(read)")

        // A page that keeps changing until its first animation frame: hidden, the settle reaches its cap (2 s here), the page
        // waits on a frame, so the tab goes live, the frame stops the changes and adds the input, and the second settle settles.
        try await rig.navigate("frame-callbacks.html?variant=raf-busy")
        var capped = SettleRequest.decided
        capped.cap = .seconds(2)
        let outcome = try await rig.engine.waitForSettle(in: rig.tab, capped)
        #expect(outcome.isSettled && outcome.renderingWait == nil, "\(outcome)")
        #expect(outcome.request == capped)
        #expect(outcome.elapsed >= .seconds(2), "the outcome is not timed from the first wait's start: \(outcome.elapsed)")
        #expect(try await Self.hasInput(rig), "the input is not there after the settle")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)
        let notices = try await Self.wentLive(rig)
        #expect(notices.map(\.trigger) == [.settle] && notices.first?.cause == .renderingWait(RenderingWait(framesAsked: 1, heldAnimations: 0)),
                "\(notices)")
        #expect(try Self.switches(rig).last?.reason?.hasPrefix("live on demand (settle): the hidden page asked for 1 animation frame") == true)

        // A snapshot of the signals (a zero cap) reads nothing and switches nothing.
        let plain = try await HostingModeRig.open(.hidden, label: "live-on-demand-snapshot", firstPage: "frame-callbacks.html?variant=raf-busy",
                                                  configure: Self.onDemand)
        _ = try await plain.engine.waitForSettle(in: plain.tab, .snapshot())
        #expect(try await plain.engine.hostingMode(ofTab: plain.tab) == .hidden)
        print("LIVE-ON-DEMAND capped settle took \(outcome.elapsed)")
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
        // A frame wait there takes it live again, by an action whose target is missing (a read leaves it hidden).
        try await rig.navigate("frame-callbacks.html?variant=raf")
        let read = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        #expect(!read.body.contains("Security digits") && read.renderingWait?.framesAsked == 1, "\(read)")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden)
        _ = try await rig.engine.perform(.fill(.role("textbox", name: "Enter code"), text: "13579", replacing: true), in: rig.tab,
                                         timeout: .seconds(15))
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)
        rig.checkUnseen("listed host")
        await rig.stop()
    }

    @Test("a switch that cannot be made: the action's not-found error keeps the rendering wait and says why, and the tab stays hidden",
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
        do throws(EngineError) {
            let outcome = try await rig.engine.perform(.click(.role("textbox", name: "Enter code")), in: rig.tab, timeout: .seconds(10))
            Issue.record("the click went through on a tab that stayed hidden: \(outcome)")
        } catch .targetNotFound(let miss) {
            #expect(miss.renderingWait?.framesAsked == 1, "\(miss)")
            #expect(miss.renderingWait?.stayedHiddenBecause?.contains("has a call running") == true,
                    "\(String(describing: miss.renderingWait?.stayedHiddenBecause))")
            #expect(miss.renderingWait?.goesLiveOnDemand == false)
        } catch {
            Issue.record("the click failed otherwise: \(error)")
        }
        #expect(try await Self.hasInput(rig) == false)
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden)
        #expect(try await Self.wentLive(rig).isEmpty)
        _ = try? await running.value
        rig.checkUnseen("refused")
        await rig.stop()
    }

    /// The fixture provider's login for `127.0.0.1` (test data, loopback only), the fixture server's own address.
    private static let login = CredentialItemID(rawValue: "fixture/login-a")

    @Test("a secret fill on a page that waits on rendering takes the tab live before it acts, once, and lands: by role on an input added on an animation's end, and at a ref on a page whose input is there but asks for frames",
          .runLimit(.minutes(2)), .runsAlone)
    func credential() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-credential", firstPage: "frame-callbacks.html?variant=animationend",
                                                configure: Self.onDemand)
        let provider = FixtureCredentialProvider()
        #expect(try await Self.hasInput(rig) == false, "the input came in a hidden tab")
        // The provider's fill by role: hidden, the input is not there, and a secret fill is never tried again, so only going
        // live before it acts can find it. It goes live (the credential trigger), the page adds the input, and the fill lands.
        let filled = try await rig.engine.fillSecret(SecretFillRequest(target: .role("textbox", name: "Enter code"), item: Self.login, field: .username),
                                                     from: provider, in: rig.tab, timeout: .seconds(30))
        #expect([ActionOutcome.filledSummary, ActionOutcome.unverifiedFillSummary].contains(filled.summary), "\(filled)")
        #expect(try await rig.page("return document.querySelector('#otc')?.value.length ?? 0") as? Int ?? 0 > 0, "the input holds nothing")
        #expect(try await Self.mode(rig, rig.tab) == .live)
        let notices = try await Self.wentLive(rig)
        #expect(notices.map(\.trigger) == [.credential] && notices.first?.cause == .renderingWait(RenderingWait(framesAsked: 0, heldAnimations: 1)),
                "\(notices)")
        let kept = try Self.switches(rig)
        #expect(kept.count == 1 && kept.first?.method == .inPlace
                && kept.first?.reason?.hasPrefix("live on demand (credential): the hidden page has 1 animation waiting to end") == true, "\(kept)")
        // Each rig's stop checks that no host window is left, so a live rig stops before the next one goes live.
        await rig.stop()

        // An agent's secret fill at a ref: the input is there hidden (a timer adds it), but the page runs a frame loop, so it
        // waits on rendering; the fill goes live first and lands once, live.
        let other = try await HostingModeRig.open(.hidden, label: "live-on-demand-credential-ref", firstPage: "frame-callbacks.html?variant=timer&loop=1",
                                                  configure: Self.onDemand)
        #expect(try await Self.inputArrives(other, within: .seconds(2)), "the timer page's input never came")
        let content = try await other.engine.read(other.tab, as: .snapshot, timeout: .seconds(15))
        #expect((content.renderingWait?.framesAsked ?? 0) >= 1, "\(String(describing: content.renderingWait))")
        let ref = try #require(content.snapshot?.lines.first { $0.role == "textbox" && $0.name == "Enter code" }?.ref, "\(content.body)")
        #expect(try await Self.mode(other, other.tab) == .hidden, "the read took the tab live")
        // A stand-in, never a real credential.
        let secret = "fx-Stand-in-2468"
        let typed = try await other.engine.perform(.fill(.ref(ref), text: secret, replacing: true), sensitivity: .carriesSecret, in: other.tab,
                                                   timeout: .seconds(15))
        #expect([ActionOutcome.filledSummary, ActionOutcome.unverifiedFillSummary].contains(typed.summary), "\(typed)")
        #expect(try await other.page("return document.querySelector('#otc').value") as? String == secret)
        #expect(try await Self.mode(other, other.tab) == .live)
        #expect(try await Self.wentLive(other).map(\.trigger) == [.credential])
        #expect(try await other.page("return __fc.loopFrames") as? Int ?? 0 > 0, "the page's frames never ran")
        await other.stop()

        // A page with no frame dependency: the secret fill stays hidden, with no switch and no notice.
        let plain = try await HostingModeRig.open(.hidden, label: "live-on-demand-credential-plain", firstPage: "frame-callbacks.html?variant=timer",
                                                  configure: Self.onDemand)
        #expect(try await Self.inputArrives(plain, within: .seconds(2)), "the timer page's input never came")
        let hidden = try await plain.engine.fillSecret(SecretFillRequest(target: .role("textbox", name: "Enter code"), item: Self.login, field: .username),
                                                       from: provider, in: plain.tab, timeout: .seconds(30))
        #expect([ActionOutcome.filledSummary, ActionOutcome.unverifiedFillSummary].contains(hidden.summary), "\(hidden)")
        #expect(try await Self.mode(plain, plain.tab) == .hidden, "a secret fill on a page waiting on nothing went live")
        #expect(try Self.switches(plain).isEmpty)
        #expect(try await Self.wentLive(plain).isEmpty)
        plain.checkUnseen("credential, no frames")
        await plain.stop()
    }

    /// A sign-in page whose form is added only from requestAnimationFrame, as a page that renders its next step in a frame.
    static let signInPage = "live-on-demand-sign-in.html"
    static let signInHTML = """
        <!doctype html><meta charset="utf-8"><title>Fixture sign in by frame</title>
        <h1>Sign in</h1><form id="form" onsubmit="return false"></form>
        <script>
        requestAnimationFrame(() => {
          document.getElementById('form').innerHTML = '<label>Email <input name="username" autocomplete="username"></label>'
            + '<label>Password <input type="password" name="password" autocomplete="current-password"></label>'
            + '<button type="submit">Sign in</button>';
        });
        </script>
        """

    @Test("sign_in's form search on a page whose form comes from an animation frame takes the tab live first and finds both fields; the password fill then lands with no second switch",
          .runLimit(.minutes(2)), .runsAlone)
    func credentialSignInForm() async throws {
        FixtureServer.inlinePages.withLock { $0[Self.signInPage] = Self.signInHTML }
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-sign-in", firstPage: Self.signInPage, configure: Self.onDemand)
        #expect(try await rig.page("return document.querySelectorAll('input').length") as? Int == 0, "the form came in a hidden tab")
        let search = try await rig.engine.signInForm(SignInFormRequest(), in: rig.tab, timeout: .seconds(20))
        guard case .found(let form) = search else {
            Issue.record("no form: \(search)")
            await rig.stop()
            return
        }
        #expect(form.username != nil && form.password != nil && form.isMainFrame, "\(form)")
        #expect(try await Self.mode(rig, rig.tab) == .live)
        #expect(try await Self.wentLive(rig).map(\.trigger) == [.credential])
        let password = try #require(form.password)
        let outcome = try await rig.engine.fillSecret(SecretFillRequest(target: .ref(password), item: Self.login, field: .password),
                                                      from: FixtureCredentialProvider(), in: rig.tab, timeout: .seconds(30))
        #expect([ActionOutcome.filledSummary, ActionOutcome.unverifiedFillSummary].contains(outcome.summary), "\(outcome)")
        #expect(try await rig.page("return document.querySelector('input[type=password]').value.length") as? Int ?? 0 > 0)
        let kept = try Self.switches(rig)
        #expect(kept.count == 1, "the fill switched again: \(kept)")
        #expect(try await Self.wentLive(rig).isEmpty)
        rig.checkUnseen("sign-in form")
        await rig.stop()
    }

    @Test("a secret fill is never tried again: its target missing even live, it stays not found with no rendering line, after the one switch it made before acting",
          .runLimit(.minutes(2)), .runsAlone)
    func secretActionNotRetried() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-secret", firstPage: "frame-callbacks.html?variant=animationend",
                                                configure: Self.onDemand)
        // A stand-in, never a real credential.
        let secret = "fx-Stand-in-2468"
        let startsBefore = try rig.engine.tab(rig.tab).secretFills.started
        do throws(EngineError) {
            let outcome = try await rig.engine.perform(.fill(.role("textbox", name: "No such field"), text: secret, replacing: true),
                                                       sensitivity: .carriesSecret, in: rig.tab, timeout: .seconds(10))
            Issue.record("a fill of a field that is not there went through: \(outcome)")
        } catch .targetNotFound(let miss) {
            #expect(miss.locator == .role("textbox", name: "No such field", exact: false) && miss.renderingWait == nil, "\(miss)")
        } catch {
            Issue.record("the fill failed otherwise: \(error)")
        }
        // It went live before acting (the page waited on its animation), and was not tried again: one start of a secret
        // action, one switch, one notice.
        #expect(try rig.engine.tab(rig.tab).secretFills.started == startsBefore + 1, "the secret fill was started again")
        #expect(try await Self.mode(rig, rig.tab) == .live)
        #expect(try await Self.wentLive(rig).map(\.trigger) == [.credential])
        #expect(try Self.switches(rig).count == 1)
        #expect(try await Self.inputArrives(rig, within: .seconds(2)), "the page did not render once live")
        #expect(try await rig.page("return document.querySelector('#otc').value") as? String == "", "something was typed")
        rig.checkUnseen("secret action")
        await rig.stop()
    }

    @Test("a screenshot of a page that waits on rendering takes the tab live first and captures it live; a page waiting on nothing is captured hidden",
          .runLimit(.minutes(2)), .runsAlone)
    func screenshot() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-screenshot", firstPage: "frame-callbacks.html?variant=timer",
                                                configure: Self.onDemand)
        #expect(try await Self.inputArrives(rig, within: .seconds(2)), "the timer page's input never came")
        let hidden = try await rig.engine.screenshot(.viewport, in: rig.tab, timeout: .seconds(20))
        #expect(hidden.hosting == .hidden && hidden.rendering == nil, "\(hidden.hosting)")
        #expect(try Self.switches(rig).isEmpty)
        #expect(try await Self.wentLive(rig).isEmpty)

        try await rig.navigate("frame-callbacks.html?variant=raf")
        #expect(try await Self.hasInput(rig) == false, "the input came in a hidden tab")
        let shot = try await rig.engine.screenshot(.viewport, in: rig.tab, timeout: .seconds(20))
        #expect(shot.hosting == .live && shot.rendering == nil && !shot.png.isEmpty, "\(shot.hosting) \(String(describing: shot.rendering))")
        #expect(try await Self.hasInput(rig), "the page did not render before the capture")
        #expect(try await Self.mode(rig, rig.tab) == .live, "the screenshot's switch did not stay")
        let notices = try await Self.wentLive(rig)
        #expect(notices.map(\.trigger) == [.screenshot] && notices.first?.cause == .renderingWait(RenderingWait(framesAsked: 1, heldAnimations: 0)),
                "\(notices)")
        let kept = try Self.switches(rig)
        #expect(kept.count == 1 && kept.first?.reason?.hasPrefix("live on demand (screenshot): the hidden page asked for 1 animation frame") == true,
                "\(kept)")
        rig.checkUnseen("screenshot")
        await rig.stop()
    }

    @Test("an ordinary action whose target is there but not ready until a frame runs (disabled, covered) takes the tab live in place and is tried once more; a not-ready target on a page waiting on nothing fails hidden",
          .runLimit(.minutes(2)), .runsAlone)
    func notReady() async throws {
        // The input is there hidden but disabled until the first animation frame: the fill's enabled check fails (the rig
        // checks once), the page waits on rendering, so the tab goes live (the action trigger) and the fill lands.
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-not-ready", firstPage: "frame-callbacks.html?variant=raf-disabled",
                                                configure: Self.onDemand)
        #expect(try await rig.page("return document.querySelector('#otc')?.disabled ?? null") as? Bool == true, "the input is not disabled hidden")
        let filled = try await rig.engine.perform(.fill(.role("textbox", name: "Enter code"), text: "246810", replacing: true), in: rig.tab,
                                                  timeout: .seconds(15))
        // A one-time-code field takes the text key by key, so the summary says so; the value is what counts.
        #expect(filled.resolvedTarget != nil, "\(filled)")
        #expect(try await rig.page("return document.querySelector('#otc').value") as? String == "246810", "the fill did not land")
        #expect(try await Self.mode(rig, rig.tab) == .live)
        let notices = try await Self.wentLive(rig)
        #expect(notices.map(\.trigger) == [.action] && notices.first?.cause == .renderingWait(RenderingWait(framesAsked: 1, heldAnimations: 0)),
                "\(notices)")
        let kept = try Self.switches(rig)
        #expect(kept.count == 1 && kept.first?.method == .inPlace
                && kept.first?.reason?.hasPrefix("live on demand (action): the hidden page asked for 1 animation frame") == true, "\(kept)")
        rig.checkUnseen("not ready: disabled")
        await rig.stop()

        // The input is under a cover that the first animation frame removes: the click's hit test lands on the cover, so the
        // tab goes live and the click lands on the input.
        let covered = try await HostingModeRig.open(.hidden, label: "live-on-demand-covered", firstPage: "frame-callbacks.html?variant=raf-covered",
                                                    configure: Self.onDemand)
        #expect(try await covered.page("return !!document.querySelector('#cover')") as? Bool == true, "the cover is gone hidden")
        let clicked = try await covered.engine.perform(.click(.role("textbox", name: "Enter code")), in: covered.tab, timeout: .seconds(15))
        #expect(clicked.resolvedTarget != nil, "\(clicked)")
        #expect(try await covered.page("return document.activeElement?.id ?? null") as? String == "otc", "the click did not land on the input")
        #expect(try await Self.mode(covered, covered.tab) == .live)
        #expect(try await Self.wentLive(covered).map(\.trigger) == [.action])
        #expect(try Self.switches(covered).first?.reason?.hasPrefix("live on demand (action): ") == true)
        covered.checkUnseen("not ready: covered")
        await covered.stop()

        // A page that waits on nothing: a disabled field stays not actionable, hidden, with no switch.
        FixtureServer.inlinePages.withLock { $0[Self.disabledPage] = Self.disabledHTML }
        let plain = try await HostingModeRig.open(.hidden, label: "live-on-demand-not-ready-plain", firstPage: Self.disabledPage,
                                                  configure: Self.onDemand)
        do throws(EngineError) {
            let outcome = try await plain.engine.perform(.fill(.role("textbox", name: "Enter code"), text: "1", replacing: true), in: plain.tab,
                                                         timeout: .seconds(10))
            Issue.record("a fill of a disabled field went through: \(outcome)")
        } catch .notActionable(let failure) {
            #expect(failure.finding == .disabled, "\(failure)")
        } catch {
            Issue.record("the fill failed otherwise: \(error)")
        }
        #expect(try await Self.mode(plain, plain.tab) == .hidden)
        #expect(try Self.switches(plain).isEmpty)
        #expect(try await Self.wentLive(plain).isEmpty)
        plain.checkUnseen("not ready, no frames")
        await plain.stop()
    }

    /// A page with a disabled field that no callback enables, and no frame asked for.
    static let disabledPage = "live-on-demand-disabled.html"
    static let disabledHTML = """
        <!doctype html><meta charset="utf-8"><title>Fixture disabled field</title>
        <label>Security digits <input id="otc" aria-label="Enter code" disabled></label>
        """

    @Test("a screenshot of the media page (videos, canvases drawn in animation frames) goes live on demand first and is captured live, with no detour and every cell drawn",
          .runLimit(.minutes(2)), .runsAlone)
    func screenshotMedia() async throws {
        let rig = try await HostingModeRig.open(.hidden, label: "live-on-demand-screenshot-media", firstPage: "screenshot-media.html",
                                                configure: Self.onDemand)
        try await Task.sleep(for: .milliseconds(500))
        let shot = try await rig.engine.screenshot(.viewport, in: rig.tab, timeout: .seconds(20))
        let cells = try ScreenshotTests.measure("live-on-demand", shot)
        #expect(shot.hosting == .live && shot.rendering == nil, "\(shot.hosting) \(String(describing: shot.rendering))")
        for cell in ScreenshotTests.mediaCells { #expect(cells[cell.name] == "drawn", "live on demand \(cell.name)") }
        #expect(shot.possiblyBlank.isEmpty, "\(shot.possiblyBlank)")
        #expect(try await Self.mode(rig, rig.tab) == .live, "the tab did not stay live")
        #expect(try await Self.wentLive(rig).map(\.trigger) == [.screenshot])
        let kept = try Self.switches(rig)
        #expect(kept.count == 1 && kept.first?.to == .live && kept.first?.reason?.hasPrefix("live on demand (screenshot): the hidden page ") == true,
                "\(kept)")
        rig.checkUnseen("screenshot, media")
        await rig.stop()
    }

    @Test("while the person has the session's window open nothing moves: a read says nothing takes the tab live, a wait keeps the rendering wait and says why, a screenshot is captured hidden, and a tab live on demand stays in their window on a page on another host",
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
        // A read reports the wait and that nothing takes the tab live while the person has the window open.
        let read = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(15))
        #expect(read.renderingWait == RenderingWait(framesAsked: 1, heldAnimations: 0, stayedHiddenBecause: WebKitEngine.readWhileRevealed),
                "\(String(describing: read.renderingWait))")
        let readLine = read.renderingWait.map(RenderingWaitReply.line(for:)) ?? ""
        #expect(readLine.hasSuffix("the person has this session's window open, and nothing takes the tab live while they do")
                && !readLine.contains("takes the tab live in place"), "\(readLine)")
        let waited = try await rig.engine.waitForCondition(PageCondition(text: "Security digits"), in: rig.tab, timeout: .seconds(1))
        #expect(waited.end == .timedOut && waited.renderingWait?.framesAsked == 1, "\(waited)")
        #expect(waited.renderingWait?.stayedHiddenBecause?.contains("the person has this session's window open") == true,
                "\(String(describing: waited.renderingWait?.stayedHiddenBecause))")
        let shot = try await rig.engine.screenshot(.viewport, in: rig.tab, timeout: .seconds(20))
        #expect(shot.hosting == .hidden, "a screenshot moved a tab while the person had the window open")
        #expect(try await Self.hasInput(rig) == false)
        #expect(try await Self.mode(rig, rig.tab) == .hidden, "a wait or a screenshot moved a tab while the person had the window open")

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
