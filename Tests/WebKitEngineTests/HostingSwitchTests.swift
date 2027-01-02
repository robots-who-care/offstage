import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The hosting switch (ofs-3jg.3, `Sources/WebKitEngine/HostingSwitch.swift`) on the loopback fixture `hosting-switch.html`:
/// a hidden tab goes live in place and renders (visible, 55 fps or more), and goes back to hidden in a fresh web view that
/// keeps the tab, its history, its scroll position and every page policy, and whose process is suspended within 30 s; the
/// old view is released. A replacement that could send a form again, lose a held dialog, cut a navigation short, break a
/// popup's opener link or drop typed input is refused, and the page goes hidden in place instead; a page a form POST reached
/// through a 301, 302 or 303 (post, redirect, get), on the same site or another, is not a form submission and is replaced,
/// while one reached through a 307 or 308 is (ofs-3jg.21). A timed-out script call the page does not end keeps a live
/// tab's view, recorded as an automatic switch (ofs-zrb).
///
/// Measurements are printed as `HOSTING-SWITCH-MEASURE` lines (fps, visibility, time to suspension, footprint before and
/// after from WebKit's own process snapshot, the status report's source; never footprint(1)).
///
/// Safety: live tabs sit in `TabHost`'s parked host window (alpha 0, far off every display, never key, never ordered
/// front); a sentinel samples this process's on-screen windows every 10 ms for each whole test and exits the process at
/// the first sighting; no test clicks or keys into a picker, plays sound, asks for a permission or touches the clipboard.
/// Every test runs alone (`.runsAlone`): a live host window is ordered in, which other suites' "no window visible" checks
/// would see.
@MainActor
@Suite("Hosting switch", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct HostingSwitchTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// Orders out every live host window this process still has if a test ended without `Rig.stop()` (a failed
    /// `#require`, a throw or the run limit), so no other suite sees one once this test lets go of the registry lock.
    @MainActor
    final class Guardian {
        var stopped = false

        isolated deinit {
            guard !stopped else { return }
            for window in NSApp.windows where window is NativePopupSuppression.HostWindow { window.orderOut(nil) }
        }
    }

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let server: FixtureServer
        let sentinel: NativeSurfaceTests.ScreenSentinel
        let guardian: Guardian

        /// The tab's web view now; a replacement changes it.
        var view: WKWebView { try! engine.webView(of: tab) }
        var page: WebKitTab { try! engine.tab(tab) }

        /// A page-world script on the tab's current view, with a timeout.
        func script(_ body: String, _ arguments: [String: Any] = [:], timeout: Duration = .seconds(10)) async throws -> Any? {
            try await Self.script(body, arguments, in: view, timeout: timeout)
        }

        static func script(_ body: String, _ arguments: [String: Any] = [:], in view: WKWebView,
                           timeout: Duration = .seconds(10)) async throws -> Any? {
            let reply: ScriptReply = try await awaitCallback("test script", timeout: timeout) { done in
                view.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
                    MainActor.assumeIsolated {
                        switch result {
                        case .success(let value): done(ScriptReply(json: Self.json(value), error: nil))
                        case .failure(let error): done(ScriptReply(json: nil, error: error.localizedDescription))
                        }
                    }
                }
            }
            if let error = reply.error { throw ScriptFailure(description: error) }
            return try reply.json.map { try JSONSerialization.jsonObject(with: Data($0.utf8), options: [.fragmentsAllowed]) }
        }

        private static func json(_ value: Any) -> String? {
            guard JSONSerialization.isValidJSONObject([value]),
                  let data = try? JSONSerialization.data(withJSONObject: [value]) else { return nil }
            return String(data: data, encoding: .utf8).map { String($0.dropFirst().dropLast()) }
        }

        func scrollY() async throws -> Double { try await script("return scrollY") as? Double ?? -1 }

        func visibility() async throws -> String { try await script("return document.visibilityState") as? String ?? "?" }

        /// The page's own measurement: animation frames over `ms` and the visibility at the end.
        func pageFPS(_ ms: Int = 1000) async throws -> (visibility: String, fps: Double) {
            let reply = try await script("return await window.__hs.fps(ms)", ["ms": ms], timeout: .seconds(5)) as? [String: Any] ?? [:]
            return (reply["visibility"] as? String ?? "?", reply["fps"] as? Double ?? 0)
        }

        /// The web content process behind the tab's current view, from the session diagnostics (WebKit's process snapshot,
        /// the source the status report uses).
        func process() async throws -> EngineProcess? {
            let pid = try SPIWebView(view).webContentProcessIdentifier()
            return try await engine.diagnostics(of: session).processes.first { $0.pid == Int(pid) }
        }

        /// Polls the current view's process until it is `suspended`, up to `limit`. Returns how long that took (nil: it
        /// never was) and the last snapshot.
        func waitForSuspension(limit: Duration = .seconds(30)) async throws -> (elapsed: Duration?, process: EngineProcess?) {
            let started = ContinuousClock.now
            var last: EngineProcess?
            while ContinuousClock.now - started < limit {
                last = try await process()
                if last?.state == .suspended { return (ContinuousClock.now - started, last) }
                try await Task.sleep(for: .milliseconds(250))
            }
            return (nil, last)
        }

        func served(_ target: String, method: String = "GET") -> Int {
            server.served.filter { $0.target == target && $0.method == method }.count
        }

        /// The requests since the server's `index`th that could have sent a form again: anything but a GET, or one with a
        /// body.
        func formRequests(since index: Int) -> [FixtureServer.ServedRequest] {
            server.served.dropFirst(index).filter { $0.method != "GET" || ($0.contentLength ?? 0) > 0 }
        }

        /// The server's requests since its `index`th, as "METHOD target" (with the body length when there was one).
        func requests(since index: Int) -> [String] {
            server.served.dropFirst(index).map { "\($0.method) \($0.target)\($0.contentLength.map { " body=\($0)" } ?? "")" }
        }

        /// Posts the page's form (`#post`) to `action` and waits until the page whose query is `query` has loaded.
        func submitForm(to action: String, landingOn query: String) async throws {
            _ = try await script("""
                const form = document.getElementById('post');
                form.action = action;
                setTimeout(() => form.submit(), 0);
                return true
                """, ["action": action])
            let landed = ContinuousClock.now + .seconds(10)
            while view.url?.query != query || view.isLoading, ContinuousClock.now < landed {
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        func held() async throws -> PageDialog {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if let dialog = try await engine.openDialogs(in: tab).first { return dialog }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw EngineError.timedOut(operation: "waiting for a held dialog")
        }

        /// Nothing reached the person: no window on screen, no visible window but a transparent host window, the process
        /// never active, no beep on the tab.
        func checkUnseen(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty, "\(step): a window on screen", sourceLocation: sourceLocation)
            let visible = NSApp.windows.filter { $0.isVisible && !($0 is NativePopupSuppression.HostWindow && $0.alphaValue == 0) }
            #expect(visible.isEmpty, "\(step): visible \(visible)", sourceLocation: sourceLocation)
            #expect(!NSRunningApplication.current.isActive && !NSApp.isActive, "\(step): the test process became active",
                    sourceLocation: sourceLocation)
            #expect(NSApp.windows.allSatisfy { !$0.isKeyWindow }, "\(step): a window became key", sourceLocation: sourceLocation)
            #expect(page.suppressedBeepCount == 0, "\(step): the page beeped", sourceLocation: sourceLocation)
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            checkUnseen("end", sourceLocation: sourceLocation)
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            guardian.stopped = true
            server.stop()
            #expect(sentinel.samples > 0, "the sentinel never sampled", sourceLocation: sourceLocation)
            sentinel.stop()
            #expect(!NSApp.windows.contains { $0 is NativePopupSuppression.HostWindow && $0.isVisible }, "a host window is left",
                    sourceLocation: sourceLocation)
        }
    }

    struct ScriptReply: Sendable {
        var json: String?
        var error: String?
    }

    struct ScriptFailure: Error, CustomStringConvertible { var description: String }

    /// A rig on `hosting-switch.html?<query>`, hidden. A test canceled before it starts makes nothing. `abandonedCallGrace`
    /// shortens the abandoned-call fallback's grace (ofs-zrb).
    private func rig(_ label: String, query: String = "step=1",
                     abandonedCallGrace: Duration = WebKitSession.defaultAbandonedCallGrace,
                     features: SPIFeatures = .processWide) async throws -> Rig {
        try Task.checkCancellation()
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: label)
        let guardian = Guardian()
        let server = try await FixtureServer.start()
        let engine = WebKitEngine(spiFeatures: features)
        engine.actionabilityCap = .zero
        engine.abandonedCallGrace = abandonedCallGrace
        do {
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            // The factory installs the gate with the first web view; nothing has loaded yet.
            try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the page loads")
            _ = try await engine.navigate(tab, to: .url(server.url("hosting-switch.html?\(query)")), timeout: .seconds(30))
            let rig = Rig(engine: engine, session: session, tab: tab, server: server, sentinel: sentinel, guardian: guardian)
            try #require(rig.view.window == nil, "a new tab is hidden")
            return rig
        } catch {
            server.stop()
            sentinel.stop()
            throw error
        }
    }

    private func only(_ reports: [HostingSwitchReport], sourceLocation: SourceLocation = #_sourceLocation) throws -> HostingSwitchReport {
        try #require(reports.count == 1, "\(reports)", sourceLocation: sourceLocation)
        return reports[0]
    }

    private static func megabytes(_ bytes: UInt64?) -> String {
        bytes.map { String(format: "%.1f MB", Double($0) / 1_048_576) } ?? "n/a"
    }

    private static func seconds(_ duration: Duration?) -> String {
        duration.map { String(format: "%.2f s", Double($0.components.seconds) + Double($0.components.attoseconds) / 1e18) } ?? "never"
    }

    // MARK: Live and back

    @Test("hidden to live in place renders (visible, 55 fps or more); back to hidden replaces the view, restores history and scroll, and the process is suspended within 30 s",
          .runLimit(.minutes(1)), .runsAlone)
    func liveAndBack() async throws {
        let rig = try await rig("live-and-back")
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("hosting-switch.html?step=2")), timeout: .seconds(30))
        let hiddenView = ObjectIdentifier(rig.view)  // not the view itself: the test must not keep it alive
        #expect(try await rig.visibility() == "hidden", "a hidden tab reports hidden")

        // Hidden to live: in place.
        let live = try only(try await rig.engine.switchHosting(.live, ofTab: rig.tab))
        #expect(live.method == .inPlace, "\(live)")
        #expect(live.visibility == "visible" && (live.framesPerSecond ?? 0) >= 55, "\(live)")
        #expect(ObjectIdentifier(rig.view) == hiddenView, "the same view went live")
        let window = try #require(rig.view.window as? NativePopupSuppression.HostWindow, "a live tab is in its host window")
        #expect(window.alphaValue == 0 && !window.isKeyWindow && !window.canBecomeKey)
        #expect(try SPIWebView(rig.view).isOcclusionDetectionEnabled() == false, "occlusion detection is off while live")
        let measured = try await rig.pageFPS()
        #expect(measured.visibility == "visible" && measured.fps >= 55, "the page's own count: \(measured)")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)
        #expect(try await rig.engine.hostingMode(of: rig.session) == .live)
        rig.checkUnseen("live")
        try await Task.sleep(for: .seconds(1))
        let liveProcess = try await rig.process()
        #expect(liveProcess?.state != .suspended, "a live page's process runs")

        // Scroll, then back to hidden: a replacement.
        _ = try await rig.script("scrollTo(0, 3000); return scrollY")
        #expect(try await rig.scrollY() == 3000)
        let restoresBefore = rig.served("/hosting-switch.html?step=2")
        weak var oldView = rig.view
        let oldPID = try SPIWebView(rig.view).webContentProcessIdentifier()
        let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        let switchedAt = ContinuousClock.now
        #expect(hidden.method == .replaced && hidden.reason == nil, "\(hidden)")
        #expect(hidden.restoreNavigations == 1, "one navigation restores the current page: \(hidden)")
        #expect(hidden.scrollY == 3000 && hidden.scrollRestored == true && hidden.willSuspend, "\(hidden)")
        #expect(rig.view !== oldView, "a new view")
        #expect(rig.view.window == nil, "the new view has no window")
        #expect(try await rig.engine.tabs(in: rig.session).map(\.tab) == [rig.tab], "the same tab id")
        #expect(rig.view.url == rig.server.url("hosting-switch.html?step=2"))
        #expect(try await rig.scrollY() == 3000, "the scroll position came back")
        // WebKit moves a restored page once more about 50 to 60 ms after its load ends (back to 0, 4 of 5 runs before the
        // switch checked that the position holds); a read a moment later catches a restore that did not hold.
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await rig.scrollY() == 3000, "the restored scroll position held")
        #expect(try await rig.visibility() == "hidden")
        #expect(rig.served("/hosting-switch.html?step=2") == restoresBefore + 1, "the restore loaded the page once")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden)
        #expect(try await rig.engine.hostingMode(of: rig.session) == .hidden)
        #expect(NativePopupSuppression.isHiddenSessionView(rig.view), "the new view is a hidden session view")
        switch PageAudioMuting.method {
        case .pageMute: #expect(try SPIWebView(rig.view).isPageAudioMuted(), "audio stays muted")
        case .playbackSuspension: #expect(rig.view.configuration.mediaTypesRequiringUserActionForPlayback == .all)
        }
        rig.checkUnseen("hidden")

        // Suspended within 30 s of the switch, read through the status report's source.
        let (polled, suspended) = try await rig.waitForSuspension(limit: .seconds(30) - (ContinuousClock.now - switchedAt))
        let elapsed = polled.map { _ in ContinuousClock.now - switchedAt }
        #expect(elapsed != nil, "the replaced page's process was not suspended within 30 s: \(String(describing: suspended))")

        // The old view is gone, and its process is not the session's.
        let released = ContinuousClock.now + .seconds(10)
        while oldView != nil, ContinuousClock.now < released { try await Task.sleep(for: .milliseconds(100)) }
        #expect(oldView == nil, "the replaced view was released")
        #expect(try await rig.engine.diagnostics(of: rig.session).processes.allSatisfy { $0.pid != Int(oldPID) },
                "the old view's process is no longer the session's")
        let oldProcessGone = (try? SPIProcesses.webContentProcesses())?.allSatisfy { $0.pid != oldPID }
        print("""
            HOSTING-SWITCH-MEASURE to-live method=\(live.method.rawValue) visibility=\(live.visibility ?? "?") \
            fps=\(String(format: "%.1f", live.framesPerSecond ?? 0)) page-fps=\(String(format: "%.1f", measured.fps)) \
            switch-ms=\(Int(live.elapsedMilliseconds)) note=\(live.reason ?? "-")
            HOSTING-SWITCH-MEASURE to-hidden method=\(hidden.method.rawValue) restore-navigations=\(hidden.restoreNavigations ?? -1) \
            scroll-restored=\(hidden.scrollRestored == true) switch-ms=\(Int(hidden.elapsedMilliseconds)) \
            suspended-after=\(Self.seconds(elapsed)) footprint-live=\(Self.megabytes(liveProcess?.footprintBytes)) \
            footprint-hidden-suspended=\(Self.megabytes(suspended?.footprintBytes)) \
            old-process-gone=\(oldProcessGone.map(String.init) ?? "unknown")
            """)

        // History still works in the new view.
        let back = try await rig.engine.navigate(rig.tab, to: .back, timeout: .seconds(30))
        #expect(back.url == rig.server.url("hosting-switch.html?step=1"), "\(String(describing: back.url))")
        let forward = try await rig.engine.navigate(rig.tab, to: .forward, timeout: .seconds(30))
        #expect(forward.url == rig.server.url("hosting-switch.html?step=2"), "\(String(describing: forward.url))")
        await rig.stop()
    }

    /// A page that counts as it loads: one GET of itself and one tagged fetch per load, a random id for its document, and
    /// animation frames that each hold the main thread for 40 ms once it renders, so in place it paints well below the live
    /// bar (55 fps), as every page did in the app while the Mac's display was idle (about 30 fps, ofs-fyc).
    static let slowFramesPage = "hosting-switch-slow-frames.html"
    static let slowFramesHTML = """
        <!doctype html><meta charset="utf-8"><title>Slow frames</title><p>Slow frames</p>
        <script>
        window.__documentID = String(Math.random());
        fetch('/api/delay?ms=0&tag=fx-slow-frames-load');
        const frame = () => { const until = performance.now() + 40; while (performance.now() < until) {} requestAnimationFrame(frame); };
        requestAnimationFrame(frame);
        </script>
        """

    @Test("a switch to live never loads the page again (ofs-fyc): a page that paints below the live bar in place stays live in place, with the probe's reading, its document and its requests as they were",
          .runLimit(.minutes(1)), .runsAlone)
    func liveSwitchNeverReloads() async throws {
        FixtureServer.inlinePages.withLock { $0[Self.slowFramesPage] = Self.slowFramesHTML }
        let rig = try await rig("live-never-reloads")
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url(Self.slowFramesPage)), timeout: .seconds(30))
        let load = "/api/delay?ms=0&tag=fx-slow-frames-load"
        let loaded = ContinuousClock.now + .seconds(5)
        while rig.served(load) < 1, ContinuousClock.now < loaded { try await Task.sleep(for: .milliseconds(50)) }
        let hiddenView = ObjectIdentifier(rig.view)
        let document = try await rig.script("return window.__documentID") as? String
        #expect(document != nil)

        // The session-level switch, as the app's `dev-hosting live` hook makes it; a tab-level switch runs the same `makeLive`.
        let live = try only(try await rig.engine.switchHosting(.live, ofSession: rig.session, liveTab: rig.tab))
        #expect(live.to == .live && live.method == .inPlace, "\(live)")
        #expect(live.visibility == "visible" && (live.framesPerSecond ?? 99) < RenderingProbe.minimumFramesPerSecond,
                "the probe read below the bar, so the path that replaced a view is the one tested: \(live)")
        #expect(live.reason?.contains("kept in place") == true, "\(live)")
        #expect(live.restoreNavigations == nil, "\(live)")
        #expect(ObjectIdentifier(rig.view) == hiddenView, "the same view went live")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)

        // One load: the server saw the page and its fetch once, the document is the one from before, and the request log
        // holds one tagged fetch, from the document the tab shows now.
        try await Task.sleep(for: .milliseconds(500))
        #expect(rig.served("/\(Self.slowFramesPage)") == 1, "\(rig.requests(since: 0))")
        #expect(rig.served(load) == 1, "\(rig.requests(since: 0))")
        #expect(try await rig.script("return window.__documentID") as? String == document, "the page's document and state are the same")
        let log = try await rig.engine.requestLog(in: rig.tab, timeout: .seconds(10))
        let fetches = log.requests.filter { $0.url.query?.contains("tag=fx-slow-frames-load") == true }
        #expect(fetches.count == 1 && fetches.first?.document != nil && fetches.first?.document == log.currentDocument,
                "\(log.requests.map { "#\($0.id) d\($0.document.map(String.init) ?? "?") \($0.url.absoluteString)" }), current d\(log.currentDocument.map(String.init) ?? "?")")
        print("""
            HOSTING-SWITCH-MEASURE slow-frames-to-live method=\(live.method.rawValue) visibility=\(live.visibility ?? "?") \
            fps=\(String(format: "%.1f", live.framesPerSecond ?? 0)) switch-ms=\(Int(live.elapsedMilliseconds)) note=\(live.reason ?? "-")
            """)
        rig.checkUnseen("live")
        await rig.stop()
    }

    // MARK: Input

    @Test("input after the switches: NSEvent on the live tab, refs from before the replacement stale, SPI on the replaced hidden view",
          .runLimit(.minutes(1)), .runsAlone)
    func inputOnBothRoutes() async throws {
        let rig = try await rig("input")
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        _ = try await rig.engine.pinInputRoute(.nsevent, treatingAsMissing: NSEventInputTests.interactionSymbols, for: rig.session)
        _ = try await rig.engine.read(rig.tab, as: .snapshot, timeout: .seconds(20))
        let liveRef = try #require(try rig.engine.readerBridge(for: rig.tab).held?.lines.first { $0.name == "Press" }?.ref)
        let byEvent = try await rig.engine.perform(.click(.ref(liveRef)), in: rig.tab, timeout: .seconds(15))
        #expect(byEvent.route == .nsevent, "\(byEvent)")
        let liveLog = try await rig.script("return window.__hs.log") as? [[String: Any]] ?? []
        #expect(liveLog.contains { $0["type"] as? String == "click" && $0["id"] as? String == "button" && $0["trusted"] as? Bool == true },
                "\(liveLog)")
        rig.checkUnseen("live click")

        let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(hidden.method == .replaced, "\(hidden)")
        // The SPI route for the hidden tab (the NSEvent route rules a hidden tab out before it looks at the ref).
        _ = try await rig.engine.pinInputRoute(.spi, treatingAsMissing: [], for: rig.session)
        do {
            _ = try await rig.engine.perform(.click(.ref(liveRef)), in: rig.tab, timeout: .seconds(15))
            Issue.record("a ref from before the replacement still resolved")
        } catch {
            guard case .staleRef(_, .documentChanged) = error else {
                Issue.record("not a stale ref: \(error)")
                return await rig.stop()
            }
        }
        _ = try await rig.engine.read(rig.tab, as: .snapshot, timeout: .seconds(20))
        let hiddenRef = try #require(try rig.engine.readerBridge(for: rig.tab).held?.lines.first { $0.name == "Press" }?.ref)
        let bySPI = try await rig.engine.perform(.click(.ref(hiddenRef)), in: rig.tab, timeout: .seconds(15))
        #expect(bySPI.route == .spi, "\(bySPI)")
        let hiddenLog = try await rig.script("return window.__hs.log") as? [[String: Any]] ?? []
        #expect(hiddenLog.contains { $0["type"] as? String == "click" && $0["id"] as? String == "button" && $0["trusted"] as? Bool == true },
                "\(hiddenLog)")
        #expect(rig.view.window == nil)
        await rig.stop()
    }

    // MARK: Refusals

    @Test("a page from a form POST is never restored: it goes hidden in place, and the form is not sent again; nor while the POST page is in the back list",
          .runLimit(.minutes(1)), .runsAlone)
    func formPostRefused() async throws {
        let rig = try await rig("post")
        _ = try await rig.script("setTimeout(() => document.getElementById('post').submit(), 0); return true")
        let posted = ContinuousClock.now + .seconds(10)
        while rig.view.url?.query != "posted=1" || rig.view.isLoading, ContinuousClock.now < posted {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(rig.served("/hosting-switch.html?posted=1", method: "POST") == 1, "the form was posted once")
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let view = rig.view
        let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(hidden.method == .inPlace && hidden.reason?.contains("the page came from a form submission (POST)") == true
                    && !hidden.willSuspend, "\(hidden)")
        #expect(rig.view === view && rig.view.window == nil, "hidden in place: the same view, no window")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden)

        // A GET page on top: the POST page is in the back list, which a restored history could send again.
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("hosting-switch.html?step=3")), timeout: .seconds(30))
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let again = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(again.method == .inPlace && again.reason?.contains("history holds a page from a form submission") == true, "\(again)")
        try await Task.sleep(for: .seconds(1))
        #expect(rig.served("/hosting-switch.html?posted=1", method: "POST") == 1, "the form was never sent again")
        await rig.stop()
    }

    @Test("a held dialog keeps the view: hidden in place, the dialog still held; once answered, the next switch replaces",
          .runLimit(.minutes(1)), .runsAlone)
    func heldDialogRefused() async throws {
        let rig = try await rig("dialog")
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        rig.view.callAsyncJavaScript("setTimeout(() => document.getElementById('confirm').click(), 0); return true", arguments: [:],
                                     in: nil, in: .page, completionHandler: nil)
        let dialog = try await rig.held()
        #expect(dialog.kind == .confirm && dialog.message == "hs-confirm")
        let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(hidden.method == .inPlace && hidden.reason?.contains("confirm is held") == true, "\(hidden)")
        #expect(try await rig.engine.openDialogs(in: rig.tab) == [dialog], "the dialog is still held")
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        #expect(try await rig.script("return window.__hs.state.confirms") as? [Bool] == [false], "the page got the answer")
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let replaced = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(replaced.method == .replaced, "\(replaced)")
        await rig.stop()
    }

    @Test("a popup and its opener keep their views: the opener going hidden takes its live popup with it, both in place; with the popup closed, the opener is replaced",
          .runLimit(.minutes(1)), .runsAlone)
    func popupAndOpenerRefused() async throws {
        let rig = try await rig("popup")
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let events = try await rig.engine.events(for: rig.session)
        _ = try await rig.engine.evaluate("window.open('/hosting-switch.html?popup=1'); return null", arguments: [:], in: rig.tab,
                                          timeout: .seconds(10))
        var popup: TabID?
        for await event in events {
            if case .tabOpened(let opened, _) = event { popup = opened; break }
        }
        let popupTab = try #require(popup)
        #expect(try await rig.engine.hostingMode(ofTab: popupTab) == .live, "a live page's popup is hosted live with it")
        let reports = try await rig.engine.switchHosting(.hidden, ofTab: rig.tab)
        #expect(reports.map(\.tab) == [popupTab, rig.tab], "the popup goes back with its opener, the opener last: \(reports)")
        let popupReport = try #require(reports.first)
        let opener = try #require(reports.last)
        #expect(popupReport.method == .inPlace && popupReport.reason?.contains("window.opener") == true && !popupReport.willSuspend,
                "\(popupReport)")
        #expect(opener.method == .inPlace && opener.reason?.contains("popups open") == true && !opener.willSuspend, "\(opener)")
        #expect(try await rig.engine.hostingMode(ofTab: popupTab) == .hidden)
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden)
        #expect(try await rig.engine.hostingMode(of: rig.session) == .hidden, "no live page is left in the session")
        #expect(try rig.engine.webView(of: popupTab).window == nil && rig.view.window == nil)
        #expect(!NSApp.windows.contains { $0 is NativePopupSuppression.HostWindow && $0.isVisible }, "no host window is left")
        let again = try only(try await rig.engine.switchHosting(.hidden, ofTab: popupTab))
        #expect(again.method == .unchanged, "\(again)")
        try await rig.engine.closeTab(popupTab)
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let replaced = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(replaced.method == .replaced, "\(replaced)")
        await rig.stop()
    }

    @Test("typed input and a running navigation keep the view; a call in flight refuses the switch; a call during a switch waits for it",
          .runLimit(.minutes(1)), .runsAlone)
    func pageStateRefusals() async throws {
        let rig = try await rig("state")
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)

        // Typed and not submitted.
        _ = try await rig.script("document.getElementById('text').value = 'typed'; return true")
        let typed = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(typed.method == .inPlace && typed.reason?.contains("1 form field changed") == true, "\(typed)")
        _ = try await rig.script("document.getElementById('text').value = ''; return true")

        // A call in flight: refused with a clear message, nothing moved.
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let engine = rig.engine
        let tab = rig.tab
        let slow = Task { @MainActor in
            try await engine.evaluate("await new Promise(r => setTimeout(r, 2000)); return 1", arguments: [:], in: tab, timeout: .seconds(10))
        }
        try await Task.sleep(for: .milliseconds(300))
        do {
            _ = try await rig.engine.switchHosting(.hidden, ofTab: rig.tab)
            Issue.record("a switch ran while a call was in flight")
        } catch {
            guard case .invalidRequest(let message) = error, message.contains("has a call running") else {
                Issue.record("not the refusal: \(error)")
                return await rig.stop()
            }
        }
        #expect(try await slow.value == .number(1))
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live, "nothing moved")

        // A call that arrives during a switch waits for it and runs on the new view.
        let switching = Task { @MainActor in try await engine.switchHosting(.hidden, ofTab: tab) }
        let switches = try rig.engine.session(rig.session).hostingSwitches
        let moving = ContinuousClock.now + .seconds(5)
        while !switches.isMoving(rig.tab), ContinuousClock.now < moving { await Task.yield() }
        try #require(switches.isMoving(rig.tab), "the switch began")
        let during = try await rig.engine.evaluate("return document.visibilityState", arguments: [:], in: rig.tab, timeout: .seconds(20))
        #expect(!switches.isMoving(rig.tab), "the call waited for the switch")
        let report = try only(try await switching.value)
        #expect(report.method == .replaced, "\(report)")
        #expect(during == .string("hidden"), "the call ran after the switch: \(during)")

        // A navigation still running.
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        _ = try await rig.script("setTimeout(() => { location.href = '/delay/3000'; }, 0); return true")
        let started = ContinuousClock.now + .seconds(5)
        while !rig.view.isLoading, ContinuousClock.now < started { try await Task.sleep(for: .milliseconds(20)) }
        let loading = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(loading.method == .inPlace && loading.reason?.contains("navigation is running") == true, "\(loading)")
        await rig.stop()
    }

    // MARK: The gaps a replacement must survive

    /// A weak reference a test's replacement probe fills in.
    @MainActor
    final class SeenView { weak var view: WKWebView? }

    @Test("the last check before the swap: a dialog, a history change or a form submit that begins after the page was read keeps the view (hidden in place, the dialog still held, the form sent once)",
          .runLimit(.minutes(1)), .runsAlone)
    func lastCheckBeforeSwap() async throws {
        let rig = try await rig("last-check")
        let switches = try rig.engine.session(rig.session).hostingSwitches

        // A page timer raises a confirm after the checks passed.
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let liveView = ObjectIdentifier(rig.view)
        switches.replacementProbe = { stage, tab in
            guard stage == .checked else { return }
            tab.webView.callAsyncJavaScript("setTimeout(() => document.getElementById('confirm').click(), 0); return true",
                                            arguments: [:], in: nil, in: .page, completionHandler: nil)
            let deadline = ContinuousClock.now + .seconds(5)
            while tab.dialogs.openDialogs.isEmpty, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        }
        let dialogCase = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        switches.replacementProbe = nil
        #expect(dialogCase.method == .inPlace && dialogCase.reason?.contains("confirm is held") == true
                    && dialogCase.reason?.contains("last check") == true && !dialogCase.willSuspend, "\(dialogCase)")
        #expect(ObjectIdentifier(rig.view) == liveView && rig.view.window == nil, "the same view, hidden in place")
        let held = try await rig.engine.openDialogs(in: rig.tab)
        #expect(held.count == 1 && held.first?.message == "hs-confirm", "the dialog is still held: \(held)")
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        #expect(try await rig.script("return window.__hs.state.confirms") as? [Bool] == [false], "the page got the answer")

        // The page moves in its history (pushState) after the checks.
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        switches.replacementProbe = { stage, tab in
            guard stage == .checked else { return }
            _ = try? await Rig.script("history.pushState({}, '', '?pushed=1'); return true", in: tab.webView)
        }
        let historyCase = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        switches.replacementProbe = nil
        #expect(historyCase.method == .inPlace && historyCase.reason?.contains("moved in its history") == true
                    && historyCase.reason?.contains("last check") == true, "\(historyCase)")
        #expect(ObjectIdentifier(rig.view) == liveView && rig.view.url?.query == "pushed=1")

        // A form submit begins after the checks (a slow POST, so the navigation is still running at the last check).
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        switches.replacementProbe = { stage, tab in
            guard stage == .checked else { return }
            tab.webView.callAsyncJavaScript("""
                const form = document.getElementById('post'); form.action = '/delay/2000'; setTimeout(() => form.submit(), 0); return true
                """, arguments: [:], in: nil, in: .page, completionHandler: nil)
            let deadline = ContinuousClock.now + .seconds(5)
            while !tab.webView.isLoading, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        }
        let submitCase = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        switches.replacementProbe = nil
        #expect(submitCase.method == .inPlace && submitCase.reason?.contains("navigation is running") == true
                    && submitCase.reason?.contains("last check") == true, "\(submitCase)")
        #expect(ObjectIdentifier(rig.view) == liveView)
        let landed = ContinuousClock.now + .seconds(15)
        while rig.view.isLoading || rig.view.url?.path != "/delay/2000", ContinuousClock.now < landed {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(rig.served("/delay/2000", method: "POST") == 1, "the page sent its form once")
        // Once it landed, the POST page is never restored.
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let after = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(after.method == .inPlace && after.reason?.contains("form submission (POST)") == true, "\(after)")
        try await Task.sleep(for: .seconds(1))
        #expect(rig.served("/delay/2000", method: "POST") == 1, "the form was never sent again")
        await rig.stop()
    }

    @Test("a tab closed during its switch: before the swap nothing is made or hosted; during the restore the new view closes with it; no window is left and the views are released",
          .runLimit(.minutes(1)), .runsAlone)
    func closeDuringSwitch() async throws {
        let rig = try await rig("close")
        let session = try rig.engine.session(rig.session)
        for stage in [ReplacementStage.checked, .restoring] {
            let victim = try await rig.engine.openTab(in: rig.session)
            _ = try await rig.engine.navigate(victim, to: .url(rig.server.url("hosting-switch.html?step=2")), timeout: .seconds(30))
            _ = try await rig.engine.switchHosting(.live, ofTab: victim)
            let old = SeenView()
            old.view = try rig.engine.webView(of: victim)
            let new = SeenView()
            session.hostingSwitches.replacementProbe = { at, tab in
                guard at == stage, tab.id == victim else { return }
                if at == .restoring { new.view = tab.webView }
                session.closeTab(tab.id)
            }
            let report = try only(try await rig.engine.switchHosting(.hidden, ofTab: victim))
            session.hostingSwitches.replacementProbe = nil
            switch stage {
            case .checked:
                #expect(report.method == .unchanged && report.reason?.contains("the tab closed during the switch") == true
                            && !report.willSuspend, "\(report)")
            case .restoring:
                #expect(report.method == .replaced && report.reason?.contains("the tab closed during the restore") == true
                            && !report.willSuspend, "\(report)")
            }
            #expect(try await rig.engine.tabs(in: rig.session).map(\.tab) == [rig.tab], "\(stage): the closed tab is gone")
            #expect(!NSApp.windows.contains { $0 is NativePopupSuppression.HostWindow && $0.isVisible }, "\(stage): no host window is left")
            let released = ContinuousClock.now + .seconds(10)
            while old.view != nil || new.view != nil, ContinuousClock.now < released { try await Task.sleep(for: .milliseconds(100)) }
            #expect(old.view == nil && new.view == nil, "\(stage): the views were released")
            rig.checkUnseen("closed at \(stage)")
        }
        // The session still switches.
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let replaced = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(replaced.method == .replaced, "\(replaced)")
        await rig.stop()
    }

    /// `to` as a redirect endpoint's query value.
    private static func encoded(_ to: String) -> String { to.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? to }

    @Test("a page a form POST reached through a 303 redirect to a GET (post, redirect, get) is replaced on live to hidden: the restore loads it with one plain GET, nothing is posted again, the page and scroll come back and its process is suspended within 30 s; in the back list it refuses nothing either, and back to it is a GET",
          .runLimit(.minutes(1)), .runsAlone)
    func postRedirectGetReplaced() async throws {
        let rig = try await rig("post-redirect")
        let target = "/hosting-switch.html?redirected=1"
        try await rig.submitForm(to: "/see-other?to=" + Self.encoded(target), landingOn: "redirected=1")
        let posts = { rig.server.served.filter { $0.path == "/see-other" && $0.method == "POST" }.count }
        try #require(posts() == 1, "the form was posted once: \(rig.requests(since: 0))")
        try #require(rig.served(target) == 1, "the redirect was followed with a GET: \(rig.requests(since: 0))")
        let posted = rig.server.served.count

        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        _ = try await rig.script("scrollTo(0, 3000); return scrollY")
        #expect(try await rig.scrollY() == 3000)
        let liveView = ObjectIdentifier(rig.view)  // not the view itself: the test must not keep it alive
        let beforeSwitch = rig.server.served.count
        let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        let switchedAt = ContinuousClock.now
        #expect(hidden.method == .replaced && hidden.reason == nil && hidden.willSuspend, "\(hidden)")
        #expect(hidden.restoreNavigations == 1 && hidden.scrollY == 3000 && hidden.scrollRestored == true, "\(hidden)")
        #expect(ObjectIdentifier(rig.view) != liveView && rig.view.window == nil, "a new view, with no window")
        #expect(rig.view.url == rig.server.url(String(target.dropFirst())), "\(String(describing: rig.view.url))")
        #expect(try await rig.scrollY() == 3000, "the scroll position came back")
        #expect(rig.served(target) == 2, "the restore loaded the page with one GET: \(rig.requests(since: beforeSwitch))")
        #expect(rig.formRequests(since: beforeSwitch).isEmpty, "the restore sent a form: \(rig.requests(since: beforeSwitch))")
        rig.checkUnseen("replaced")
        let (polled, suspended) = try await rig.waitForSuspension(limit: .seconds(30) - (ContinuousClock.now - switchedAt))
        let elapsed = polled.map { _ in ContinuousClock.now - switchedAt }
        #expect(elapsed != nil, "the replaced page's process was not suspended within 30 s: \(String(describing: suspended))")
        print("HOSTING-SWITCH-MEASURE post-redirect-get method=\(hidden.method.rawValue) suspended-after=\(Self.seconds(elapsed)) "
              + "restore=\(rig.requests(since: beforeSwitch))")

        // In the back list, under a GET page: the next replacement goes ahead too, and going back to it is a GET.
        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("hosting-switch.html?step=3")), timeout: .seconds(30))
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let again = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(again.method == .replaced && again.reason == nil, "\(again)")
        let beforeBack = rig.server.served.count
        let back = try await rig.engine.navigate(rig.tab, to: .back, timeout: .seconds(30))
        #expect(back.url == rig.server.url(String(target.dropFirst())), "\(String(describing: back.url))")
        #expect(rig.served(target) == 3, "back loaded the page with a GET: \(rig.requests(since: beforeBack))")
        try await Task.sleep(for: .seconds(1))
        #expect(posts() == 1, "the form was never sent again")
        #expect(rig.formRequests(since: posted).isEmpty, "a form was sent again: \(rig.requests(since: posted))")
        await rig.stop()
    }

    @Test("a page a form POST reached through a 301 or 302, or through a 303 to another site (127.0.0.1 to localhost), is replaced on live to hidden: the restore loads it with one plain GET, nothing is posted again, and the page and scroll come back",
          .runLimit(.minutes(1)), .runsAlone)
    func postRedirectToGetReplaced() async throws {
        for (status, crossSite) in [(301, false), (302, false), (303, true)] {
            let code = crossSite ? "\(status)x" : "\(status)"
            let rig = try await rig("post-redirect-get-\(code)")
            let target = "/hosting-switch.html?landed=\(code)"
            let to = crossSite ? "http://localhost:\(rig.server.port)\(target)" : target
            let landing = try #require(crossSite ? URL(string: to) : rig.server.url(String(target.dropFirst())))
            let formProcess = try? SPIWebView(rig.view).webContentProcessIdentifier()
            try await rig.submitForm(to: "/redirect?status=\(status)&to=" + Self.encoded(to), landingOn: "landed=\(code)")
            let posts = { rig.server.served.filter { $0.path == "/redirect" && $0.method == "POST" }.count }
            try #require(posts() == 1 && rig.served(target) == 1 && rig.served(target, method: "POST") == 0,
                         "\(code): the form was posted once and the redirect followed with a GET: \(rig.requests(since: 0))")
            try #require(rig.view.url == landing, "\(code): \(String(describing: rig.view.url))")
            let landedProcess = try? SPIWebView(rig.view).webContentProcessIdentifier()
            let posted = rig.server.served.count

            _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
            _ = try await rig.script("scrollTo(0, 3000); return scrollY")
            let liveView = ObjectIdentifier(rig.view)  // not the view itself: the test must not keep it alive
            let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
            #expect(hidden.method == .replaced && hidden.reason == nil && hidden.willSuspend, "\(code): \(hidden)")
            #expect(hidden.restoreNavigations == 1 && hidden.scrollY == 3000 && hidden.scrollRestored == true, "\(code): \(hidden)")
            #expect(ObjectIdentifier(rig.view) != liveView && rig.view.window == nil, "\(code): a new view, with no window")
            #expect(rig.view.url == landing, "\(code): \(String(describing: rig.view.url))")
            #expect(try await rig.scrollY() == 3000, "\(code): the scroll position came back")
            #expect(rig.served(target) == 2, "\(code): the restore loaded the page with one GET: \(rig.requests(since: posted))")
            try await Task.sleep(for: .milliseconds(500))
            #expect(posts() == 1 && rig.formRequests(since: posted).isEmpty,
                    "\(code): a form was sent again: \(rig.requests(since: posted))")
            rig.checkUnseen("\(code) replaced")
            print("HOSTING-SWITCH-MEASURE post-redirect-get-\(code) method=\(hidden.method.rawValue) "
                  + "process-changed-at-redirect=\(formProcess.flatMap { a in landedProcess.map { a != $0 } }.map { "\($0)" } ?? "?") "
                  + "restore=\(rig.requests(since: posted))")
            await rig.stop()
        }
    }

    @Test("without network.resource-load-redirects (stubbed, as on a macOS without it) a page a form POST reached through a 303 counts as a POST, the stricter reading: it goes hidden in place, and nothing is sent again",
          .runLimit(.minutes(1)), .runsAlone)
    func postRedirectGetWithoutRedirects() async throws {
        // Stubbed in this test's own engine alone; the test runs alone for its live host window.
        let features = RegistrySwap.ownFeatures()
        RegistrySwap.stub(disabling: .resourceLoadRedirects, in: features)
        let rig = try await rig("post-redirect-unreported", features: features)
        #expect(rig.page.settle.requests.isObserving && !rig.page.settle.requests.readsRedirects)
        let target = "/hosting-switch.html?redirected=1"
        try await rig.submitForm(to: "/see-other?to=" + Self.encoded(target), landingOn: "redirected=1")
        try #require(rig.served(target) == 1, "the redirect was followed with a GET: \(rig.requests(since: 0))")
        let posted = rig.server.served.count
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let view = ObjectIdentifier(rig.view)
        let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(hidden.method == .inPlace && hidden.reason?.contains("the page came from a form submission (POST)") == true
                    && !hidden.willSuspend, "\(hidden)")
        #expect(ObjectIdentifier(rig.view) == view && rig.view.window == nil, "hidden in place")
        try await Task.sleep(for: .seconds(1))
        #expect(rig.served(target) == 1 && rig.formRequests(since: posted).isEmpty, "\(rig.requests(since: posted))")
        await rig.stop()
    }

    @Test("a page a form POST reached through a 307 or 308 redirect (the method and body kept), on the same site or to another (127.0.0.1 to localhost), counts as a form submission: it goes hidden in place, also from the back list, and nothing is posted again",
          .runLimit(.minutes(1)), .runsAlone)
    func postRedirectKeepingMethodRefused() async throws {
        for (status, crossSite) in [(307, false), (308, false), (307, true)] {
            let code = crossSite ? "\(status)x" : "\(status)"
            let rig = try await rig("post-redirect-\(code)")
            let target = "/hosting-switch.html?landed=\(code)"
            let to = crossSite ? "http://localhost:\(rig.server.port)\(target)" : target
            try await rig.submitForm(to: "/redirect?status=\(status)&to=" + Self.encoded(to), landingOn: "landed=\(code)")
            try #require(rig.served(target, method: "POST") == 1, "\(code) kept the POST: \(rig.requests(since: 0))")
            let posted = rig.server.served.count

            _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
            let view = ObjectIdentifier(rig.view)
            let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
            #expect(hidden.method == .inPlace && hidden.reason?.contains("the page came from a form submission (POST)") == true
                        && !hidden.willSuspend, "\(code): \(hidden)")
            #expect(ObjectIdentifier(rig.view) == view && rig.view.window == nil, "\(code): hidden in place")

            // Under a GET page, in the back list: still refused.
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("hosting-switch.html?step=3")), timeout: .seconds(30))
            _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
            let again = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
            #expect(again.method == .inPlace && again.reason?.contains("history holds a page from a form submission") == true,
                    "\(code): \(again)")
            try await Task.sleep(for: .seconds(1))
            #expect(rig.served(target, method: "POST") == 1, "\(code): the form was never sent again")
            #expect(rig.formRequests(since: posted).isEmpty, "\(code): a form was sent again: \(rig.requests(since: posted))")
            await rig.stop()
        }
    }

    @Test("a form POST inside a frame is never sent again: a restore would send it (a history item keeps its frames' form data), so the view goes hidden in place; a frame's POST answered 303 is refused the same way (a frame counts by its original method)",
          .runLimit(.minutes(1)), .runsAlone)
    func framePostNeverResent() async throws {
        FixtureServer.inlinePages.withLock {
            $0["hs-frame-post.html"] = """
                <!doctype html><html><head><meta charset="utf-8"><title>Frame post</title></head><body>
                <p>Frame post</p><iframe id="frame" src="/hs-frame-form.html" width="400" height="200"></iframe>
                </body></html>
                """
            $0["hs-frame-form.html"] = """
                <!doctype html><html><head><meta charset="utf-8"><title>Frame form</title></head><body>
                <form id="form" method="post" action="/hosting-switch.html?framepost=1"><input type="hidden" name="q" value="hs-frame"></form>
                </body></html>
                """
        }
        let framePage = "/hosting-switch.html?framepost=1"
        for (label, action) in [("direct", framePage), ("see-other", "/see-other?to=" + Self.encoded(framePage))] {
            let rig = try await rig("frame-post-\(label)")
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("hs-frame-post.html")), timeout: .seconds(30))
            _ = try await rig.script("""
                const form = document.getElementById('frame').contentDocument.getElementById('form');
                form.action = action;
                setTimeout(() => form.submit(), 0);
                return true
                """, ["action": action])
            let path = String(action.split(separator: "?").first ?? "")
            let posts = { rig.server.served.filter { $0.path == path && $0.method == "POST" }.count }
            let posted = ContinuousClock.now + .seconds(10)
            while posts() == 0 || rig.view.isLoading, ContinuousClock.now < posted { try await Task.sleep(for: .milliseconds(50)) }
            try await Task.sleep(for: .milliseconds(500))
            try #require(posts() == 1, "\(label): the frame posted its form once: \(rig.requests(since: 0))")
            let afterPost = rig.server.served.count
            let frameURL = try await rig.script("return document.getElementById('frame').contentWindow.location.href") as? String
            #expect(frameURL?.hasSuffix(framePage) == true, "\(label): the frame shows the posted page: \(frameURL ?? "?")")
            if label == "see-other" {
                #expect(rig.served(framePage) == 1 && rig.served(framePage, method: "POST") == 0,
                        "the frame followed the 303 with a GET: \(rig.requests(since: 0))")
            }
            _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
            let view = ObjectIdentifier(rig.view)
            let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
            #expect(hidden.method == .inPlace && hidden.reason?.contains("a frame of the tab's pages posted a form (POST)") == true
                        && !hidden.willSuspend, "\(label): \(hidden)")
            #expect(ObjectIdentifier(rig.view) == view && rig.view.window == nil, "\(label): hidden in place")
            try await Task.sleep(for: .seconds(1))
            #expect(posts() == 1, "\(label): the frame's form was never sent again")
            // Still refused on a later page: the POST stays in the tab's history.
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("hosting-switch.html?step=3")), timeout: .seconds(30))
            _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
            let later = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
            #expect(later.method == .inPlace && later.reason?.contains("a frame of the tab's pages posted a form") == true,
                    "\(label): \(later)")
            #expect(posts() == 1)
            #expect(rig.formRequests(since: afterPost).isEmpty, "\(label): a form was sent again: \(rig.requests(since: afterPost))")
            await rig.stop()
        }
    }

    // MARK: Policies and the one-live rule

    @Test("after a replacement every page policy still applies: dialogs held, popups opened as hidden tabs, audio muted, no beep, reads and refs work",
          .runLimit(.minutes(1)), .runsAlone)
    func policiesAfterReplacement() async throws {
        let rig = try await rig("policies")
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let replaced = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        try #require(replaced.method == .replaced, "\(replaced)")

        rig.view.callAsyncJavaScript("setTimeout(() => document.getElementById('confirm').click(), 0); return true", arguments: [:],
                                     in: nil, in: .page, completionHandler: nil)
        let dialog = try await rig.held()
        #expect(dialog.tab == rig.tab && dialog.message == "hs-confirm", "the dialog policy holds it")
        _ = try await rig.engine.answerDialog(.accept(), in: rig.tab)

        let events = try await rig.engine.events(for: rig.session)
        _ = try await rig.engine.evaluate("window.open('/hosting-switch.html?popup=1'); return null", arguments: [:], in: rig.tab,
                                          timeout: .seconds(10))
        var popup: TabID?
        for await event in events {
            if case .tabOpened(let opened, _) = event { popup = opened; break }
        }
        let popupTab = try #require(popup, "the popup policy opened a tab")
        #expect(try await rig.engine.hostingMode(ofTab: popupTab) == .hidden)
        #expect(try rig.engine.webView(of: popupTab).window == nil)
        #expect(try await rig.engine.isAudioMuted(of: rig.session))
        for view in [rig.view, try rig.engine.webView(of: popupTab)] {
            #expect(SPIConfiguration.isMediaDevicesEnabled(in: view.configuration.preferences) == false)
            switch PageAudioMuting.method {
            case .pageMute: #expect(try SPIWebView(view).isPageAudioMuted())
            case .playbackSuspension: #expect(view.configuration.mediaTypesRequiringUserActionForPlayback == .all)
            }
        }
        let content = try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(20))
        #expect(content.body.contains("Bottom of page"))
        await rig.stop()
    }

    @Test("at most one live page per session: a second tab going live takes the first out of the window in place (ofs-ml8.2); session-level live makes later tabs the live one",
          .runLimit(.minutes(1)), .runsAlone)
    func oneLivePerSession() async throws {
        let rig = try await rig("one-live")
        let second = try await rig.engine.openTab(in: rig.session)
        _ = try await rig.engine.navigate(second, to: .url(rig.server.url("hosting-switch.html?step=2")), timeout: .seconds(30))
        _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
        let firstView = ObjectIdentifier(rig.view)
        let reports = try await rig.engine.switchHosting(.live, ofTab: second)
        #expect(reports.map(\.tab) == [rig.tab, second], "the first out of the window, then the second live: \(reports)")
        #expect(reports.first?.method == .inPlace && reports.first?.reason == WebKitSession.liveTabChangedReason
                    && reports.first?.willSuspend == false && reports.last?.method == .inPlace, "\(reports)")
        #expect(ObjectIdentifier(rig.view) == firstView && rig.view.window == nil, "the first tab's view left the window, not navigated")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden)
        #expect(try await rig.engine.hostingMode(ofTab: second) == .live)
        #expect(NSApp.windows.filter { $0 is NativePopupSuppression.HostWindow && $0.isVisible }.count == 1, "one host window")

        // Session level: hidden moves every tab, and replaces the one that left the window in place; live makes the
        // newest live, and each later tab the live one.
        let allHidden = try await rig.engine.switchHosting(.hidden, ofSession: rig.session, liveTab: nil)
        #expect(allHidden.map(\.tab) == [rig.tab, second] && allHidden.allSatisfy { $0.method == .replaced }, "\(allHidden)")
        #expect(try await rig.engine.hostingMode(of: rig.session) == .hidden)
        _ = try await rig.engine.switchHosting(.live, ofSession: rig.session, liveTab: rig.tab)
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)
        #expect(try await rig.engine.hostingMode(ofTab: second) == .hidden)
        let third = try await rig.engine.openTab(in: rig.session)
        #expect(try await rig.engine.hostingMode(ofTab: third) == .live, "a later tab opens as the live one")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .hidden, "and the one live before went back to hidden")
        _ = try await rig.engine.switchHosting(.hidden, ofSession: rig.session, liveTab: nil)
        let fourth = try await rig.engine.openTab(in: rig.session)
        #expect(try await rig.engine.hostingMode(ofTab: fourth) == .hidden, "after session-level hidden, tabs open hidden")
        #expect(try await rig.engine.hostingMode(of: rig.session) == .hidden)
        await rig.stop()
    }

    // MARK: The abandoned-call fallback on a live tab (ofs-zrb)

    /// A page-world call whose page broke its end (`AbandonedCallTests.brokenEnd`) stays open after its timeout. On a live
    /// tab the fallback keeps the view (a live page is not suspended either way) and records that, with its reason, for
    /// `status`; nothing is told, since nothing was loaded again. A switch back to hidden then replaces the view, which
    /// closes the call. The grace is 1 s here, 10 s in the product.
    @Test("a timed-out call the page does not end, on a live tab: the view is kept and that is recorded as an automatic switch; going hidden replaces the view and closes the call",
          .runLimit(.minutes(1)), .runsAlone)
    func abandonedCallOnLiveTab() async throws {
        let rig = try await rig("abandoned-live", abandonedCallGrace: .seconds(1))
        let live = try only(try await rig.engine.switchHosting(.live, ofTab: rig.tab))
        #expect(live.method == .inPlace, "\(live)")
        let liveView = ObjectIdentifier(rig.view)  // not the view itself: the test must not keep it alive
        _ = try await rig.script(AbandonedCallTests.brokenEnd + "; return true")
        await #expect(throws: EngineError.timedOut(operation: "script")) {
            _ = try await rig.engine.evaluate(AbandonedCallTests.heldNeverSettles, arguments: [:], world: .page, in: rig.tab,
                                              timeout: .milliseconds(500))
        }
        let call = try #require(rig.page.recentAbandonedCalls.last)
        let session = try rig.engine.session(rig.session)
        let deadline = ContinuousClock.now + .seconds(15)
        while session.automaticSwitches.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let report = try #require(session.automaticSwitches.last, "the live case was not recorded")
        print("HOSTING-SWITCH-MEASURE abandoned-call-live report=\(report)")
        #expect(report.tab == rig.tab && report.from == .live && report.to == .live && report.method == .unchanged
                    && !report.willSuspend, "\(report)")
        #expect(report.reason?.contains("timed out") == true && report.reason?.contains("the tab is live") == true,
                "\(report.reason ?? "")")
        #expect(call.endFound == false, "the end found the page's broken registry entry")
        #expect(call.isOpen, "the call should still be open on the live view")
        #expect(ObjectIdentifier(rig.view) == liveView, "the live view was replaced")
        #expect(try await rig.engine.hostingMode(ofTab: rig.tab) == .live)
        #expect(try await rig.engine.diagnostics(of: rig.session).automaticSwitches == [report])
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        #expect(!notices.events.contains { if case .pageReloaded = $0 { true } else { false } }, "\(notices.events)")
        rig.checkUnseen("live, after the grace")

        // Back to hidden: the switch replaces the view, and WebKit has no call left once the old view goes.
        let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: rig.tab))
        #expect(hidden.method == .replaced, "\(hidden)")
        let released = ContinuousClock.now + .seconds(10)
        while call.isOpen, ContinuousClock.now < released { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!call.isOpen, "the call is still open after the view was replaced")
        #expect(session.automaticSwitches == [report], "the dev switch is not an automatic one")
        await rig.stop()
    }

    // MARK: Measurement (opt-in)

    /// What a restored `interactionState` sends for a page a form POST reached through a redirect, with the refusal
    /// bypassed: the replacement's own steps (`WebKitSession.replaceView`) run by hand. Each replacement is a fresh view
    /// with no page cache, so a back or forward right after one loads from the network. The cases ending `x` redirect to
    /// another site (from `127.0.0.1` to `localhost` on the same loopback server), where WebKit may move the load to a new
    /// process. Opt-in: `OFFSTAGE_MEASURE_PRG=1 scripts/swiftpm.zsh test --filter HostingSwitchTests/measureRedirectedPostRestore`,
    /// with `OFFSTAGE_MEASURE_PRG_CASES=303x,307x` (for example) to run only some cases. Prints `HOSTING-SWITCH-PRG` lines:
    /// every request the server saw per step, with its method, the main-frame document loads the tracker saw, the web
    /// content process, and what the history item shows.
    @Test("measure: what a restored history sends for a page a form POST reached through a 301, 302, 303, 307 or 308 redirect, on the same site and to another",
          .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_PRG"] == "1"), .runLimit(.minutes(4)), .runsAlone)
    func measureRedirectedPostRestore() async throws {
        let chosen = ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_PRG_CASES"].map { Set($0.split(separator: ",").map(String.init)) }
        for (status, crossSite) in [(303, false), (301, false), (302, false), (307, false), (308, false), (303, true), (307, true)] {
            let code = crossSite ? "\(status)x" : "\(status)"
            if let chosen, !chosen.contains(code) { continue }
            let rig = try await rig("measure-prg-\(code)")
            let target = "/hosting-switch.html?landed=\(code)"
            let to = crossSite ? "http://localhost:\(rig.server.port)\(target)" : target
            let requests = { (from: Int) in
                rig.server.served.dropFirst(from).map { "\($0.method) \($0.target)\($0.contentLength.map { " body=\($0)" } ?? "")" }
            }
            func item(_ label: String) {
                let list = rig.view.backForwardList
                let current = list.currentItem
                let pid = (try? SPIWebView(rig.view).webContentProcessIdentifier()).map { "\($0)" } ?? "-"
                print("""
                    HOSTING-SWITCH-PRG \(code) \(label): item url=\(current?.url.absoluteString ?? "-") \
                    initialURL=\(current?.initialURL.absoluteString ?? "-") back=\(list.backList.map(\.url.query)) \
                    forward=\(list.forwardList.map(\.url.query)) pid=\(pid)
                    """)
            }
            func documents(_ label: String) {
                let tracker = rig.page.settle.requests
                let loads = (tracker.finished + tracker.open.values).filter { $0.kind == .document }.sorted { $0.start < $1.start }
                print("HOSTING-SWITCH-PRG \(code) \(label): document loads \(loads.map { "#\($0.id) \($0.method) \($0.url.host() ?? "?")\($0.url.path())?\($0.url.query() ?? "") main=\($0.isMainFrame.map { "\($0)" } ?? "?") status=\($0.statusCode.map { "\($0)" } ?? "-")" }) "
                      + "lastCommittedDocumentMethod=\(tracker.lastCommittedDocumentMethod ?? "nil") formSubmission=\(rig.page.currentPageCameFromFormSubmission)")
            }
            func page(_ label: String) async throws {
                let reply = try await rig.script("""
                    const entry = performance.getEntriesByType('navigation')[0];
                    return { href: location.search, loadedAt: window.__hs.state.loadedAt, type: entry && entry.type,
                             redirects: entry && entry.redirectCount }
                    """) as? [String: Any] ?? [:]
                print("HOSTING-SWITCH-PRG \(code) \(label): page \(reply.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })")
            }
            /// The replacement's steps with no refusal: a fresh hidden view, the history restored into it.
            func forceReplace(_ label: String) async throws {
                let session = try rig.engine.session(rig.session)
                let tab = rig.page
                let old = tab.webView
                let state = try #require(old.interactionState, "WebKit gave a history state")
                let before = rig.server.served.count
                let replacement = try WebViewFactory.makeReplacementWebView(replacing: old, startsMuted: session.isAudioMuted, hosting: .hidden,
                                                                            domPasteGate: session.domPasteGate)
                _ = tab.swapView(to: replacement, hosting: .hidden)
                let load = tab.watchRestoreLoad()
                replacement.interactionState = state
                let next = await tab.followLoad(load, wait: WebKitSession.restoreLoadWait)
                try await Task.sleep(for: .seconds(1))
                let outcome = if case .loaded = next { "loaded" } else { "\(next)" }
                print("HOSTING-SWITCH-PRG \(code) \(label): restore \(outcome) requests=\(requests(before))")
                item(label)
                try await page(label)
                documents(label)
            }
            func go(_ step: NavigationTarget, _ label: String) async throws {
                let before = rig.server.served.count
                _ = try await rig.engine.navigate(rig.tab, to: step, timeout: .seconds(30))
                try await Task.sleep(for: .milliseconds(500))
                print("HOSTING-SWITCH-PRG \(code) \(label): url=\(rig.view.url?.query ?? "-") requests=\(requests(before))")
                try await page(label)
            }

            item("before submit")
            _ = try await rig.script("""
                const form = document.getElementById('post');
                form.action = '/redirect?status=' + status + '&to=' + encodeURIComponent(to);
                setTimeout(() => form.submit(), 0);
                return true
                """, ["status": status, "to": to])
            let landed = ContinuousClock.now + .seconds(10)
            while rig.view.url?.query != "landed=\(code)" || rig.view.isLoading, ContinuousClock.now < landed {
                try await Task.sleep(for: .milliseconds(50))
            }
            try await Task.sleep(for: .milliseconds(300))
            print("HOSTING-SWITCH-PRG \(code) submit: \(requests(0))")
            item("after submit")
            try await page("after submit")
            documents("after submit")

            // The page made live, then replaced: the restore of the redirected page itself.
            _ = try await rig.engine.switchHosting(.live, ofTab: rig.tab)
            try await forceReplace("R1 current=landed")
            // Back off it, a fresh view, then forward onto it: no page cache in the fresh view.
            try await go(.back, "R1 back")
            try await forceReplace("R2 current=step1, landed forward")
            try await go(.forward, "R2 forward onto landed")
            // A page on top, a fresh view, then back onto it.
            try await go(.url(rig.server.url("hosting-switch.html?step=3")), "R2 to step3")
            try await forceReplace("R3 current=step3, landed back")
            try await go(.back, "R3 back onto landed")
            await rig.stop()
        }
    }
}
