import AppKit
import CoreGraphics
import Foundation
import ObjectiveC
import OffstageEngine
import SPIGuard
import Synchronization
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// One window per session (ofs-ml8.2, `Sources/WebKitEngine/SessionWindow.swift`): a session's live views (the live tab
/// and its live popups) share one parked host window, which exists only while one does; a hidden page stays windowless.
/// Showing another view of the window, and moving a page in or out of it, never navigates and keeps the page's state and
/// scroll offset; changing the session's live tab leaves the old one un-navigated; NSEvents still land on a covered opener.
///
/// Pages: `handoff.html` (spike 10's page: it mirrors a boot id made at load, a load counter in `sessionStorage`, the
/// counter's clicks and visibility changes into `data-` attributes) and `script-input.html` for input. Measurements are
/// printed as `SESSION-WINDOW-MEASURE` lines.
///
/// Safety: live views sit in the parked session window (alpha 0, far off every display, never key, never ordered front);
/// `DisplaySentinel` samples this process's windows every 10 ms for each whole test and exits the process the moment one
/// is anywhere with alpha above zero, or stays on a display at alpha 0 past `DisplayRule.grace` (a display wake moves a
/// parked window onto a display for the moments before `ParkedWindowGuard` moves it back: ofs-hhq). Nothing is revealed, ordered front or made key, the app
/// is never activated, no picker or WebAuthn control is touched, no sound plays and the clipboard is never used. Every test
/// runs alone (`.runsAlone`): a live window is ordered in, which other suites' "no window visible" checks would see.
@MainActor
@Suite("Session window", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct SessionWindowTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    // MARK: The display sentinel

    /// What the sentinel makes of one sample of this process's ordered-in windows (ofs-hhq). Pure, so the rule is tested
    /// without a window. A window with alpha above 0.01 anywhere ends the run at once. An alpha-0 window on a display is
    /// what macOS makes of a parked window when a display wakes or the arrangement changes (`ParkedWindowGuard`, ofs-faf.23):
    /// it is neither seen nor hit, and the guard moves it back at once on the event and again `settleDelay` later. So it is
    /// tolerated for `grace` from when it was first seen there, and ends the run once it has stayed longer.
    struct DisplayRule {
        /// The guard's two moves (at once, and `ParkedWindowGuard.settleDelay`, 500 ms, later) plus 500 ms of margin for
        /// the 10 ms samples, the main thread and the window server. A literal, as the guard's constant is main-actor
        /// isolated and the sentinel samples off the main thread; `displayRule` checks the two agree.
        static let grace: Duration = .milliseconds(1000)

        struct Window: Equatable {
            var number: Int
            var alpha: Double
            var onDisplay: Bool
            var text: String
        }

        enum Verdict: Equatable {
            case clear
            /// Alpha-0 windows on a display, within the grace: each with how long it has been there.
            case tolerated([(window: Window, stayed: Duration)])
            case abort(String)

            static func == (lhs: Self, rhs: Self) -> Bool {
                switch (lhs, rhs) {
                case (.clear, .clear): true
                case (.tolerated(let a), .tolerated(let b)): a.map(\.window) == b.map(\.window) && a.map(\.stayed) == b.map(\.stayed)
                case (.abort(let a), .abort(let b)): a == b
                default: false
                }
            }
        }

        /// When each alpha-0 window now on a display was first seen there; a window that left is forgotten.
        private(set) var firstOnDisplay: [Int: ContinuousClock.Instant] = [:]

        mutating func judge(_ windows: [Window], at now: ContinuousClock.Instant) -> Verdict {
            if let visible = windows.first(where: { $0.alpha > 0.01 }) {
                return .abort("\(visible.text) is not transparent")
            }
            let parkedOnDisplay = windows.filter(\.onDisplay)
            let numbers = Set(parkedOnDisplay.map(\.number))
            firstOnDisplay = firstOnDisplay.filter { numbers.contains($0.key) }
            var tolerated: [(window: Window, stayed: Duration)] = []
            for window in parkedOnDisplay {
                let since = firstOnDisplay[window.number] ?? now
                firstOnDisplay[window.number] = since
                let stayed = now - since
                if stayed > Self.grace {
                    return .abort("\(window.text) stayed on a display for \(stayed), past the \(Self.grace) the parking guard has to move it back")
                }
                tolerated.append((window, stayed))
            }
            return tolerated.isEmpty ? .clear : .tolerated(tolerated)
        }
    }

    /// Fails the run the moment a window of this process is ordered in with alpha above 0.01, anywhere, or stays on a
    /// display at alpha 0 past `DisplayRule.grace` (the acceptance's "CGWindowList never shows the window on a display",
    /// less the moments macOS itself moves a parked window onto a display at a display wake: ofs-hhq). Stricter than
    /// `NativeSurfaceTests.ScreenSentinel`, which lets an alpha-0 window pass. Each line it prints carries the wall-clock
    /// time, to be matched with `pmset -g log`.
    final class DisplaySentinel: Sendable {
        private final class State: Sendable {
            let samples = Mutex(0)
            let rule = Mutex(DisplayRule())
            /// Windows tolerated on a display at alpha 0, counted once per stay.
            let tolerated = Mutex(0)
        }

        nonisolated(unsafe) private let timer: DispatchSourceTimer
        private let state = State()

        init(label: String) {
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
            self.timer = timer
            let state = state
            timer.schedule(deadline: .now(), repeating: .milliseconds(10))
            timer.setEventHandler {
                let windows = Self.ownWindows()
                let now = ContinuousClock.now
                let (verdict, before) = state.rule.withLock { rule in
                    let before = rule.firstOnDisplay
                    return (rule.judge(windows, at: now), before)
                }
                switch verdict {
                case .abort(let reason):
                    Self.say("SESSION-WINDOW-ABORT \(label) at \(Self.wallClock()): \(reason); exiting")
                    exit(3)
                case .tolerated(let seen):
                    for entry in seen where before[entry.window.number] == nil {
                        state.tolerated.withLock { $0 += 1 }
                        Self.say("SESSION-WINDOW-TOLERATED \(label) at \(Self.wallClock()): \(entry.window.text) on a display; "
                                 + "the parking guard has \(DisplayRule.grace) to move it back")
                    }
                case .clear:
                    break
                }
                let after = state.rule.withLock { $0.firstOnDisplay }
                for (number, since) in before where after[number] == nil {
                    Self.say("SESSION-WINDOW-TOLERATED \(label) at \(Self.wallClock()): window \(number) left the display after \(now - since)")
                }
                state.samples.withLock { $0 += 1 }
            }
            timer.resume()
        }

        var samples: Int { state.samples.withLock { $0 } }

        /// How many times an alpha-0 window was tolerated on a display.
        var toleratedStays: Int { state.tolerated.withLock { $0 } }

        func stop() { timer.cancel() }

        private static func say(_ line: String) {
            FileHandle.standardError.write(Data((line + "\n").utf8))
        }

        private static func wallClock() -> String {
            Date.now.ISO8601Format(.iso8601.year().month().day().time(includingFractionalSeconds: true))
        }

        /// This process's ordered-in windows below the status bar level that meet a display or are not transparent. Every
        /// online display counts, asleep ones included: a window on a sleeping display shows when it wakes, and the active
        /// list leaves a sleeping display out, so a window there went unseen until the wake (ofs-hhq).
        nonisolated static func ownWindows() -> [DisplayRule.Window] {
            var count: UInt32 = 0
            CGGetOnlineDisplayList(0, nil, &count)
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            CGGetOnlineDisplayList(count, &ids, &count)
            let displays = ids.prefix(Int(count)).map(CGDisplayBounds)
            let statusBarLevel = Int(CGWindowLevelForKey(.statusWindow))
            let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            return listed.compactMap { window in
                guard (window[kCGWindowOwnerPID as String] as? Int32) == getpid(),
                      (window[kCGWindowLayer as String] as? Int ?? 0) < statusBarLevel else { return nil }
                let bounds = (window[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .null
                let alpha = window[kCGWindowAlpha as String] as? Double ?? 1
                let onDisplay = displays.contains(where: { $0.intersects(bounds) })
                guard alpha > 0.01 || onDisplay else { return nil }
                let number = window[kCGWindowNumber as String] as? Int ?? -1
                return DisplayRule.Window(number: number, alpha: alpha, onDisplay: onDisplay, text: "window \(number) \(bounds) alpha \(alpha)")
            }
        }

        /// The old name: every window the rule looks at, as text.
        nonisolated static func ownWindowsOnDisplays() -> [String] { ownWindows().map(\.text) }

        /// Whether the window server lists `number` among this process's ordered-in windows.
        nonisolated static func isListedOnScreen(_ number: Int) -> Bool {
            let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            return listed.contains { ($0[kCGWindowNumber as String] as? Int) == number && ($0[kCGWindowOwnerPID as String] as? Int32) == getpid() }
        }

        /// Waits up to `limit` for the window server to stop listing `number` (a close reaches it a moment later). Returns
        /// whether it did, and how long that took.
        static func waitUntilUnlisted(_ number: Int, limit: Duration = .seconds(3)) async -> (gone: Bool, after: Duration) {
            let started = ContinuousClock.now
            while isListedOnScreen(number) {
                guard ContinuousClock.now - started < limit else { return (false, ContinuousClock.now - started) }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return (true, ContinuousClock.now - started)
        }
    }

    /// Orders out every host window this process still has if a test ended without `Rig.stop()`, so no other suite sees one.
    @MainActor
    final class Guardian {
        var stopped = false

        isolated deinit {
            guard !stopped else { return }
            for window in NSApp.windows where window is NativePopupSuppression.HostWindow { window.orderOut(nil) }
        }
    }

    /// What `handoff.html` mirrors, and what the page reads of itself.
    struct PageState: Equatable, CustomStringConvertible {
        var bootID: String
        var loads: String
        var count: String
        var sentinel: String
        var history: Int
        var timeOrigin: Double
        var scrollY: Double

        var description: String {
            "boot \(bootID.prefix(8)) loads \(loads) count \(count) sentinel \(sentinel) history \(history) scrollY \(scrollY)"
        }

        /// The same page: everything equal, `timeOrigin` within 5 ms (a 1 ms-resolution clock value, spike 10).
        func isSamePage(as other: PageState) -> Bool {
            bootID == other.bootID && loads == other.loads && count == other.count && sentinel == other.sentinel
                && history == other.history && abs(timeOrigin - other.timeOrigin) <= 5
        }
    }

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let server: FixtureServer
        let sentinel: DisplaySentinel
        let guardian: Guardian
        let activation = NSEventInputTests.ActivationWatch()
        let beeps = AppKitPatches.suppressedBeepCount
        let menus = MenuWatch()

        func session() async throws -> SessionID {
            try await engine.createSession(SessionOptions(storage: .ephemeral))
        }

        /// A new tab of `session`, hosted as the session's switch asks, on `page`.
        func tab(in session: SessionID, page path: String) async throws -> TabID {
            let tab = try await engine.openTab(in: session)
            _ = try await engine.navigate(tab, to: .url(server.url(path)), timeout: .seconds(30))
            return tab
        }

        func view(_ tab: TabID) -> WKWebView { try! engine.webView(of: tab) }
        func page(_ tab: TabID) -> WebKitTab { try! engine.tab(tab) }
        func sessionWindow(_ session: SessionID) -> SessionWindow { try! engine.session(session).sessionWindow }
        func window(of session: SessionID) -> NSWindow? { sessionWindow(session).window }

        /// The process's ordered-in host windows: one per session with a live page.
        var hostWindows: [NSWindow] { NSApp.windows.filter { $0 is NativePopupSuppression.HostWindow && $0.isVisible } }

        func script(_ body: String, in tab: TabID, _ arguments: [String: Any] = [:]) async throws -> Any? {
            try await view(tab).callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: .page)
        }

        /// `handoff.html`'s state as the page holds it.
        func state(_ tab: TabID) async throws -> PageState {
            let body = """
                const d = document.documentElement.dataset;
                return JSON.stringify({ bootID: d.bootId, loads: d.loads, count: d.count,
                  sentinel: document.getElementById('sentinel').value, history: history.length,
                  timeOrigin: performance.timeOrigin, scrollY: scrollY });
                """
            let text = try await script(body, in: tab) as? String ?? "{}"
            let fields = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] ?? [:]
            return PageState(bootID: fields["bootID"] as? String ?? "?", loads: fields["loads"] as? String ?? "?",
                             count: fields["count"] as? String ?? "?", sentinel: fields["sentinel"] as? String ?? "?",
                             history: fields["history"] as? Int ?? -1, timeOrigin: fields["timeOrigin"] as? Double ?? -1,
                             scrollY: fields["scrollY"] as? Double ?? -1)
        }

        /// The page's visibility now and how many `visibilitychange` events it has seen.
        func visibility(_ tab: TabID) async throws -> (state: String, changes: Int) {
            let reply = try await script("return [document.visibilityState, Number(document.documentElement.dataset.visibilityChanges)]",
                                         in: tab) as? [Any] ?? []
            return (reply.first as? String ?? "?", reply.last as? Int ?? -1)
        }

        /// Puts state into a `handoff.html` tab: a sentinel value, `clicks` counter clicks and a scroll offset.
        func prepare(_ tab: TabID, sentinel value: String, clicks: Int, scrollY: Int) async throws {
            _ = try await script("""
                document.getElementById('sentinel').value = value;
                for (let i = 0; i < clicks; i++) document.getElementById('counter').click();
                scrollTo(0, y);
                return scrollY;
                """, in: tab, ["value": value, "clicks": clicks, "y": scrollY])
        }

        /// Opens a popup from `opener`'s page (a script call carries a user gesture) and returns its tab.
        func popup(from opener: TabID, session: SessionID, path: String) async throws -> TabID {
            let events = try await engine.events(for: session)
            _ = try await engine.evaluate("window.open(path); return null", arguments: ["path": .string(path)], in: opener,
                                          timeout: .seconds(10))
            for await event in events {
                if case .tabOpened(let opened, _) = event {
                    let deadline = ContinuousClock.now + .seconds(15)
                    while view(opened).url == nil || view(opened).isLoading, ContinuousClock.now < deadline {
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    return opened
                }
            }
            throw EngineError.timedOut(operation: "waiting for the popup")
        }

        func served(_ path: String) -> Int { server.served.filter { $0.path == path }.count }

        /// The window is the parked, transparent, click-through host window with every policy.
        func checkPolicy(_ window: NSWindow, _ step: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(window is NativePopupSuppression.HostWindow, "\(step): \(type(of: window))", sourceLocation: sourceLocation)
            #expect(window.styleMask == [.borderless], "\(step): style \(window.styleMask)", sourceLocation: sourceLocation)
            #expect(window.frame.origin == SessionWindow.parkedOrigin, "\(step): at \(window.frame)", sourceLocation: sourceLocation)
            #expect(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) }, "\(step): on a display", sourceLocation: sourceLocation)
            // The window server's copy too, which AppKit's frame does not always match (ofs-n7m); a window it does not list
            // yet (AppKit sends a new one at the end of the run loop's turn) is not on a display either.
            let listed = ParkedWindowGuard.windowServerBounds(of: window)
            #expect(listed.map { !ParkedWindowGuard.meetsAnyDisplay($0) } ?? true,
                    "\(step): the window server lists it on a display at \(String(describing: listed))", sourceLocation: sourceLocation)
            #expect(window.alphaValue == 0 && window.ignoresMouseEvents, "\(step): not transparent and click-through", sourceLocation: sourceLocation)
            #expect(!window.canBecomeKey && !window.canBecomeMain && !window.isKeyWindow, "\(step): key", sourceLocation: sourceLocation)
            #expect(window.sharingType == .none, "\(step): sharing \(window.sharingType)", sourceLocation: sourceLocation)
            #expect(window.collectionBehavior.isSuperset(of: [.transient, .ignoresCycle]), "\(step): \(window.collectionBehavior)",
                    sourceLocation: sourceLocation)
            #expect(window.animationBehavior == .none && window.level == .normal, "\(step): animation or level", sourceLocation: sourceLocation)
            #expect(window.isVisible, "\(step): not ordered in, so its pages would report hidden", sourceLocation: sourceLocation)
        }

        /// Nothing reached the person: no window on a display or visible but a transparent host window, the process never
        /// active, no key window, no panel or menu, no beep anywhere in the process.
        func checkUnseen(_ step: String, deliberateBeeps: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(DisplaySentinel.ownWindowsOnDisplays().isEmpty, "\(step): a window on a display", sourceLocation: sourceLocation)
            let visible = NSApp.windows.filter { $0.isVisible && !($0 is NativePopupSuppression.HostWindow && $0.alphaValue == 0) }
            #expect(visible.isEmpty, "\(step): visible \(visible)", sourceLocation: sourceLocation)
            #expect(!NSRunningApplication.current.isActive && !NSApp.isActive && activation.activations == 0,
                    "\(step): the test process became active", sourceLocation: sourceLocation)
            #expect(NSApp.keyWindow == nil && NSApp.windows.allSatisfy { !$0.isKeyWindow }, "\(step): a key window",
                    sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel } && NSApp.modalWindow == nil, "\(step): a panel or modal",
                    sourceLocation: sourceLocation)
            #expect(menus.trackingStarts == 0, "\(step): a menu began to track", sourceLocation: sourceLocation)
            #expect(AppKitPatches.suppressedBeepCount == beeps + deliberateBeeps, "\(step): a beep in the process",
                    sourceLocation: sourceLocation)
        }

        func stop(deliberateBeeps: Int = 0, sourceLocation: SourceLocation = #_sourceLocation) async {
            checkUnseen("end", deliberateBeeps: deliberateBeeps, sourceLocation: sourceLocation)
            #expect(!InjectionScope.isInjecting, "an injection span was left open", sourceLocation: sourceLocation)
            for session in engine.sessions.keys { try? await engine.unload(session, depth: .releasePages) }
            #expect(hostWindows.isEmpty, "a host window is left: \(hostWindows)", sourceLocation: sourceLocation)
            guardian.stopped = true
            server.stop()
            #expect(sentinel.samples > 0, "the sentinel never sampled", sourceLocation: sourceLocation)
            sentinel.stop()
        }
    }

    /// A rig with no session yet. A test canceled before it starts (the hang backstop ran out while it waited for the
    /// registry lock) makes nothing.
    private func rig(_ label: String) async throws -> Rig {
        try Task.checkCancellation()
        let sentinel = DisplaySentinel(label: label)
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.actionabilityCap = .zero
        _ = WebViewFactory.agentWorld
        return Rig(engine: engine, server: server, sentinel: sentinel, guardian: Guardian())
    }

    private func only(_ reports: [HostingSwitchReport], sourceLocation: SourceLocation = #_sourceLocation) throws -> HostingSwitchReport {
        try #require(reports.count == 1, "\(reports)", sourceLocation: sourceLocation)
        return reports[0]
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private static func summary(_ values: [Double]) -> String {
        guard !values.isEmpty else { return "n/a" }
        let sorted = values.sorted()
        func at(_ fraction: Double) -> Double { sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded()))] }
        return String(format: "min %.1f p50 %.1f p95 %.1f max %.1f ms (n=%d)", sorted[0], at(0.5), at(0.95), sorted[sorted.count - 1],
                      sorted.count)
    }

    private static func probeText(_ probe: RenderingProbe?) -> String {
        probe.map { "\($0.visibility)@\(String(format: "%.1f", $0.framesPerSecond))fps" } ?? "no-answer"
    }

    // MARK: The sentinel at a display wake (ofs-hhq)

    @Test("the display rule ends the run on any visible window at once, and on an alpha-0 window on a display only once it stays past the grace",
          .runLimit(.seconds(5)))
    func displayRule() {
        let start = ContinuousClock.now
        func at(_ ms: Int) -> ContinuousClock.Instant { start + .milliseconds(ms) }
        let parked = DisplayRule.Window(number: 7, alpha: 0, onDisplay: true, text: "window 7")
        let other = DisplayRule.Window(number: 8, alpha: 0, onDisplay: true, text: "window 8")
        let visibleOff = DisplayRule.Window(number: 9, alpha: 1, onDisplay: false, text: "window 9")
        let grace = DisplayRule.grace
        #expect(grace == ParkedWindowGuard.settleDelay + .milliseconds(500))

        var rule = DisplayRule()
        #expect(rule.judge([], at: at(0)) == .clear)
        #expect(rule.judge([visibleOff], at: at(0)) == .abort("window 9 is not transparent"), "visible anywhere: at once")
        #expect(rule.judge([DisplayRule.Window(number: 9, alpha: 0.5, onDisplay: true, text: "window 9")], at: at(0))
                == .abort("window 9 is not transparent"))

        rule = DisplayRule()
        #expect(rule.judge([parked], at: at(0)) == .tolerated([(parked, .zero)]), "alpha 0 on a display: tolerated")
        #expect(rule.judge([parked], at: at(500)) == .tolerated([(parked, .milliseconds(500))]))
        #expect(rule.judge([parked], at: start + grace) == .tolerated([(parked, grace)]), "the grace itself is allowed")
        guard case .abort(let reason) = rule.judge([parked], at: start + grace + .milliseconds(1)) else {
            Issue.record("an alpha-0 window past the grace must end the run")
            return
        }
        #expect(reason.hasPrefix("window 7 stayed on a display for"), "\(reason)")

        // Leaving the display forgets the window: a later stay starts its own grace.
        rule = DisplayRule()
        _ = rule.judge([parked], at: at(0))
        #expect(rule.judge([], at: at(900)) == .clear)
        #expect(rule.firstOnDisplay.isEmpty)
        #expect(rule.judge([parked], at: at(1500)) == .tolerated([(parked, .zero)]))
        #expect(rule.judge([parked], at: at(2400)) == .tolerated([(parked, .milliseconds(900))]))

        // Each window has its own grace; a visible one ends it whatever else is tolerated.
        rule = DisplayRule()
        _ = rule.judge([parked], at: at(0))
        #expect(rule.judge([parked, other], at: at(800)) == .tolerated([(parked, .milliseconds(800)), (other, .zero)]))
        #expect(rule.judge([other], at: at(1700)) == .tolerated([(other, .milliseconds(900))]), "window 7 left in time")
        #expect(rule.judge([other, visibleOff], at: at(1710)) == .abort("window 9 is not transparent"))
    }

    @Test("a display wake that moves the parked session window onto a display at alpha 0 is tolerated while the parking guard moves it back, and the run goes on",
          .runLimit(.minutes(1)), .runsAlone)
    func displayWakeTolerated() async throws {
        let rig = try await rig("display-wake")
        let session = try await rig.session()
        let tab = try await rig.tab(in: session, page: "handoff.html?s=wake")
        _ = try only(try await rig.engine.switchHosting(.live, ofTab: tab))
        let window = try #require(rig.window(of: session), "a live page makes the session window")
        let parkingGuard = try #require(rig.sessionWindow(session).parkingGuard)
        #expect(window.frame.origin == SessionWindow.parkedOrigin && window.alphaValue == 0 && window.ignoresMouseEvents)
        let moved = parkingGuard.repositionCount
        let stays = rig.sentinel.toleratedStays

        // What macOS does at a display wake: the parked window lands on a display, still transparent and click-through,
        // and the wake notification follows. It is never ordered front, made key or given alpha.
        let screen = try #require(NSScreen.screens.first?.frame, "a display")
        window.setFrameOrigin(NSPoint(x: screen.minX + 240, y: screen.minY + 56))
        #expect(window.alphaValue == 0 && window.ignoresMouseEvents && !window.isKeyWindow)
        let deadline = ContinuousClock.now + .milliseconds(400)
        while rig.sentinel.toleratedStays == stays, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(rig.sentinel.toleratedStays == stays + 1, "the sentinel saw the window on the display and let it be")
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: NSWorkspace.shared)
        try await Task.sleep(for: .milliseconds(20))
        #expect(window.frame.origin == SessionWindow.parkedOrigin, "the guard moved it back")
        #expect(parkingGuard.repositionCount == moved + 1)
        #expect(DisplaySentinel.ownWindows().allSatisfy { !$0.onDisplay && $0.alpha <= 0.01 }, "\(DisplaySentinel.ownWindowsOnDisplays())")

        // Past the guard's second look and the grace: the process is still here, and nothing else moved.
        try await Task.sleep(for: DisplayRule.grace + .milliseconds(100))
        #expect(parkingGuard.repositionCount == moved + 1)
        #expect(rig.sentinel.toleratedStays == stays + 1)
        rig.checkPolicy(window, "after the wake")
        await rig.stop()
    }

    // MARK: One window per session

    @Test("one window per session: none while every page is hidden, one holding the live tab and its live popup, one per live session; parked, transparent, click-through, never key, sharing none, transient and ignoresCycle",
          .runLimit(.minutes(1)), .runsAlone)
    func oneWindowPerSession() async throws {
        let rig = try await rig("one-window")
        let a = try await rig.session()
        let opener = try await rig.tab(in: a, page: "handoff.html?s=a")
        let allHidden = try await rig.session()
        let hiddenTab = try await rig.tab(in: allHidden, page: "handoff.html?s=h")
        #expect(rig.hostWindows.isEmpty, "every page hidden: no window")
        #expect(rig.window(of: a) == nil && rig.window(of: allHidden) == nil && rig.view(opener).window == nil)

        let live = try only(try await rig.engine.switchHosting(.live, ofTab: opener))
        #expect(live.method == .inPlace && live.visibility == "visible" && (live.framesPerSecond ?? 0) >= 55, "\(live)")
        let windowA = try #require(rig.window(of: a), "a live page makes the session window")
        #expect(rig.hostWindows.map(ObjectIdentifier.init) == [ObjectIdentifier(windowA)], "one window")
        #expect(rig.view(opener).window === windowA && SessionWindow.views(in: windowA) == [rig.view(opener)])
        rig.checkPolicy(windowA, "one live tab")

        // The live page's popup joins its window, at the front.
        let popup = try await rig.popup(from: opener, session: a, path: "/handoff.html?s=popup")
        #expect(try await rig.engine.hostingMode(ofTab: popup) == .live, "a live page's popup is live")
        #expect(rig.hostWindows.count == 1, "the popup is in its opener's window: \(rig.hostWindows)")
        #expect(rig.view(popup).window === windowA)
        #expect(SessionWindow.views(in: windowA) == [rig.view(opener), rig.view(popup)], "the popup in front of its opener")
        #expect(try rig.engine.shownTab(in: a) == popup)
        #expect(rig.sessionWindow(a).windowsMade == 1, "the window was made once")

        // What a covered view reports, and what showing it changes (measured).
        let openerChangesBefore = try await rig.visibility(opener).changes
        let popupChangesBefore = try await rig.visibility(popup).changes
        let coveredOpener = await rig.page(opener).probeRendering()
        let frontPopup = await rig.page(popup).probeRendering()
        try await rig.engine.showTab(opener)
        #expect(try rig.engine.shownTab(in: a) == opener)
        #expect(SessionWindow.views(in: windowA) == [rig.view(popup), rig.view(opener)], "showing reorders the views")
        let shownOpener = await rig.page(opener).probeRendering()
        let coveredPopup = await rig.page(popup).probeRendering()
        let openerChangesAfter = try await rig.visibility(opener).changes
        let popupChangesAfter = try await rig.visibility(popup).changes
        print("""
            SESSION-WINDOW-MEASURE covered opener=\(Self.probeText(coveredOpener)) front popup=\(Self.probeText(frontPopup)) \
            then shown opener=\(Self.probeText(shownOpener)) covered popup=\(Self.probeText(coveredPopup)) \
            visibilitychange opener \(openerChangesBefore)->\(openerChangesAfter) popup \(popupChangesBefore)->\(popupChangesAfter)
            """)
        #expect(coveredOpener?.visibility == "visible" && coveredPopup?.visibility == "visible",
                "a covered view in the session window reports visible (measured)")
        #expect(openerChangesAfter == openerChangesBefore && popupChangesAfter == popupChangesBefore,
                "showing a view changes neither page's visibility")

        // A second live session: a second window. The all-hidden session still has none.
        let b = try await rig.session()
        let other = try await rig.tab(in: b, page: "handoff.html?s=b")
        _ = try await rig.engine.switchHosting(.live, ofTab: other)
        let windowB = try #require(rig.window(of: b))
        #expect(windowB !== windowA && rig.hostWindows.count == 2, "two live sessions, two windows: \(rig.hostWindows)")
        #expect(SessionWindow.views(in: windowB) == [rig.view(other)])
        rig.checkPolicy(windowB, "second session")
        rig.checkPolicy(windowA, "first session with a popup")
        #expect(rig.window(of: allHidden) == nil && rig.view(hiddenTab).window == nil, "the all-hidden session has no window")
        rig.checkUnseen("two live sessions")

        // Back to hidden, session by session: each window closes with its last live view.
        _ = try await rig.engine.switchHosting(.hidden, ofSession: a, liveTab: nil)
        #expect(rig.window(of: a) == nil, "the session no longer has a window")
        #expect(!windowA.isVisible, "the window is ordered out")
        #expect(await DisplaySentinel.waitUntilUnlisted(windowA.windowNumber).gone, "the window server dropped it")
        #expect(rig.hostWindows.count == 1)
        _ = try await rig.engine.switchHosting(.hidden, ofSession: b, liveTab: nil)
        #expect(rig.hostWindows.isEmpty, "every page hidden again: no window")
        await rig.stop()
    }

    // MARK: Tab switching

    @Test("tab switching never navigates: showing the opener and its popup in turn 10 times leaves both pages' navigation and load counts, history, form value, JS state and scroll offset as they were",
          .runLimit(.minutes(1)), .runsAlone)
    func tabSwitching() async throws {
        let rig = try await rig("tab-switching")
        let session = try await rig.session()
        let opener = try await rig.tab(in: session, page: "handoff.html?s=opener")
        _ = try await rig.engine.switchHosting(.live, ofTab: opener)
        let popup = try await rig.popup(from: opener, session: session, path: "/handoff.html?s=popup")
        try await rig.prepare(opener, sentinel: "sentinel-opener", clicks: 3, scrollY: 1234)
        try await rig.prepare(popup, sentinel: "sentinel-popup", clicks: 2, scrollY: 777)
        try await Task.sleep(for: .milliseconds(300))
        let before = (opener: try await rig.state(opener), popup: try await rig.state(popup))
        let commits = (opener: rig.page(opener).mainFrameCommits, popup: rig.page(popup).mainFrameCommits)
        let served = (opener: rig.served("/handoff.html"), all: rig.server.served.count)
        let changes = (opener: try await rig.visibility(opener).changes, popup: try await rig.visibility(popup).changes)
        #expect(before.opener.scrollY == 1234 && before.popup.scrollY == 777, "\(before)")

        var elapsed: [Double] = []
        for step in 1...10 {
            let target = step.isMultiple(of: 2) ? popup : opener
            let started = ContinuousClock.now
            try await rig.engine.showTab(target)
            elapsed.append(Self.milliseconds(ContinuousClock.now - started))
            #expect(try rig.engine.shownTab(in: session) == target, "step \(step)")
            let now = (opener: try await rig.state(opener), popup: try await rig.state(popup))
            #expect(now.opener.isSamePage(as: before.opener) && now.popup.isSamePage(as: before.popup), "step \(step): \(now) vs \(before)")
            #expect(now.opener.scrollY == 1234 && now.popup.scrollY == 777, "step \(step): scroll \(now)")
        }
        try await Task.sleep(for: .milliseconds(1500))
        let after = (opener: try await rig.state(opener), popup: try await rig.state(popup))
        #expect(after.opener.isSamePage(as: before.opener) && after.popup.isSamePage(as: before.popup), "1.5 s later: \(after)")
        #expect(after.opener.scrollY == 1234 && after.popup.scrollY == 777, "1.5 s later: \(after)")
        #expect(rig.page(opener).mainFrameCommits == commits.opener && rig.page(popup).mainFrameCommits == commits.popup,
                "no navigation")
        #expect(rig.served("/handoff.html") == served.opener && rig.server.served.count == served.all, "nothing loaded")
        let changesAfter = (opener: try await rig.visibility(opener).changes, popup: try await rig.visibility(popup).changes)
        #expect(changesAfter.opener == changes.opener && changesAfter.popup == changes.popup, "no visibility change: \(changesAfter)")
        #expect(rig.sessionWindow(session).windowsMade == 1)
        print("SESSION-WINDOW-MEASURE tab-switching showTab \(Self.summary(elapsed)) visibilitychange-delta "
            + "opener=\(changesAfter.opener - changes.opener) popup=\(changesAfter.popup - changes.popup)")
        rig.checkUnseen("tab switching")
        await rig.stop()
    }

    // MARK: Reparenting

    /// Opt-in, like the other measurement tests, because it asserts almost nothing and every other test waits while it runs
    /// alone: `OFFSTAGE_MEASURE_SESSION_WINDOW=1 scripts/swiftpm.zsh test --filter SessionWindowTests`.
    @Test("an attach measured without the scroll keep (WebKit's own behavior, spike 10's question), and the AppKit attach and detach cost",
          .enabled(if: ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_SESSION_WINDOW"] == "1"), .runLimit(.minutes(2)), .runsAlone)
    func rawAttachMeasure() async throws {
        let rig = try await rig("raw-attach")
        let session = try await rig.session()
        let tab = try await rig.tab(in: session, page: "handoff.html?s=raw")
        _ = try await rig.script("scrollTo(0, 1234); return scrollY", in: tab)
        // As spike 10 did: the page's process suspended before the first attach (an idle agent page is).
        let pid = try SPIWebView(rig.view(tab)).webContentProcessIdentifier()
        let waitStarted = ContinuousClock.now
        var suspended = false
        while ContinuousClock.now - waitStarted < .seconds(30) {
            if try await rig.engine.diagnostics(of: session).processes.first(where: { $0.pid == Int(pid) })?.state == .suspended {
                suspended = true
                break
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        print("SESSION-WINDOW-MEASURE raw suspended-before-first-attach=\(suspended) after \(Int(Self.milliseconds(ContinuousClock.now - waitStarted))) ms")
        var attach: [Double] = []
        var detach: [Double] = []
        var lines: [String] = []
        // Short, since every other test waits while this one runs alone: 4 moves, 1.5 s each.
        for move in 1...4 {
            if move > 1 { _ = try await rig.script("scrollTo(0, 1234); return scrollY", in: tab) }
            let started = ContinuousClock.now
            rig.page(tab).moveInPlace(to: .live)
            attach.append(Self.milliseconds(ContinuousClock.now - started))
            // Where the page is, every 25 ms for 1.5 s after the attach (the hand-driven probing in spike 10 saw the loss at
            // about 1 s).
            var samples: [(Int, Double)] = []
            let attached = ContinuousClock.now
            while ContinuousClock.now - attached < .milliseconds(1500) {
                let y = try await rig.script("return scrollY", in: tab) as? Double ?? -1
                samples.append((Int(Self.milliseconds(ContinuousClock.now - attached)), y))
                try await Task.sleep(for: .milliseconds(25))
            }
            let lost = samples.first { $0.1 != 1234 }
            lines.append("move \(move) attach: first-off=\(lost.map { "\($0.1)@\($0.0)ms" } ?? "never") end=\(samples.last?.1 ?? -1)")
            let detachStarted = ContinuousClock.now
            rig.page(tab).moveInPlace(to: .hidden)
            detach.append(Self.milliseconds(ContinuousClock.now - detachStarted))
            try await Task.sleep(for: .milliseconds(300))
            let afterDetach = try await rig.script("return scrollY", in: tab) as? Double ?? -1
            lines.append("move \(move) detach: scrollY=\(afterDetach)")
        }
        for line in lines { print("SESSION-WINDOW-MEASURE raw \(line)") }
        print("SESSION-WINDOW-MEASURE raw attach \(Self.summary(attach)); detach \(Self.summary(detach))")
        #expect(rig.window(of: session) == nil)
        rig.checkUnseen("raw attach")
        await rig.stop()
    }

    @Test("reparenting keeps the page: two tabs taking turns as the live tab move in and out of the session window 10 times each with no navigation, load, history, form or JS state change, and the scroll offset kept on every attach, the first after a load included",
          .runLimit(.minutes(2)), .runsAlone)
    func reparenting() async throws {
        let rig = try await rig("reparenting")
        let session = try await rig.session()
        let x = try await rig.tab(in: session, page: "handoff.html?s=x")
        let y = try await rig.tab(in: session, page: "handoff.html?s=y")
        // Scrolled while windowless, as every agent page is: the first attach after the load is the one spike 10 lost.
        try await rig.prepare(x, sentinel: "sentinel-x", clicks: 3, scrollY: 1234)
        try await rig.prepare(y, sentinel: "sentinel-y", clicks: 1, scrollY: 2345)
        let before = (x: try await rig.state(x), y: try await rig.state(y))
        let commits = (x: rig.page(x).mainFrameCommits, y: rig.page(y).mainFrameCommits)
        let views = (x: ObjectIdentifier(rig.view(x)), y: ObjectIdentifier(rig.view(y)))
        let served = rig.served("/handoff.html")
        #expect(before.x.scrollY == 1234 && before.y.scrollY == 2345, "\(before)")

        var switchTimes: [Double] = []
        var keptFlags: [Bool?] = []
        var scrollAtOnce: [Double] = []
        for cycle in 1...10 {
            for (target, leaving) in [(x, y), (y, x)] {
                let reports = try await rig.engine.switchHosting(.live, ofTab: target)
                let entering = try #require(reports.last)
                #expect(entering.tab == target && entering.method == .inPlace && entering.to == .live, "cycle \(cycle): \(reports)")
                #expect(entering.visibility == "visible" && (entering.framesPerSecond ?? 0) >= 55, "cycle \(cycle): \(entering)")
                switchTimes.append(entering.elapsedMilliseconds)
                keptFlags.append(entering.scrollRestored)
                if let left = reports.first(where: { $0.tab == leaving }) {
                    #expect(left.method == .inPlace && left.to == .hidden && left.reason == WebKitSession.liveTabChangedReason,
                            "cycle \(cycle): \(left)")
                } else {
                    #expect(cycle == 1 && target == x, "cycle \(cycle): the other tab did not leave: \(reports)")
                }
                #expect(rig.view(target).window != nil && rig.view(leaving).window == nil, "cycle \(cycle)")
                #expect(SessionWindow.views(in: try #require(rig.window(of: session))) == [rig.view(target)], "cycle \(cycle)")
                let now = (x: try await rig.state(x), y: try await rig.state(y))
                scrollAtOnce.append(target == x ? now.x.scrollY : now.y.scrollY)
                #expect(now.x.isSamePage(as: before.x) && now.y.isSamePage(as: before.y), "cycle \(cycle): \(now) vs \(before)")
                #expect(now.x.scrollY == 1234 && now.y.scrollY == 2345, "cycle \(cycle) after \(target == x ? "x" : "y") went live: \(now)")
            }
            if cycle == 1 || cycle == 10 {
                // Spike 10's hand-driven loss came about 1 s after the attach.
                try await Task.sleep(for: .milliseconds(1500))
                let later = (x: try await rig.state(x), y: try await rig.state(y))
                #expect(later.x.scrollY == 1234 && later.y.scrollY == 2345, "cycle \(cycle), 1.5 s later: \(later)")
            }
        }
        let after = (x: try await rig.state(x), y: try await rig.state(y))
        #expect(after.x.isSamePage(as: before.x) && after.y.isSamePage(as: before.y), "\(after) vs \(before)")
        #expect(rig.page(x).mainFrameCommits == commits.x && rig.page(y).mainFrameCommits == commits.y, "no navigation")
        #expect(ObjectIdentifier(rig.view(x)) == views.x && ObjectIdentifier(rig.view(y)) == views.y, "the same views throughout")
        #expect(rig.served("/handoff.html") == served, "nothing loaded")
        #expect(keptFlags.allSatisfy { $0 == true }, "every attach kept the scroll offset: \(keptFlags)")
        #expect(rig.sessionWindow(session).windowsMade == 1, "the session kept one window through 20 live-tab changes")
        print("SESSION-WINDOW-MEASURE reparenting 40 moves (20 attaches): switch-to-live \(Self.summary(switchTimes)) "
            + "scroll-kept \(keptFlags.filter { $0 == true }.count)/\(keptFlags.count) scroll-at-once \(Set(scrollAtOnce).sorted()) "
            + "windows-made \(rig.sessionWindow(session).windowsMade)")
        rig.checkUnseen("reparenting")
        await rig.stop()
    }

    // MARK: The scroll read before an attach

    /// What a switch to live saw right before the view entered the session window (`HostingSwitchState.enteringWindowProbe`).
    @MainActor
    final class EnteringWindow {
        var started = ContinuousClock.now
        var afterRead: Duration?
        var windowless = false
        var callRunning = true
        var acting = true
        var lastCallEnded: ContinuousClock.Instant?
        var fillLock = WebKitTab.FillLockState()
        var process: WebKitProcessSnapshot.State?
    }

    /// The tab's WebContent process state, as WebKit reports it.
    private static func processState(_ pid: Int) -> WebKitProcessSnapshot.State? {
        (try? SPIProcesses.webContentProcesses())?.first { Int($0.pid) == pid }?.state
    }

    /// Waits up to 30 s for `pid` to be suspended. Returns how long that took, or nil when it was not.
    private static func waitUntilSuspended(_ pid: Int) async throws -> Duration? {
        let started = ContinuousClock.now
        while ContinuousClock.now - started < .seconds(30) {
            if processState(pid) == .suspended { return ContinuousClock.now - started }
            try await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    @Test("the scroll read before a view enters the session window is not a page call: on a suspended hidden page with a fill lock held it opens no page call (so it cannot refuse a switch), leaves the call timing and the fill lock as they were, and wakes the process only for the attach that follows; a page that does not answer delays the attach by no more than the read's bound",
          .runLimit(.minutes(2)), .runsAlone)
    func scrollReadBeforeAttach() async throws {
        let rig = try await rig("pre-attach-read")
        let session = try await rig.session()
        let tab = try await rig.tab(in: session, page: "handoff.html?s=read")
        let page = rig.page(tab)
        let switches = try rig.engine.session(session).hostingSwitches
        var readTimes: [Double] = []
        var states: [String] = []
        // Twice: the view the tab opened with, then its replacement after a switch to hidden (a fresh view, as tier 1 makes).
        for round in 1...2 {
            _ = try await rig.script("scrollTo(0, 1234); return scrollY", in: tab)
            let pid = Int(try SPIWebView(rig.view(tab)).webContentProcessIdentifier())
            let suspendedAfter = try await Self.waitUntilSuspended(pid)
            try #require(suspendedAfter != nil, "round \(round): the hidden page's process was never suspended")
            if round == 1 { try rig.engine.engageFillLock(on: tab) }
            let lock = page.fillLockState
            let lastCallEnded = page.surfaces.lastPageCallEnded
            #expect(!page.surfaces.isActing(at: .now), "round \(round): no call in the last 2 s before the switch")

            let seen = EnteringWindow()
            switches.enteringWindowProbe = { probed in
                guard probed === page else { return }
                seen.afterRead = ContinuousClock.now - seen.started
                seen.windowless = probed.webView.window == nil
                seen.callRunning = probed.hasPageCallRunning
                seen.acting = probed.surfaces.isActing(at: .now)
                seen.lastCallEnded = probed.surfaces.lastPageCallEnded
                seen.fillLock = probed.fillLockState
                seen.process = Self.processState(pid)
            }
            seen.started = ContinuousClock.now
            let report = try only(try await rig.engine.switchHosting(.live, ofTab: tab))
            switches.enteringWindowProbe = nil

            let afterRead = try #require(seen.afterRead, "round \(round): the switch never reached the attach")
            readTimes.append(Self.milliseconds(afterRead))
            states.append("\(seen.process.map { "\($0)" } ?? "nil")->\(Self.processState(pid).map { "\($0)" } ?? "nil")")
            #expect(seen.windowless, "round \(round): the read ran before the attach")
            #expect(!seen.callRunning && !seen.acting && seen.lastCallEnded == lastCallEnded,
                    "round \(round): the read opened a page call (running \(seen.callRunning), acting \(seen.acting))")
            #expect(seen.fillLock == lock, "round \(round): the read changed the fill lock: \(seen.fillLock) vs \(lock)")
            #expect(seen.process != .suspended, "round \(round): the page answered, so its process was running")
            #expect(report.method == .inPlace && report.to == .live && report.visibility == "visible", "round \(round): \(report)")
            #expect(report.scrollY == 1234 && report.scrollRestored == true, "round \(round): \(report)")
            #expect(rig.view(tab).window != nil, "round \(round): the attach followed the read")
            #expect(page.fillLockState == lock && !page.hasPageCallRunning && page.surfaces.lastPageCallEnded == lastCallEnded,
                    "round \(round): the switch (read, probe and keep) opened no page call and left the fill lock alone")
            #expect(try await rig.state(tab).scrollY == 1234)

            // Back to hidden by a replacement, so the next round starts from a fresh view that suspends.
            if round == 1 {
                page.releaseFillLock()
                let hidden = try only(try await rig.engine.switchHosting(.hidden, ofTab: tab))
                #expect(hidden.method == .replaced && hidden.willSuspend, "\(hidden)")
            }
        }
        // The same read on a running hidden page, for comparison.
        _ = try await rig.engine.switchHosting(.hidden, ofTab: tab)
        var running: [Double] = []
        for _ in 1...5 {
            let started = ContinuousClock.now
            #expect(await page.scrollPosition(timeout: WebKitSession.scrollReadBeforeAttachTimeout) != nil)
            running.append(Self.milliseconds(ContinuousClock.now - started))
        }

        // A page busy in a long script does not answer the read: the attach waits no longer than the read's bound, and the
        // page goes live with no keep (the probe after the attach waits for the script to end).
        rig.view(tab).callAsyncJavaScript("const end = Date.now() + 2500; while (Date.now() < end) {} return 1",
                                          arguments: [:], in: nil, in: .page, completionHandler: nil)
        let busySeen = EnteringWindow()
        switches.enteringWindowProbe = { probed in
            guard probed === page else { return }
            busySeen.afterRead = ContinuousClock.now - busySeen.started
        }
        busySeen.started = ContinuousClock.now
        let busy = try only(try await rig.engine.switchHosting(.live, ofTab: tab))
        switches.enteringWindowProbe = nil
        let waited = try #require(busySeen.afterRead, "the busy page's switch never reached the attach")
        #expect(waited >= WebKitSession.scrollReadBeforeAttachTimeout - .milliseconds(100) && waited < .seconds(2),
                "the attach waited \(waited) for a page that did not answer")
        #expect(busy.method == .inPlace && busy.to == .live && busy.scrollRestored == nil && rig.view(tab).window != nil, "\(busy)")
        print("SESSION-WINDOW-MEASURE pre-attach-read suspended-page switch-start-to-attach \(Self.summary(readTimes)) "
            + "process \(states) running-page read \(Self.summary(running)) busy-page attach after "
            + "\(Int(Self.milliseconds(waited))) ms, switch \(Int(busy.elapsedMilliseconds)) ms (\(busy.visibility ?? "-"))")
        rig.checkUnseen("pre-attach read")
        await rig.stop()
    }

    // MARK: Changing the live tab

    @Test("changing the live tab never navigates the tab that stops being live: it leaves the window in place with the reason given; an explicit switch to hidden still replaces it; a tab opened live does the same to the one before",
          .runLimit(.minutes(1)), .runsAlone)
    func liveTabChange() async throws {
        let rig = try await rig("live-tab-change")
        let session = try await rig.session()
        let first = try await rig.tab(in: session, page: "handoff.html?s=first")
        let second = try await rig.tab(in: session, page: "handoff.html?s=second")
        _ = try await rig.engine.switchHosting(.live, ofTab: first)
        _ = try await rig.script("scrollTo(0, 900); return scrollY", in: first)
        let before = try await rig.state(first)
        let commits = rig.page(first).mainFrameCommits
        let served = rig.served("/handoff.html")
        let view = ObjectIdentifier(rig.view(first))

        let reports = try await rig.engine.switchHosting(.live, ofTab: second)
        #expect(reports.map(\.tab) == [first, second], "\(reports)")
        let left = try #require(reports.first)
        #expect(left.from == .live && left.to == .hidden && left.method == .inPlace && !left.willSuspend, "\(left)")
        #expect(left.reason == WebKitSession.liveTabChangedReason, "\(left)")
        print("SESSION-WINDOW-MEASURE live-tab-change reason=\"\(left.reason ?? "-")\" switch-ms=\(Int(left.elapsedMilliseconds))")
        #expect(ObjectIdentifier(rig.view(first)) == view && rig.view(first).window == nil, "the same view, windowless")
        #expect(try await rig.engine.hostingMode(ofTab: first) == .hidden)
        #expect(rig.page(first).mainFrameCommits == commits && rig.served("/handoff.html") == served, "no navigation")
        let afterChange = try await rig.state(first)
        #expect(afterChange.isSamePage(as: before) && afterChange.scrollY == 900, "\(afterChange) vs \(before)")
        #expect(try await rig.visibility(first).state == "hidden", "it reports hidden")
        #expect(SessionWindow.views(in: try #require(rig.window(of: session))) == [rig.view(second)])

        // An explicit switch to hidden while a call into that page runs is not refused (its hosting does not change): the
        // page keeps its view and the report says why. The checks run again on the next switch.
        let call = Task { @MainActor in
            try await rig.engine.evaluate("return await new Promise(r => setTimeout(() => r(1), 1500))", arguments: [:], in: first,
                                          timeout: .seconds(10))
        }
        let callStarted = ContinuousClock.now + .seconds(5)
        while !rig.page(first).hasPageCallRunning, ContinuousClock.now < callStarted { try await Task.sleep(for: .milliseconds(10)) }
        try #require(rig.page(first).hasPageCallRunning, "the page call began")
        let busy = try only(try await rig.engine.switchHosting(.hidden, ofTab: first))
        #expect(busy.from == .hidden && busy.to == .hidden && busy.method == .unchanged && !busy.willSuspend, "\(busy)")
        #expect(busy.reason == "not replaced, so the page will not be suspended: a call into the page is running", "\(busy)")
        #expect(ObjectIdentifier(rig.view(first)) == view && rig.page(first).mainFrameCommits == commits, "the page kept its view")
        _ = try await call.value

        // The replacement that lets it suspend comes from an explicit switch to hidden, as ofs-3jg.3 built it.
        let replaced = try only(try await rig.engine.switchHosting(.hidden, ofTab: first))
        #expect(replaced.from == .hidden && replaced.to == .hidden && replaced.method == .replaced, "\(replaced)")
        #expect(replaced.restoreNavigations == 1 && replaced.willSuspend && replaced.scrollY == 900 && replaced.scrollRestored == true,
                "\(replaced)")
        #expect(ObjectIdentifier(rig.view(first)) != view && rig.view(first).window == nil)
        #expect(try await rig.engine.hostingMode(ofTab: second) == .live, "the live tab stays live")
        // Replaced once, it is an ordinary hidden page: another switch to hidden does nothing, as before ofs-ml8.2.
        let again = try only(try await rig.engine.switchHosting(.hidden, ofTab: first))
        #expect(again.method == .unchanged && again.reason == nil && again.willSuspend, "\(again)")

        // Session level: the next tab opens as the live one, and the one live before leaves in place.
        _ = try await rig.engine.switchHosting(.live, ofSession: session, liveTab: second)
        let secondCommits = rig.page(second).mainFrameCommits
        let secondView = ObjectIdentifier(rig.view(second))
        let third = try await rig.engine.openTab(in: session)
        #expect(try await rig.engine.hostingMode(ofTab: third) == .live && rig.view(third).window != nil)
        #expect(try await rig.engine.hostingMode(ofTab: second) == .hidden && rig.view(second).window == nil)
        #expect(ObjectIdentifier(rig.view(second)) == secondView && rig.page(second).mainFrameCommits == secondCommits,
                "the tab live before was not navigated")
        #expect(SessionWindow.views(in: try #require(rig.window(of: session))) == [rig.view(third)])

        // Session-level hidden returns the live tab and replaces the one that left in place.
        let allHidden = try await rig.engine.switchHosting(.hidden, ofSession: session, liveTab: nil)
        #expect(Set(allHidden.map(\.tab)) == [second, third], "\(allHidden)")
        #expect(allHidden.allSatisfy { $0.method == .replaced && $0.willSuspend }, "\(allHidden)")
        #expect(rig.window(of: session) == nil && rig.hostWindows.isEmpty)
        rig.checkUnseen("live tab change")
        await rig.stop()
    }

    // MARK: Closing

    @Test("the window closes with its last live view: when the live tab goes hidden, when the last live tab closes (a popup closing leaves the opener's window open), when the session unloads, and at quit",
          .runLimit(.minutes(1)), .runsAlone)
    func windowCloses() async throws {
        let rig = try await rig("window-closes")

        // Hidden.
        let s1 = try await rig.session()
        let t1 = try await rig.tab(in: s1, page: "handoff.html?s=1")
        _ = try await rig.engine.switchHosting(.live, ofTab: t1)
        let w1 = try #require(rig.window(of: s1)).windowNumber
        _ = try await rig.engine.switchHosting(.hidden, ofTab: t1)
        #expect(rig.window(of: s1) == nil, "closed when the live tab went hidden")
        var unlisted: [Double] = []
        let first = await DisplaySentinel.waitUntilUnlisted(w1)
        #expect(first.gone, "the window server dropped the window")
        unlisted.append(Self.milliseconds(first.after))

        // Tabs closing: the popup first (the window stays for the opener), then the opener.
        let s2 = try await rig.session()
        let opener = try await rig.tab(in: s2, page: "handoff.html?s=2")
        _ = try await rig.engine.switchHosting(.live, ofTab: opener)
        let popup = try await rig.popup(from: opener, session: s2, path: "/handoff.html?s=2p")
        let w2 = try #require(rig.window(of: s2)).windowNumber
        try await rig.engine.closeTab(popup)
        let kept = try #require(rig.window(of: s2), "the opener keeps the window")
        #expect(kept.windowNumber == w2 && SessionWindow.views(in: kept) == [rig.view(opener)], "the opener keeps the window")
        #expect(try rig.engine.shownTab(in: s2) == opener)
        try await rig.engine.closeTab(opener)
        #expect(rig.window(of: s2) == nil, "closed with the last live tab")
        let second = await DisplaySentinel.waitUntilUnlisted(w2)
        #expect(second.gone, "the window server dropped the window")
        unlisted.append(Self.milliseconds(second.after))

        // Unload.
        let s3 = try await rig.session()
        let t3 = try await rig.tab(in: s3, page: "handoff.html?s=3")
        _ = try await rig.engine.switchHosting(.live, ofTab: t3)
        let w3 = try #require(rig.window(of: s3)).windowNumber
        try await rig.engine.unload(s3, depth: .releasePages)
        #expect(rig.window(of: s3) == nil, "closed with the unload")
        let third = await DisplaySentinel.waitUntilUnlisted(w3)
        #expect(third.gone, "the window server dropped the window")
        unlisted.append(Self.milliseconds(third.after))

        // Quit: every session window, with no navigation.
        let s4 = try await rig.session()
        let t4 = try await rig.tab(in: s4, page: "handoff.html?s=4")
        _ = try await rig.engine.switchHosting(.live, ofTab: t4)
        let s5 = try await rig.session()
        let t5 = try await rig.tab(in: s5, page: "handoff.html?s=5")
        _ = try await rig.engine.switchHosting(.live, ofTab: t5)
        #expect(rig.hostWindows.count == 2)
        let numbers = rig.hostWindows.map(\.windowNumber)
        let commits = (rig.page(t4).mainFrameCommits, rig.page(t5).mainFrameCommits)
        rig.engine.closeSessionWindows()
        #expect(rig.hostWindows.isEmpty && rig.window(of: s4) == nil && rig.window(of: s5) == nil, "closed at quit")
        for number in numbers {
            let gone = await DisplaySentinel.waitUntilUnlisted(number)
            #expect(gone.gone, "the window server dropped window \(number)")
            unlisted.append(Self.milliseconds(gone.after))
        }
        print("SESSION-WINDOW-MEASURE close-to-unlisted \(Self.summary(unlisted))")
        #expect(try await rig.engine.hostingMode(ofTab: t4) == .hidden && rig.view(t4).window == nil)
        #expect(rig.page(t4).mainFrameCommits == commits.0 && rig.page(t5).mainFrameCommits == commits.1, "no navigation at quit")
        rig.checkUnseen("closing")
        await rig.stop()
    }

    // MARK: Per-window facilities

    /// The views the child-window layer credited its refusals to, in order (nil: none).
    @MainActor
    final class CreditedViews { var views: [ObjectIdentifier?] = [] }

    @Test("what asks through the session window goes to the right view: a child window is refused while its views are hidden, and the refusal and a responder-chain beep that ends at the window are credited to the page with the first responder (a covered opener included), else to the view in front",
          .runLimit(.minutes(1)), .runsAlone)
    func windowFacilities() async throws {
        let rig = try await rig("facilities")
        let session = try await rig.session()
        let opener = try await rig.tab(in: session, page: "handoff.html?s=opener")
        _ = try await rig.engine.switchHosting(.live, ofTab: opener)
        let popup = try await rig.popup(from: opener, session: session, path: "/handoff.html?s=popup")
        let window = try #require(rig.window(of: session))
        #expect(NativePopupSuppression.isHidden(rig.view(opener)) && NativePopupSuppression.isHidden(rig.view(popup)))
        #expect(NativePopupSuppression.everyWebViewIsHidden(in: window))

        // A child window (WebKit's date picker or suggestion list) is refused. The would-be child is parked, transparent
        // and click-through too, so even a failed refusal could not reach a display. The window cannot tell which of its
        // views asked: the refusal goes to the page with the first responder, else to the view in front, so a covered
        // opener's child window is credited to the popup in front of it unless the opener has the first responder. (In the
        // product the picker request gate reports the picker with the exact view, and this layer only counts; the credit
        // matters only without that gate.)
        let previousHandler = NativePopupSuppression.refusalHandler
        let credited = CreditedViews()
        NativePopupSuppression.refusalHandler = { refusal in
            if refusal.layer == .childWindow { credited.views.append(refusal.webView.map(ObjectIdentifier.init)) }
            previousHandler?(refusal)
        }
        defer { NativePopupSuppression.refusalHandler = previousHandler }
        func refuseChildWindow(_ step: String) {
            let refusedBefore = NativePopupSuppression.refusedChildWindows
            let child = NSWindow(contentRect: CGRect(origin: SessionWindow.parkedOrigin, size: CGSize(width: 10, height: 10)),
                                 styleMask: [.borderless], backing: .buffered, defer: true)
            child.isReleasedWhenClosed = false
            child.alphaValue = 0
            child.ignoresMouseEvents = true
            window.addChildWindow(child, ordered: .above)
            #expect(NativePopupSuppression.refusedChildWindows == refusedBefore + 1, "\(step): the child window was refused")
            #expect(child.parent == nil && !child.isVisible && window.childWindows?.isEmpty != false, "\(step): attached")
            child.close()
        }
        #expect(try rig.engine.shownTab(in: session) == popup && window.firstResponder as? WKWebView == nil)
        refuseChildWindow("no first responder")
        #expect(credited.views == [ObjectIdentifier(rig.view(popup))], "no first responder: the view in front, the popup")

        // Beeps that end at the window. Only with the replacement in place, so nothing can sound.
        let replaced = AppKitPatches.suppressAlertBeeps()
        let noResponder = #selector(NSResponder.noResponder(for:))
        try #require(replaced.contains("NSResponder.noResponderFor:")
                        && class_getMethodImplementation(type(of: window), noResponder) == class_getMethodImplementation(NSResponder.self, noResponder),
                     "the window does not reach the silent noResponderFor: replacement: \(replaced)")
        let counts = { (BeepAttribution.suppressedBeepCount(for: rig.view(opener)), BeepAttribution.suppressedBeepCount(for: rig.view(popup))) }
        let start = counts()
        #expect(try rig.engine.shownTab(in: session) == popup)
        window.noResponder(for: #selector(NSResponder.keyDown(with:)))
        #expect(counts() == (start.0, start.1 + 1), "no first responder: the view in front, the popup")
        #expect(window.makeFirstResponder(rig.view(opener)), "first responder without making the window key")
        window.noResponder(for: #selector(NSResponder.keyDown(with:)))
        #expect(counts() == (start.0 + 1, start.1 + 1), "the opener's page has the first responder")
        #expect(try rig.engine.shownTab(in: session) == popup, "the opener is still covered")
        refuseChildWindow("the covered opener has the first responder")
        #expect(credited.views == [ObjectIdentifier(rig.view(popup)), ObjectIdentifier(rig.view(opener))],
                "the covered opener's page has the first responder: the opener")
        #expect(!window.isKeyWindow)
        rig.checkUnseen("facilities", deliberateBeeps: 2)
        await rig.stop(deliberateBeeps: 2)
    }

    // MARK: Input

    @Test("NSEvent clicks and keys land on an opener its popup covers (the sender brings it to the front), each counted once and trusted; SPI input still works on a hidden tab; no beep, activation or key window",
          .runLimit(.minutes(1)), .runsAlone)
    func inputOnCoveredOpener() async throws {
        let rig = try await rig("covered-opener")
        let session = try await rig.session()
        _ = try await rig.engine.pinInputRoute(.nsevent, treatingAsMissing: NSEventInputTests.interactionSymbols, for: session)
        let opener = try await rig.tab(in: session, page: "script-input.html")
        _ = try await rig.engine.switchHosting(.live, ofTab: opener)
        let popup = try await rig.popup(from: opener, session: session, path: "/script-input.html?popup=1")
        let window = try #require(rig.window(of: session))
        #expect(try rig.engine.shownTab(in: session) == popup, "the popup covers its opener")
        func log() async throws -> [[String: Any]] {
            let text = try await rig.script("return JSON.stringify(window.__si.log)", in: opener) as? String ?? "[]"
            return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String: Any]] ?? []
        }
        _ = try await rig.engine.read(opener, as: .snapshot, timeout: .seconds(20))
        let held = try #require(try rig.engine.readerBridge(for: opener).held)
        let press = try #require(held.lines.first { $0.name == "Press" }?.ref)
        let field = try #require(held.lines.first { $0.name == "Text field" }?.ref)
        _ = try await rig.script("window.__si.reset(); return true", in: opener)

        let click = try await rig.engine.perform(.click(.ref(press)), in: opener, timeout: .seconds(15))
        #expect(click.route == .nsevent && click.failedRoutes.isEmpty, "\(click)")
        let clicks = try await log().filter { $0["type"] as? String == "click" && $0["id"] as? String == "button" }
        #expect(clicks.count == 1 && clicks.allSatisfy { $0["trusted"] as? Bool == true }, "one trusted click: \(clicks)")
        #expect(try rig.engine.shownTab(in: session) == opener, "the sender brought the opener to the front")
        #expect(!window.isKeyWindow)
        rig.checkUnseen("click on the covered opener")

        // Covered again, then keys.
        try await rig.engine.showTab(popup)
        _ = try await rig.script("window.__si.reset(); return true", in: opener)
        let typed = try await rig.engine.perform(.press(keys: "abc", target: .ref(field)), in: opener, timeout: .seconds(15))
        #expect(typed.route == .nsevent, "\(typed)")
        let text = try await rig.script("return document.getElementById('text').value", in: opener) as? String
        #expect(text == "abc", "the keys reached the covered opener's field: \(text ?? "nil")")
        let keyDowns = try await log().filter { $0["type"] as? String == "keydown" }
        #expect(keyDowns.count == 3 && keyDowns.allSatisfy { $0["trusted"] as? Bool == true }, "three trusted keys: \(keyDowns)")
        #expect(try rig.engine.shownTab(in: session) == opener)
        // The popup's page saw none of it.
        let popupLog = try await rig.script("return window.__si.log.length", in: popup) as? Int
        #expect(popupLog == 0, "the popup got \(popupLog ?? -1) events")
        rig.checkUnseen("keys on the covered opener")

        // SPI on a hidden tab of another session.
        let hidden = try await rig.session()
        _ = try await rig.engine.pinInputRoute(.spi, treatingAsMissing: [], for: hidden)
        let hiddenTab = try await rig.tab(in: hidden, page: "script-input.html")
        #expect(rig.view(hiddenTab).window == nil)
        _ = try await rig.engine.read(hiddenTab, as: .snapshot, timeout: .seconds(20))
        let hiddenPress = try #require(try rig.engine.readerBridge(for: hiddenTab).held?.lines.first { $0.name == "Press" }?.ref)
        _ = try await rig.script("window.__si.reset(); return true", in: hiddenTab)
        let bySPI = try await rig.engine.perform(.click(.ref(hiddenPress)), in: hiddenTab, timeout: .seconds(15))
        #expect(bySPI.route == .spi, "\(bySPI)")
        let hiddenText = try await rig.script("return JSON.stringify(window.__si.log)", in: hiddenTab) as? String ?? "[]"
        let hiddenLog = try JSONSerialization.jsonObject(with: Data(hiddenText.utf8)) as? [[String: Any]] ?? []
        let hiddenClicks = hiddenLog.filter { $0["type"] as? String == "click" && $0["id"] as? String == "button" }
        #expect(hiddenClicks.count == 1 && hiddenClicks.allSatisfy { $0["trusted"] as? Bool == true }, "\(hiddenClicks)")
        #expect(rig.view(hiddenTab).window == nil && rig.window(of: hidden) == nil, "the hidden session stays windowless")
        #expect(rig.page(opener).suppressedBeepCount == 0 && rig.page(popup).suppressedBeepCount == 0
                    && rig.page(hiddenTab).suppressedBeepCount == 0, "no beep on any tab")
        rig.checkUnseen("input")
        await rig.stop()
    }
}
