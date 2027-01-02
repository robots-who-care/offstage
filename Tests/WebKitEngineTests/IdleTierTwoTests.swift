import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Idle tier 2 and its restore on WebKit (ofs-3jg.8, ofs-3jg.11), on a loopback server that records the `Cookie` header of
/// every request (`CookieEchoServer`, every page `no-store`): the release ends each released view's web content process
/// while the store stays, so a session-only cookie is still sent by the restore's loads; the restore reopens each tab with its
/// id, at its place, at the same address, with its back and forward history; a tab holding a dialog is left loaded with the
/// reason; a secret filled into a tab marks its history, and the restored tab keeps the mark. One test measures the plain
/// release alone (no process ended through the SPI), as the bead asked before tier 2 relies on it; each prints
/// `IDLE-RELEASE <case>: pid <n> gone after <s> s`.
///
/// Every tab is hidden: nothing is put in a window. A sentinel samples this process's on-screen windows every 10 ms for each
/// whole test and exits the process at the first sighting; no test clicks or keys into a picker, plays sound or touches the
/// clipboard. The persistent store is the test's own, on a fresh identifier, removed at the end; the cookie is made up.
@MainActor
@Suite("Idle tier 2 on WebKit", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct IdleTierTwoTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    @MainActor
    private struct Rig {
        let engine: WebKitEngine
        let server: CookieEchoServer
        let session: SessionID
        let store: UUID?
        let sentinel: NativeSurfaceTests.ScreenSentinel

        func view(_ tab: TabID) throws -> WKWebView { try engine.webView(of: tab) }

        func script(_ body: String, in tab: TabID) async throws -> Any? {
            try await HostingSwitchTests.Rig.script(body, in: try view(tab))
        }

        func pid(_ tab: TabID) throws -> pid_t {
            let pid = try SPIWebView(try view(tab)).webContentProcessIdentifier()
            try #require(pid > 0 && pid != getpid(), "no WebContent process for the tab")
            return pid
        }

        func navigate(_ tab: TabID, _ path: String) async throws {
            _ = try await engine.navigate(tab, to: .url(server.url(path)), timeout: .seconds(15))
        }

        func body(_ tab: TabID) async throws -> String {
            try await engine.read(tab, as: .text, timeout: .seconds(15)).body
        }

        /// Nothing reached the person: no window on screen or visible, the process never active.
        func checkUnseen(_ step: String, sourceLocation: SourceLocation = #_sourceLocation) {
            #expect(NativeSurfaceTests.ScreenSentinel.ownWindowsOnScreen().isEmpty, "\(step): a window on screen", sourceLocation: sourceLocation)
            #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "\(step): a window of the test process was visible",
                    sourceLocation: sourceLocation)
            #expect(!NSRunningApplication.current.isActive && !NSApp.isActive, "\(step): the test process became active",
                    sourceLocation: sourceLocation)
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            checkUnseen("end", sourceLocation: sourceLocation)
            await engine.endSession(session)
            if let store { await CookieStoreFiles.remove(store) }
            server.stop()
            #expect(sentinel.samples > 0, "the sentinel never sampled", sourceLocation: sourceLocation)
            sentinel.stop()
        }
    }

    /// An engine with one session (on a fresh persistent store of the test's own when `persistent`), and the echo server.
    private func rig(_ label: String, persistent: Bool, features: SPIFeatures = .processWide) async throws -> Rig {
        try Task.checkCancellation()
        let sentinel = NativeSurfaceTests.ScreenSentinel(label: label)
        let server = try await CookieEchoServer.start()
        let engine = WebKitEngine(spiFeatures: features)
        engine.actionabilityCap = .zero
        let store = persistent ? UUID() : nil
        do {
            let session = try await engine.createSession(SessionOptions(storage: store.map { .persistent(profile: $0) } ?? .ephemeral))
            return Rig(engine: engine, server: server, session: session, store: store, sentinel: sentinel)
        } catch {
            server.stop()
            sentinel.stop()
            throw error
        }
    }

    private static func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// Polls `pid` every 10 ms until it exits, up to `limit`; prints how long it took from `start`, and returns it (nil: it
    /// still ran).
    @discardableResult
    private static func expectGone(_ pid: pid_t, since start: ContinuousClock.Instant, limit: Duration = .seconds(5),
                                   _ label: String, sourceLocation: SourceLocation = #_sourceLocation) async -> Duration? {
        while isRunning(pid), ContinuousClock.now - start <= limit { try? await Task.sleep(for: .milliseconds(10)) }
        let elapsed = ContinuousClock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let gone = !isRunning(pid)
        print("IDLE-RELEASE \(label): pid \(pid) \(gone ? "gone" : "still running") after \(String(format: "%.3f", seconds)) s")
        #expect(gone, "the WebContent process \(pid) still ran \(limit) after the release (\(label))", sourceLocation: sourceLocation)
        return gone ? elapsed : nil
    }

    /// A made-up cookie name, letters and digits only.
    private static func token() -> String { "tiertwo" + UUID().uuidString.filter(\.isLetter).prefix(6).lowercased() }

    @Test("tier 2 releases every view and ends its WebContent process while the store stays; the restore reopens each tab with its id, place, address and history, and the session-only cookie is still sent",
          .runLimit(.minutes(2)), .runsAlone)
    func releaseAndRestore() async throws {
        let rig = try await rig("idle-tier-two", persistent: true)
        let engine = rig.engine
        let first = try await engine.openTab(in: rig.session)
        let second = try await engine.openTab(in: rig.session)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        let token = Self.token()
        try await rig.navigate(first, "/set-session-cookie/\(token)")
        try await rig.navigate(first, "/page/1")
        _ = try await rig.script("document.getElementById('field').value = 'kept text'; return true", in: first)
        try await rig.navigate(first, "/page/2")
        try await rig.navigate(second, "/page/3")
        #expect(try await rig.body(first).contains("\(token)=1"), "the server got the session-only cookie before the release")
        let pids = Set([try rig.pid(first), try rig.pid(second)])

        let started = ContinuousClock.now
        let release = try #require(try await engine.releaseViewsWhenIdle(rig.session, stillIdle: { true }))
        #expect(release.released.map(\.tab) == [first, second] && release.kept.isEmpty, "\(release)")
        #expect(release.released.map(\.index) == [0, 1])
        #expect(release.released.map(\.url) == [rig.server.url("/page/2"), rig.server.url("/page/3")])
        #expect(release.released.map(\.title) == ["Page 2", "Page 3"])
        #expect(release.released.allSatisfy { $0.history?.isEmpty == false && !$0.historyHoldsSecret })
        #expect(Set(release.releasedProcesses.map { pid_t($0) }) == pids)
        for pid in pids { await Self.expectGone(pid, since: started, "ended at release") }
        #expect(engine.lastIdleReleaseEnding?.terminated.sorted() == pids.sorted(), "\(String(describing: engine.lastIdleReleaseEnding))")
        #expect(try await engine.tabs(in: rig.session).isEmpty, "no tab is loaded")
        #expect(try await engine.diagnostics(of: rig.session).processes.isEmpty)
        #expect(try engine.session(rig.session).holdsReleasedTabs)
        rig.checkUnseen("released")

        rig.server.clearRequests()
        let restore = try await engine.restoreReleasedTabs(release.released, in: rig.session)
        #expect(restore.tabs.map(\.tab) == [first, second])
        #expect(restore.tabs.allSatisfy { $0.outcome == .history && $0.problem == nil && $0.isOpen }, "\(restore.tabs)")
        #expect(restore.tabs.map(\.url) == [rig.server.url("/page/2"), rig.server.url("/page/3")])
        #expect(try await engine.tabs(in: rig.session).map(\.tab) == [first, second], "the same ids, in the same order")
        #expect(try !engine.session(rig.session).holdsReleasedTabs)
        print("IDLE-RESTORE two tabs: \(String(format: "%.0f", restore.elapsedMilliseconds)) ms")
        let sent = rig.server.requests
        for path in ["/page/2", "/page/3"] {
            #expect(sent.contains { $0.path == path && $0.cookie?.contains("\(token)=1") == true },
                    "the restore's load of \(path) did not send the session-only cookie: \(sent)")
        }
        #expect(try await rig.body(first).contains("\(token)=1"))
        #expect(!pids.contains(try rig.pid(first)), "the restored page runs in a new process")

        // The history came back: back loads page 1 from the server, still with the cookie. Its field's text did not come back
        // (measured: a history item's form state is not restored in the new process), so the restore's note lists it as lost;
        // printed, not relied on.
        rig.server.clearRequests()
        let back = try await engine.navigate(first, to: .back, timeout: .seconds(15))
        #expect(back.url == rig.server.url("/page/1"), "\(back)")
        #expect(rig.server.requests.contains { $0.path == "/page/1" && $0.cookie?.contains("\(token)=1") == true }, "\(rig.server.requests)")
        let field = try await rig.script("return document.getElementById('field').value", in: first) as? String
        print("IDLE-RESTORE back entry's form field: \(field.map { "\"\($0)\"" } ?? "nil") (it held \"kept text\" before the release)")
        let forward = try await engine.navigate(first, to: .forward, timeout: .seconds(15))
        #expect(forward.url == rig.server.url("/page/2"), "\(forward)")
        rig.checkUnseen("restored")
        await rig.stop()
    }

    @Test("a secret filled into a tab marks its history at the release, and the restored tab keeps the mark, so its next release reports it again; a tab with no secret stays unmarked",
          .runLimit(.minutes(2)), .runsAlone)
    func secretMarkSurvivesRestore() async throws {
        let rig = try await rig("idle-tier-two-secret", persistent: false)
        let engine = rig.engine
        let filled = try await engine.openTab(in: rig.session)
        let plain = try await engine.openTab(in: rig.session)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        try await rig.navigate(filled, "/page/1")
        try await rig.navigate(plain, "/page/2")
        // A stand-in, never a real credential, into the page's text field; loading the next page lifts the fill lock.
        _ = try await engine.perform(.fill(.role("textbox", name: "Field"), text: "fx-Stand-in-1357", replacing: true),
                                     sensitivity: .carriesSecret, in: filled, timeout: .seconds(10))
        #expect(try engine.tab(filled).secretFills.started == 1)
        try await rig.navigate(filled, "/page/3")

        let release = try #require(try await engine.releaseViewsWhenIdle(rig.session, stillIdle: { true }))
        #expect(release.released.map(\.tab) == [filled, plain] && release.kept.isEmpty, "\(release)")
        #expect(release.released.map(\.historyHoldsSecret) == [true, false])
        let restore = try await engine.restoreReleasedTabs(release.released, in: rig.session)
        #expect(restore.tabs.map(\.outcome) == [.history, .history], "\(restore.tabs)")
        #expect(try engine.tab(filled).secretFills.started == 0, "the restored tab is a new one, its count at zero")
        #expect(try engine.tab(filled).restoredFromSecretHistory && !engine.tab(plain).restoredFromSecretHistory)

        // Its history came back from the state the secret went into: the next release marks it again.
        let again = try #require(try await engine.releaseViewsWhenIdle(rig.session, stillIdle: { true }))
        #expect(again.released.map(\.tab) == [filled, plain] && again.kept.isEmpty, "\(again)")
        #expect(again.released.map(\.historyHoldsSecret) == [true, false], "the restored tab lost its mark")
        rig.checkUnseen("secret")
        await rig.stop()
    }

    @Test("the plain release alone, with no process ended through the SPI, lets the WebContent process go: measured, within 10 s",
          .runLimit(.minutes(1)), .runsAlone)
    func plainReleaseMeasured() async throws {
        let rig = try await rig("idle-tier-two-plain", persistent: false)
        let engine = rig.engine
        engine.endsProcessesAtIdleRelease = false
        // A keeper session in the same engine, so the release is not the engine's last page.
        let keeperSession = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let keeper = try await engine.openTab(in: keeperSession)
        try await rig.navigate(keeper, "/page/9")
        let tab = try await engine.openTab(in: rig.session)
        try await rig.navigate(tab, "/page/1")
        let pid = try rig.pid(tab)
        let keeperPID = try rig.pid(keeper)
        #expect(pid != keeperPID)

        let started = ContinuousClock.now
        let release = try #require(try await engine.releaseViewsWhenIdle(rig.session, stillIdle: { true }))
        #expect(release.released.map(\.tab) == [tab])
        #expect(engine.lastIdleReleaseEnding == nil, "nothing was ended through the SPI")
        await Self.expectGone(pid, since: started, limit: .seconds(10), "plain release")
        #expect(Self.isRunning(keeperPID), "the keeper's process ended")
        #expect(try await rig.script("return document.title", in: keeper) as? String == "Page 9", "the keeper's page still answers")
        await engine.endSession(keeperSession)
        await rig.stop()
    }

    @Test("another session's end while this one is released keeps the network process, so the released session's session-only cookie is still sent after its restore",
          .runLimit(.minutes(1)), .runsAlone)
    func otherSessionEndKeepsNetworkProcess() async throws {
        let rig = try await rig("idle-tier-two-network", persistent: true)
        let engine = rig.engine
        let tab = try await engine.openTab(in: rig.session)
        let token = Self.token()
        try await rig.navigate(tab, "/set-session-cookie/\(token)")
        try await rig.navigate(tab, "/page/1")
        let other = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let otherTab = try await engine.openTab(in: other)
        try await rig.navigate(otherTab, "/page/5")
        let release = try #require(try await engine.releaseViewsWhenIdle(rig.session, stillIdle: { true }))
        #expect(release.released.map(\.tab) == [tab])

        // The other session's end is a hard unload; with no page loaded anywhere it would end the network process, and the
        // released session's session-only cookie with it.
        await engine.endSession(other)
        #expect(engine.lastHardUnloadKeptNetworkProcess == true, "the hard unload ended the network process a released session needs")

        rig.server.clearRequests()
        let restore = try await engine.restoreReleasedTabs(release.released, in: rig.session)
        #expect(restore.tabs.map(\.outcome) == [.history], "\(restore.tabs)")
        #expect(rig.server.requests.contains { $0.path == "/page/1" && $0.cookie?.contains("\(token)=1") == true },
                "the restore's load did not send the session-only cookie: \(rig.server.requests)")
        rig.checkUnseen("network kept")
        await rig.stop()
    }

    @Test("a tab holding a confirm is left loaded with the reason, the dialog still held; the other tab and a blank one are released and come back in their places",
          .runLimit(.minutes(1)), .runsAlone)
    func heldDialogKept() async throws {
        let rig = try await rig("idle-tier-two-dialog", persistent: false)
        let engine = rig.engine
        let held = try await engine.openTab(in: rig.session)
        let blank = try await engine.openTab(in: rig.session)
        let plain = try await engine.openTab(in: rig.session)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        try await rig.navigate(held, "/page/1")
        try await rig.navigate(plain, "/page/2")
        try rig.view(held).callAsyncJavaScript("setTimeout(() => document.getElementById('confirm').click(), 0); return true",
                                               arguments: [:], in: nil, in: .page, completionHandler: nil)
        let deadline = ContinuousClock.now + .seconds(5)
        var dialog: PageDialog?
        while dialog == nil, ContinuousClock.now < deadline {
            dialog = try await engine.openDialogs(in: held).first
            if dialog == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let confirm = try #require(dialog, "the confirm was not held")
        #expect(confirm.kind == .confirm && confirm.message == "tier2-confirm")
        let heldPID = try rig.pid(held)

        // A call that began meanwhile skips the release: nothing changes.
        #expect(try await engine.releaseViewsWhenIdle(rig.session, stillIdle: { false }) == nil)
        #expect(try await engine.tabs(in: rig.session).count == 3)

        let release = try #require(try await engine.releaseViewsWhenIdle(rig.session, stillIdle: { true }))
        #expect(release.kept.map(\.tab) == [held], "\(release.kept)")
        #expect(release.kept.first?.reason.contains("confirm is held") == true, "\(release.kept)")
        #expect(release.released.map(\.tab) == [blank, plain] && release.released.map(\.index) == [1, 2])
        #expect(release.released.first?.history == nil && release.released.first?.url == nil, "a blank tab has no history to keep")
        #expect(try await engine.tabs(in: rig.session).map(\.tab) == [held])
        #expect(try await engine.openDialogs(in: held) == [confirm], "the dialog is still held")
        #expect(Self.isRunning(heldPID), "the kept tab's process still runs")
        _ = try await engine.answerDialog(.dismiss, in: held)
        #expect(try await rig.script("return document.body.dataset.answer", in: held) as? String == "false", "the page got the answer")

        let restore = try await engine.restoreReleasedTabs(release.released, in: rig.session)
        #expect(restore.tabs.map(\.outcome) == [.blank, .history], "\(restore.tabs)")
        #expect(try await engine.tabs(in: rig.session).map(\.tab) == [held, blank, plain], "each tab back in its place")
        #expect(try await rig.script("return document.title", in: plain) as? String == "Page 2")
        rig.checkUnseen("dialog")
        await rig.stop()
    }
}
