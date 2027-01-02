import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Idle tier 3 on WebKit (ofs-3jg.10) and the store that comes back after it (ofs-3jg.11, ofs-3jg.19), on a loopback server
/// that records the `Cookie` header of every request (`CookieEchoServer`): the release writes the session's cookies, then the
/// engine lets go of the session and its store object. With the network-ending SPI and nothing else loaded the network process
/// ends (the floor's "Networking 0" within 8 s); without it, it is left to WebKit. A persistent cookie set just before tier 3
/// (the change flush off, so only tier 3's own flush writes it) is on disk at once, and a new session on the same store, in
/// the same engine and in a new engine (a relaunch's stand-in, spike 7's R-nocarry: nothing exported or imported), sends it;
/// a session-only cookie does not come back. A profile's store another session still runs on stays open for it, and a cookie
/// set in that running store after the release is kept (the case ofs-3jg.18 lost). Each test prints `IDLE-TIER3 <case>:` lines
/// with the times measured.
///
/// Every tab is hidden: nothing is put in a window. A sentinel samples this process's on-screen windows every 10 ms for each
/// whole test and exits the process at the first sighting; no test clicks or keys into a picker, plays sound or touches the
/// clipboard. The persistent stores are the test's own, on fresh identifiers, removed at the end; the cookies are made up. The
/// tests that end the network process run alone: it serves every engine of the process.
@MainActor
@Suite("Idle tier 3 on WebKit", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct IdleTierThreeTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// The floor's time: 8 s after the last session unloads, no network process may run (one without the SPI).
    static let floorTime: Duration = .seconds(8)

    @MainActor
    private final class Rig {
        let engine: WebKitEngine
        let server: CookieEchoServer
        let store: UUID
        let sentinel: NativeSurfaceTests.ScreenSentinel
        private var engines: [WebKitEngine] = []

        init(_ label: String, features: SPIFeatures = .processWide) async throws {
            try Task.checkCancellation()
            sentinel = NativeSurfaceTests.ScreenSentinel(label: label)
            do {
                server = try await CookieEchoServer.start()
            } catch {
                sentinel.stop()
                throw error
            }
            store = UUID()
            engine = Self.engine(features: features)
            engines = [engine]
        }

        /// An engine whose cookies reach disk only through tier 3's flush (no change flush), so the test sees that flush work.
        static func engine(features: SPIFeatures = .processWide) -> WebKitEngine {
            let engine = WebKitEngine(spiFeatures: features)
            engine.actionabilityCap = .zero
            engine.cookieChangeFlush = nil
            return engine
        }

        /// Another engine over the same process, as a relaunch's new app would have; stopped with the rig.
        func newEngine() -> WebKitEngine {
            let engine = Self.engine()
            engines.append(engine)
            return engine
        }

        func session(in engine: WebKitEngine? = nil) async throws -> SessionID {
            try await (engine ?? self.engine).createSession(SessionOptions(storage: .persistent(profile: store)))
        }

        func open(_ path: String, in session: SessionID, engine: WebKitEngine? = nil) async throws -> TabID {
            let engine = engine ?? self.engine
            let tab = try await engine.openTab(in: session)
            _ = try await engine.navigate(tab, to: .url(server.url(path)), timeout: .seconds(15))
            return tab
        }

        func navigate(_ tab: TabID, _ path: String, engine: WebKitEngine? = nil) async throws {
            _ = try await (engine ?? self.engine).navigate(tab, to: .url(server.url(path)), timeout: .seconds(15))
        }

        /// The cookies the server got with a fresh page load in `tab`.
        func cookiesSent(_ tab: TabID, engine: WebKitEngine? = nil, page: Int = 9) async throws -> String {
            let engine = engine ?? self.engine
            server.clearRequests()
            try await navigate(tab, "/page/\(page)", engine: engine)
            return server.requests.last { $0.path == "/page/\(page)" }?.cookie ?? "none"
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
            for engine in engines {
                for session in engine.sessions.keys { await engine.endSession(session) }
            }
            await CookieStoreFiles.remove(store)
            server.stop()
            #expect(sentinel.samples > 0, "the sentinel never sampled", sourceLocation: sourceLocation)
            sentinel.stop()
        }
    }

    /// A made-up cookie name, letters and digits only.
    private static func token(_ kind: String) -> String { "tier3\(kind)" + UUID().uuidString.filter(\.isLetter).prefix(6).lowercased() }

    private static func seconds(_ duration: Duration) -> String {
        String(format: "%.2f", Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
    }

    /// Polls `condition` every 20 ms up to `limit`; returns how long it took to hold, or nil.
    private static func waitFor(_ limit: Duration, _ condition: () -> Bool) async -> Duration? {
        let start = ContinuousClock.now
        while !condition() {
            if ContinuousClock.now - start > limit { return nil }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return ContinuousClock.now - start
    }

    /// The network processes WebKit lists for this process (pid 0 and this process left out).
    private static func networking() -> [pid_t] {
        ((try? SPIProcesses.networkingProcesses()) ?? []).map(\.pid).filter { $0 > 0 && $0 != getpid() }
    }

    /// Those of `pids` still running as processes, whatever WebKit lists: its list can drop a process it no longer uses
    /// before the process exits.
    private static func running(_ pids: [pid_t]) -> [pid_t] {
        pids.filter { kill($0, 0) == 0 || errno == EPERM }
    }

    @Test("tier 3 writes a persistent cookie set just before, drops the session and the engine's store object, and ends the network process within the floor's time; a new session on the store, in the same engine and in a new one, gets the persistent cookie and not the session-only one",
          .runLimit(.minutes(2)), .runsAlone)
    func releaseAndComeBack() async throws {
        let rig = try await Rig("idle-tier-three")
        let engine = rig.engine
        let session = try await rig.session()
        let tab = try await rig.open("/page/1", in: session)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        let (kept, lost) = (Self.token("kept"), Self.token("lost"))
        try await rig.navigate(tab, "/set-session-cookie/\(lost)")
        try await rig.navigate(tab, "/set-persistent-cookie/\(kept)")
        let before = try await rig.cookiesSent(tab)
        #expect(before.contains("\(kept)=1") && before.contains("\(lost)=1"), "both cookies were sent before tier 3: \(before)")
        weak var oldStore = engine.keptStore(for: rig.store)
        #expect(oldStore != nil)
        let networkBefore = Self.networking()
        #expect(!networkBefore.isEmpty, "no network process listed while a page is loaded: the check below would prove nothing")

        let release = try #require(try await engine.releaseStoreWhenIdle(session, stillIdle: { true }))
        print("IDLE-TIER3 release: \(String(format: "%.0f", release.elapsedMilliseconds)) ms, network process \(String(describing: release.networkProcess))")
        #expect(release.storeReleased && !release.storeShared && release.kept.isEmpty && release.problem == nil, "\(release)")
        #expect(release.released.map(\.tab) == [tab] && release.released.first?.history?.isEmpty == false)
        #expect(release.networkProcess == .ended, "another engine of this process still had a page loaded")
        #expect(CookieStoreFiles.isOnDisk(kept, profile: rig.store), CookieStoreFiles.notOnDisk(rig.store))
        #expect(!CookieStoreFiles.isOnDisk(lost, profile: rig.store), "a session-only cookie reached disk")
        #expect(engine.keptStore(for: rig.store) == nil, "the engine keeps no reference to the store object")
        #expect(engine.sessions[session] == nil, "the engine forgot the session")
        await #expect(throws: EngineError.self) { _ = try await engine.tabs(in: session) }
        #expect(engine.lastStoreRelease == release)

        let networkGone = await Self.waitFor(Self.floorTime) { Self.networking().isEmpty && Self.running(networkBefore).isEmpty }
        print("IDLE-TIER3 network process: \(networkGone.map { "exited after \(Self.seconds($0)) s" } ?? "still running after 8 s")")
        #expect(networkGone != nil,
                "a network process still ran 8 s after tier 3: listed \(Self.networking()), running \(Self.running(networkBefore))")
        let freed = await Self.waitFor(Self.floorTime) { oldStore == nil }
        print("IDLE-TIER3 store object: \(freed.map { "freed by WebKit after \(Self.seconds($0)) s" } ?? "still held by WebKit after 8 s (the engine holds it weakly)")")
        print("IDLE-TIER3 web content processes of the process pool after the release: \(((try? SPIProcesses.webContentProcesses()) ?? []).count)")
        rig.checkUnseen("released")

        // The restore's new session on the same store, in the same engine: the store object WebKit still held, or a new one.
        let next = try await rig.session()
        if let alive = oldStore { #expect(engine.keptStore(for: rig.store) === alive, "a second object for the same store") }
        let reopened = try await engine.openTab(in: next)
        let sent = try await rig.cookiesSent(reopened, page: 2)
        print("IDLE-TIER3 same engine after tier 3 sent: \(sent)")
        #expect(sent.contains("\(kept)=1"), "the persistent cookie did not come back: \(sent)")
        #expect(!sent.contains("\(lost)=1"), "the session-only cookie came back: \(sent)")

        // The relaunch's stand-in: the first engine lets go of the store again, then a new engine opens it, nothing carried.
        let second = try #require(try await engine.releaseStoreWhenIdle(next, stillIdle: { true }))
        #expect(second.storeReleased)
        weak var againStore = engine.releasedStore(for: rig.store)
        _ = await Self.waitFor(Self.floorTime) { againStore == nil }
        let relaunched = rig.newEngine()
        let fresh = try await rig.session(in: relaunched)
        let relaunchedTab = try await relaunched.openTab(in: fresh)
        let afterRelaunch = try await rig.cookiesSent(relaunchedTab, engine: relaunched, page: 3)
        print("IDLE-TIER3 new engine on the same store sent: \(afterRelaunch)")
        #expect(afterRelaunch.contains("\(kept)=1"), "the persistent cookie did not survive tier 3 and a new engine: \(afterRelaunch)")
        #expect(!afterRelaunch.contains("\(lost)=1"), "the session-only cookie survived: \(afterRelaunch)")
        rig.checkUnseen("come back")
        await rig.stop()
    }

    @Test("without the network-ending SPI, tier 3 still writes the cookies and drops the engine's store object; the network process is left to WebKit (at most one runs 8 s on)",
          .runLimit(.minutes(2)), .runsAlone)
    func publicFallback() async throws {
        // Stubbed in this test's own engine alone, before its sessions exist, as a launch without the SPI would be.
        let features = RegistrySwap.ownFeatures()
        RegistrySwap.stub(disabling: .hardUnload, in: features)
        let rig = try await Rig("idle-tier-three-fallback", features: features)
        let engine = rig.engine
        let session = try await rig.session()
        let tab = try await rig.open("/page/1", in: session)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        let kept = Self.token("kept")
        try await rig.navigate(tab, "/set-persistent-cookie/\(kept)")
        weak var oldStore = engine.keptStore(for: rig.store)
        let networkBefore = Self.networking()

        let release = try #require(try await engine.releaseStoreWhenIdle(session, stillIdle: { true }))
        #expect(release.storeReleased && release.networkProcess == .leftToWebKit, "\(release)")
        #expect(!networkBefore.isEmpty && Self.networking() == networkBefore, "the fallback ended the network process itself")
        #expect(CookieStoreFiles.isOnDisk(kept, profile: rig.store), CookieStoreFiles.notOnDisk(rig.store))
        #expect(engine.keptStore(for: rig.store) == nil && engine.sessions[session] == nil)
        let freed = await Self.waitFor(Self.floorTime) { oldStore == nil }
        let networkGone = await Self.waitFor(Self.floorTime) { Self.networking().isEmpty && Self.running(networkBefore).isEmpty }
        print("IDLE-TIER3 fallback: store object \(freed.map { "freed after \(Self.seconds($0)) s" } ?? "still held after 8 s"), "
            + "network process \(networkGone.map { "exited after \(Self.seconds($0)) s" } ?? "still running after 8 s (\(Self.running(networkBefore)))")")
        #expect(Set(Self.networking() + Self.running(networkBefore)).count <= 1, "more than one network process 8 s after tier 3")

        let next = try await rig.session()
        let reopened = try await engine.openTab(in: next)
        let sent = try await rig.cookiesSent(reopened, page: 2)
        #expect(sent.contains("\(kept)=1"), "the persistent cookie did not come back: \(sent)")
        rig.checkUnseen("fallback")
        await rig.stop()
    }

    @MainActor private final class Asked { var waits: [Duration] = [] }

    @Test("without the cookie flush SPI, tier 3 waits until the network process has written a cookie set just before, as the quit's fallback would have, since the forgotten session is no longer the quit's to wait for; the cookie is on disk when it returns and comes back",
          .runLimit(.minutes(2)), .runsAlone)
    func noCookieFlushWaitsForTheWrite() async throws {
        // Both stubbed in this test's own engine alone: without the network-ending SPI the network process does not write
        // the jar as it ends, so only the wait can have put the cookie on disk.
        let features = RegistrySwap.ownFeatures()
        let symbols = [SPIFeature.cookieFlush, .hardUnload].flatMap(\.requiredSymbols).compactMap(SPISymbolTable.declaration)
        RegistrySwap.stub(entries: symbols.map(\.identifier), in: features)
        let rig = try await Rig("idle-tier-three-no-flush", features: features)
        let engine = rig.engine
        #expect(!engine.isCookieFlushUsable())
        let asked = Asked()
        let sleep = engine.fallbackSleep
        engine.fallbackSleep = { wait in
            asked.waits.append(wait)
            await sleep(wait)
        }
        let session = try await rig.session()
        let tab = try await rig.open("/page/1", in: session)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        let kept = Self.token("kept")
        try await rig.navigate(tab, "/set-persistent-cookie/\(kept)")

        let release = try #require(try await engine.releaseStoreWhenIdle(session, stillIdle: { true }))
        #expect(release.storeReleased && release.networkProcess != .ended, "\(release)")
        // The wait asked for is bounded; the time it took is not, as other suites can hold the main actor.
        #expect(asked.waits.count == 1, "\(asked.waits)")
        let wait = try #require(asked.waits.first)
        print("IDLE-TIER3 no cookie flush: waited \(Self.seconds(wait)) s for the network process's own write")
        #expect(wait > .milliseconds(1500) && wait <= CookieWriteWindow.longestWait, "asked for \(wait)")
        #expect(await CookieStoreFiles.becomesOnDisk(kept, profile: rig.store), CookieStoreFiles.notOnDisk(rig.store))
        #expect(engine.keptStore(for: rig.store) == nil && engine.sessions[session] == nil)

        let next = try await rig.session()
        let reopened = try await engine.openTab(in: next)
        let sent = try await rig.cookiesSent(reopened, page: 2)
        #expect(sent.contains("\(kept)=1"), "the persistent cookie did not come back: \(sent)")
        rig.checkUnseen("no cookie flush")
        await rig.stop()
    }

    @Test("a profile's store another session still runs on stays open for it: the network process stays, that session keeps its session-only cookie, a cookie it sets after the release is kept, and the restore gets the same store object back",
          .runLimit(.minutes(2)), .runsAlone)
    func sharedStoreStaysForTheOther() async throws {
        let rig = try await Rig("idle-tier-three-shared")
        let engine = rig.engine
        let released = try await rig.session()
        let running = try await rig.session()
        let releasedTab = try await rig.open("/page/1", in: released)
        let runningTab = try await rig.open("/page/2", in: running)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        let shared = Self.token("shared")
        try await rig.navigate(releasedTab, "/set-session-cookie/\(shared)")
        let runningStore = try #require(engine.sessions[running]?.dataStore)

        let release = try #require(try await engine.releaseStoreWhenIdle(released, stillIdle: { true }))
        #expect(release.storeReleased && release.storeShared && release.networkProcess == .keptForOtherSessions, "\(release)")
        #expect(engine.keptStore(for: rig.store) == nil && engine.releasedStore(for: rig.store) === runningStore)
        let stillSent = try await rig.cookiesSent(runningTab, page: 3)
        #expect(stillSent.contains("\(shared)=1"), "the running session lost the session-only cookie: \(stillSent)")

        // A persistent cookie set in the running store after the release: written at its own tier 3, not dropped.
        let later = Self.token("later")
        try await rig.navigate(runningTab, "/set-persistent-cookie/\(later)")
        let restored = try await rig.session()
        #expect(engine.keptStore(for: rig.store) === runningStore, "the restore got a second object for the running store")
        let restoredTab = try await engine.openTab(in: restored)
        let restoredSent = try await rig.cookiesSent(restoredTab, page: 4)
        #expect(restoredSent.contains("\(later)=1") && restoredSent.contains("\(shared)=1"), "\(restoredSent)")
        _ = try #require(try await engine.releaseStoreWhenIdle(restored, stillIdle: { true }))
        let last = try #require(try await engine.releaseStoreWhenIdle(running, stillIdle: { true }))
        #expect(last.storeReleased && !last.storeShared && last.networkProcess == .ended, "\(last)")
        #expect(CookieStoreFiles.isOnDisk(later, profile: rig.store), CookieStoreFiles.notOnDisk(rig.store))
        rig.checkUnseen("shared")
        await rig.stop()
    }

    @Test("a session that stops being idle keeps everything: before its pages go nothing changes; after they go the store stays and the pages reopen in the same session",
          .runLimit(.minutes(2)), .runsAlone)
    func stopsBeingIdle() async throws {
        let rig = try await Rig("idle-tier-three-busy")
        let engine = rig.engine
        let session = try await rig.session()
        let tab = try await rig.open("/page/1", in: session)
        try #require(NativePopupSuppression.menuRoute == .menuGate, "the menu gate must be in place before the pages load")
        #expect(try await engine.releaseStoreWhenIdle(session, stillIdle: { false }) == nil)
        #expect(try await engine.tabs(in: session).map(\.tab) == [tab], "nothing was released")

        // Idle while the pages go, busy once they are gone (a call began during the cookie flush).
        let busyAfterRelease: @Sendable () -> Bool = {
            MainActor.assumeIsolated { engine.sessions[session]?.tabs.isEmpty == false }
        }
        let release = try #require(try await engine.releaseStoreWhenIdle(session, stillIdle: busyAfterRelease))
        #expect(!release.storeReleased && release.released.map(\.tab) == [tab] && release.problem?.contains("stopped being idle") == true,
                "\(release)")
        #expect(engine.keptStore(for: rig.store) != nil && engine.sessions[session]?.holdsReleasedTabs == true)
        let restore = try await engine.restoreReleasedTabs(release.released, in: session)
        #expect(restore.tabs.map(\.tab) == [tab] && restore.tabs.allSatisfy(\.isOpen))
        rig.checkUnseen("busy")
        await rig.stop()
    }
}
