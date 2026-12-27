import AppKit
import Darwin
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit

@testable import WebKitEngine

/// The change flush's timing rule (ofs-9q7, `CookieFlushPlan`), without WebKit: a small event simulation feeds it changes
/// at given times, wakes it when it asks, and ends each flush after `flushTakes`.
@Suite("Cookie flush plan", .registryIsolated, .timeLimit(.hangBackstop))
struct CookieFlushPlanTests {
    private static let start = ContinuousClock.now
    private static func at(_ milliseconds: Double) -> ContinuousClock.Instant { start + .microseconds(Int(milliseconds * 1000)) }
    private static func milliseconds(_ instant: ContinuousClock.Instant) -> Double {
        let (seconds, attoseconds) = (instant - start).components
        return Double(seconds) * 1000 + Double(attoseconds) / 1e15
    }

    private static let schedule = CookieFlushPlan.Schedule(quiet: .milliseconds(50), maxLatency: .milliseconds(100), stall: .seconds(2))

    /// When each flush was asked for, and the longest any change waited from its time to the end of the first flush asked
    /// at or after it.
    private struct Run {
        var asked: [Double] = []
        var longestWait: Double = 0
    }

    /// Changes at `changes` (ms); every flush ends `flushTakes` ms after it is asked, unless `neverEnds`.
    private static func simulate(_ changes: [Double], flushTakes: Double = 1, neverEnds: Bool = false,
                                 schedule: CookieFlushPlan.Schedule = schedule) -> Run {
        var plan = CookieFlushPlan(schedule: schedule)
        var run = Run()
        var wake: Double?
        var ending: (number: Int, at: Double)?
        var pending = changes.sorted()
        var ends: [(asked: Double, ended: Double)] = []
        func apply(_ step: CookieFlushPlan.Step, now: Double) {
            switch step {
            case .idle: wake = nil
            case .wake(let instant): wake = milliseconds(instant)
            case .flush(let number):
                wake = nil
                run.asked.append(now)
                if !neverEnds { ending = (number, now + flushTakes) }
                ends.append((now, neverEnds ? .infinity : now + flushTakes))
            }
        }
        while true {
            let candidates = [pending.first, wake, ending?.at].compactMap(\.self)
            guard let now = candidates.min() else { break }
            if let end = ending, end.at == now {
                ending = nil
                apply(plan.flushEnded(end.number, at: at(now)), now: now)
            } else if let change = pending.first, change == now {
                pending.removeFirst()
                apply(plan.changed(at: at(now)), now: now)
            } else {
                apply(plan.next(at: at(now)), now: now)
            }
            if now > 60_000 { break }
        }
        for change in changes {
            let written = ends.first { $0.asked >= change }?.ended ?? .infinity
            run.longestWait = max(run.longestWait, written - change)
        }
        return run
    }

    @Test("one change is flushed once, a quiet period after it")
    func single() {
        var plan = CookieFlushPlan(schedule: Self.schedule)
        #expect(plan.next(at: Self.at(0)) == .idle)
        #expect(plan.changed(at: Self.at(0)) == .wake(at: Self.at(50)))
        #expect(plan.next(at: Self.at(49)) == .wake(at: Self.at(50)))
        #expect(plan.next(at: Self.at(50)) == .flush(1))
        #expect(plan.next(at: Self.at(51)) == .idle)
        #expect(plan.flushEnded(1, at: Self.at(52)) == .idle)
        #expect(Self.simulate([0]).asked == [50])
    }

    @Test("a burst of 100 changes costs one flush")
    func burst() {
        let run = Self.simulate((0..<100).map { Double($0) * 0.1 })
        #expect(run.asked == [59.9], "\(run.asked)")
        #expect(run.longestWait <= 101, "\(run.longestWait)")
    }

    @Test("changes that never stop are flushed every maxLatency, and none waits longer than maxLatency plus a flush")
    func stream() {
        // Every 20 ms for 1 s: one window each 100 ms.
        // Every 20 ms for 1 s: a window opens at the first change after a flush and closes 100 ms later (a change at that
        // very instant is in it), and the last change gets its quiet period.
        let fast = Self.simulate(stride(from: 0.0, through: 1000, by: 20).map(\.self), flushTakes: 2)
        #expect(fast.asked == [100, 220, 340, 460, 580, 700, 820, 940, 1050], "\(fast.asked)")
        #expect(fast.longestWait <= 102.001, "\(fast.longestWait)")
        // Exactly every 50 ms, the quiet period: the next change always comes as it ends, so windows close at maxLatency.
        let fifty = Self.simulate(stride(from: 0.0, through: 5000, by: 50).map(\.self), flushTakes: 2)
        #expect(fifty.asked.count == 34, "\(fifty.asked.count)")
        #expect(fifty.longestWait <= 102.001, "\(fifty.longestWait)")
        // Further apart than the quiet period: one flush each, a quiet period after it.
        let sparse = Self.simulate([0, 200, 400])
        #expect(sparse.asked == [50, 250, 450])
    }

    @Test("a change during a flush waits for it, then goes at once if it already waited maxLatency")
    func duringFlight() {
        // The first flush is asked at 50 and takes 200 ms; changes at 60 and 70 wait for its end at 250.
        let run = Self.simulate([0, 60, 70], flushTakes: 200)
        #expect(run.asked == [50, 250], "\(run.asked)")
        // A shorter flight: the change at 60 is due at min(60 + 50, 60 + 100) = 110, after the end at 80.
        #expect(Self.simulate([0, 60], flushTakes: 30).asked == [50, 110])
    }

    @Test("a flush WebKit never confirms is given up after the stall timeout; its late answer changes nothing")
    func stall() {
        var plan = CookieFlushPlan(schedule: Self.schedule)
        _ = plan.changed(at: Self.at(0))
        #expect(plan.next(at: Self.at(50)) == .flush(1))
        #expect(plan.changed(at: Self.at(100)) == .wake(at: Self.at(2050)))
        #expect(plan.next(at: Self.at(2050)) == .flush(2))
        #expect(plan.stalled == 1)
        #expect(plan.flushEnded(1, at: Self.at(2060)) == .idle, "the answer to the flush given up on")
        #expect(plan.inFlight?.number == 2)
        #expect(Self.simulate([0, 100], neverEnds: true).asked == [50, 2050])
    }

    @Test("cancelling drops the changes waiting, and a flush out is left to end")
    func cancel() {
        var plan = CookieFlushPlan(schedule: Self.schedule)
        _ = plan.changed(at: Self.at(0))
        plan.cancelPending()
        #expect(plan.next(at: Self.at(100)) == .idle)
        _ = plan.changed(at: Self.at(200))
        #expect(plan.next(at: Self.at(250)) == .flush(1))
        _ = plan.changed(at: Self.at(260))
        plan.cancelPending()
        #expect(plan.inFlight?.number == 1)
        #expect(plan.flushEnded(1, at: Self.at(270)) == .idle)
    }

    @Test("the product's constants: a quiet period shorter than the longest delay, which is well under 250 ms")
    func constants() {
        let standard = CookieFlushPlan.Schedule.standard
        #expect(standard.quiet < standard.maxLatency)
        #expect(standard.maxLatency <= .milliseconds(150))
        #expect(standard.stall == CookieWriteWindow.unloadFlushTimeout)
    }
}

/// Bug ofs-9q7 on the real engine: a persistent cookie must reach disk soon after a page sets it, because at a logout
/// loginwindow kills the network process (the cookie's only holder until WebKit's own write about 2 s later) before it
/// quits Offstage. A SIGKILL of that network process stands in for loginwindow.
///
/// Each test uses a fresh persistent store on a new UUID and deletes it afterwards, and reads only that store's cookie
/// file, for the test cookie's made-up name or value. The pages are loopback fixtures.
///
/// The kill: the network process is the one WebKit lists for this test process (`SPIProcesses.networkingProcesses`, the
/// `process.info` SPI), required to be exactly one, and is signalled by that pid only, never by name. Every store of every
/// engine in the process shares it, so each test that kills it runs alone (`.runsAlone`): no other test runs meanwhile.
///
/// `OFFSTAGE_MEASURE_COOKIE_KILL=1` adds the measurements: the cost of 5 s streams with the change flush on and off, and
/// the matrix, for each delay, with the change flush on and off, of how many of k trials kept the cookie, for a `Set-Cookie`
/// header and for `document.cookie` (one `cookie-kill:` JSON line per trial and a summary), then WebKit's own write delay.
@MainActor
@Suite("Cookie change flush", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct CookieChangeFlushTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// How the page writes its cookie: a `fetch` whose response carries `Set-Cookie`, or `document.cookie`.
    enum Write: String, CaseIterable, Sendable {
        case header
        case script
    }

    @MainActor
    struct Page {
        let engine: WebKitEngine
        let server: LoopbackServer
        let profile: UUID
        let session: SessionID
        let tab: TabID
        var changes: CookieChangeFlush? { engine.sessions[session]?.cookieChanges }
    }

    /// A persistent session on a fresh store with `/cookie-page` loaded, the change flush recording its steps. `prepare`
    /// gets the change flush before the first tab starts it observing.
    static func openPage(changeFlush: CookieFlushPlan.Schedule? = .standard,
                         prepare: (CookieChangeFlush) -> Void = { _ in }) async throws -> Page {
        let engine = WebKitEngine()
        engine.cookieChangeFlush = changeFlush
        let server = try await LoopbackServer.start()
        let profile = UUID()
        let session = try await engine.createSession(SessionOptions(storage: .persistent(profile: profile)))
        if let changes = engine.sessions[session]?.cookieChanges {
            changes.recordsEvents = true
            prepare(changes)
        }
        let tab = try await engine.openTab(in: session)
        _ = try await engine.navigate(tab, to: .url(server.url("/cookie-page")), timeout: .seconds(15))
        return Page(engine: engine, server: server, profile: profile, session: session, tab: tab)
    }

    /// Runs `body` on a fresh page, then closes it and deletes its store, also when `body` threw.
    static func withPage(changeFlush: CookieFlushPlan.Schedule? = .standard, prepare: (CookieChangeFlush) -> Void = { _ in },
                         _ body: (Page) async throws -> Void) async throws {
        let page = try await openPage(changeFlush: changeFlush, prepare: prepare)
        do {
            try await body(page)
        } catch {
            await close(page)
            throw error
        }
        await close(page)
    }

    /// Closes the page without another flush, and deletes the store.
    static func close(_ page: Page) async {
        page.changes?.stopObserving(flushingLast: false)
        page.changes?.cancelPending()
        for summary in (try? await page.engine.tabs(in: page.session)) ?? [] { try? await page.engine.closeTab(summary.tab) }
        page.changes?.cancelPending()
        page.server.stop()
        await CookieStoreFiles.remove(page.profile)
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.isActive)
    }

    /// Writes a 30-day cookie `name=value` and returns when the page's call came back: for a header, after the response
    /// reached the page (the network process stored the cookie before it passed the response on); for a script, after the
    /// assignment (WebContent sends it to the network process without waiting).
    @discardableResult
    static func write(_ kind: Write, name: String, value: String = "1", on page: Page) async throws -> ContinuousClock.Instant {
        let script = switch kind {
        case .header: "const response = await fetch('/set-cookie/\(name)', {cache: 'no-store'}); await response.text(); return 1"
        case .script: "document.cookie = '\(name)=\(value); Path=/; Max-Age=2592000; SameSite=Lax'; return 1"
        }
        _ = try await page.engine.evaluate(script, arguments: [:], world: .page, in: page.tab, timeout: .seconds(10))
        return .now
    }

    static func newName(_ prefix: String) -> String { "\(prefix)_\(UUID().uuidString.prefix(8).lowercased())" }

    nonisolated static func ms(_ duration: Duration) -> Double {
        let (seconds, attoseconds) = duration.components
        return Double(seconds) * 1000 + Double(attoseconds) / 1e15
    }

    nonisolated static func ms(_ instant: ContinuousClock.Instant?, after start: ContinuousClock.Instant) -> Double? {
        instant.map { ms($0 - start) }
    }

    /// The first event of `kind` at or after `start`.
    static func first(_ kind: CookieChangeFlush.Event.Kind, after start: ContinuousClock.Instant, in page: Page) -> ContinuousClock.Instant? {
        page.changes?.events.first { $0.kind == kind && $0.at >= start }?.at
    }

    /// Waits until `condition` holds, at most `limit`; returns whether it did. Main-actor work of the suites running beside
    /// this one can delay the change flush's timer, so a test waits for what it needs instead of a fixed time.
    static func waitUntil(_ limit: Duration = .seconds(3), _ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        return condition()
    }

    // MARK: Which callback fires, and when the cookie is on disk

    @Test("the store's change callback fires for a Set-Cookie header and for document.cookie, and each cookie is on disk within 100 ms",
          .runLimit(.seconds(15)), .runsAlone)
    func observedAndWritten() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try await Self.withPage { page in
            let changes = try #require(page.changes, "no change flush for a persistent session")
            #expect(changes.isObserving)
            for kind in Write.allCases {
                for _ in 0..<3 {
                    let name = Self.newName("ofs_seen_\(kind.rawValue)")
                    let started = ContinuousClock.now
                    let wrote = try await Self.write(kind, name: name, on: page)
                    let onDisk = await CookieStoreFiles.becomesOnDisk(name, profile: page.profile, within: .milliseconds(1500))
                    let written = ContinuousClock.now
                    // WebKit writes the file before it answers, so the answer can come just after the file is seen.
                    _ = try await Self.waitUntil(.milliseconds(500)) { Self.first(.confirmed, after: started, in: page) != nil }
                    let seen = Self.first(.change, after: started, in: page)
                    let confirmed = Self.first(.confirmed, after: started, in: page)
                    print("COOKIE-CHANGE \(kind.rawValue): call \(String(format: "%.1f", Self.ms(wrote - started))) ms; after the call: "
                          + "callback \(Self.ms(seen, after: wrote).map { String(format: "%.1f", $0) } ?? "none") ms, "
                          + "flush confirmed \(Self.ms(confirmed, after: wrote).map { String(format: "%.1f", $0) } ?? "none") ms, "
                          + "file seen \(String(format: "%.1f", Self.ms(written - wrote))) ms")
                    #expect(seen != nil, "no change callback for a \(kind.rawValue) cookie")
                    #expect(confirmed != nil, "no flush confirmed after a \(kind.rawValue) cookie")
                    #expect(onDisk, "the \(kind.rawValue) cookie was not on disk 1.5 s after it was set: \(CookieStoreFiles.notOnDisk(page.profile))")
                    // Measured 54-61 ms with the quiet period of 50 ms; WebKit's own write comes about 2 s after.
                    #expect(written - wrote < .milliseconds(100), "the \(kind.rawValue) cookie reached disk \(written - wrote) after it was set")
                    try await Task.sleep(for: .milliseconds(150))
                }
            }
        }
    }

    @Test("an imported cookie, with no page open, is flushed as a change too", .runLimit(.seconds(20)))
    func importFlushed() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try await Self.withPage { page in
            try await page.engine.unload(page.session, depth: .releasePages)
            let changes = try #require(page.changes)
            #expect(!changes.isObserving, "still observing with no page open")
            let before = changes.stats
            let name = Self.newName("ofs_import")
            let cookie = try #require(HTTPCookie(properties: [.name: name, .value: "1", .domain: "127.0.0.1", .path: "/",
                                                               .expires: Date(timeIntervalSinceNow: 86_400)]))
            try await page.engine.importState(SessionState(cookies: [CookieRecord(cookie)], tabURLs: []), into: page.session,
                                              timeout: .seconds(10))
            #expect(changes.stats.changes == before.changes + 1)
            #expect(try await Self.waitUntil { changes.stats.confirmed > before.confirmed }, "no flush confirmed after the import: \(changes.stats)")
            #expect(CookieStoreFiles.isOnDisk(name, profile: page.profile), CookieStoreFiles.notOnDisk(page.profile))
            #expect(changes.stats.confirmed == before.confirmed + 1, "\(changes.stats)")
        }
    }

    // MARK: Lifecycle

    @Test("a non-persistent store, an engine with the change flush off, and a macOS without the flush get no observer and no flush",
          .runLimit(.seconds(20)))
    func nothingWithoutPersistenceOrFlush() async throws {
        let engine = WebKitEngine()
        let ephemeral = try await engine.createSession(SessionOptions(storage: .ephemeral))
        #expect(engine.sessions[ephemeral]?.cookieChanges == nil)

        try await Self.withPage(changeFlush: nil) { page in
            #expect(page.changes == nil)
        }

        // The guarded flush unavailable: the session has its change flush, but it never observes and never flushes.
        let unusable = WebKitEngine()
        unusable.isCookieFlushUsable = { false }
        let server = try await LoopbackServer.start()
        let profile = UUID()
        let session = try await unusable.createSession(SessionOptions(storage: .persistent(profile: profile)))
        let page = Page(engine: unusable, server: server, profile: profile, session: session,
                        tab: try await unusable.openTab(in: session))
        do {
            _ = try await unusable.navigate(page.tab, to: .url(server.url("/cookie-page")), timeout: .seconds(15))
            let changes = try #require(page.changes)
            #expect(!changes.isObserving)
            try await Self.write(.script, name: Self.newName("ofs_unusable"), on: page)
            try await Task.sleep(for: .milliseconds(300))
            #expect(changes.stats == CookieChangeFlush.Stats(), "\(changes.stats)")
            #expect(!changes.hasWork)
        } catch {
            await Self.close(page)
            throw error
        }
        await Self.close(page)
    }

    @Test("a page that changes no cookie costs nothing: no callback, no timer, no flush", .runLimit(.seconds(20)))
    func idleCostsNothing() async throws {
        try await Self.withPage { page in
            let changes = try #require(page.changes)
            let before = changes.stats
            _ = try await page.engine.navigate(page.tab, to: .url(page.server.url("/final")), timeout: .seconds(15))
            try await Task.sleep(for: .seconds(1))
            #expect(changes.stats == before, "\(changes.stats)")
            #expect(!changes.hasWork)
        }
    }

    @Test("the last tab closing stops observing and flushes once more; then the quit has nothing to write; a new tab observes again",
          .runLimit(.seconds(20)))
    func lastTabCloses() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try await Self.withPage { page in
            let changes = try #require(page.changes)
            let name = Self.newName("ofs_close")
            try await Self.write(.script, name: name, on: page)
            try await page.engine.closeTab(page.tab)
            #expect(!changes.isObserving)
            #expect(changes.hasWork, "no flush due after the last tab closed")
            #expect(try await Self.waitUntil { !changes.hasWork }, "the flush after the close never ended: \(changes.stats)")
            #expect(changes.stats.confirmed >= 1, "\(changes.stats)")
            #expect(CookieStoreFiles.isOnDisk(name, profile: page.profile), CookieStoreFiles.notOnDisk(page.profile))
            let quit = await page.engine.flushPersistentState(timeout: .seconds(2))
            #expect(quit.method == .nothingToWrite, "\(quit)")
            let tab = try await page.engine.openTab(in: page.session)
            #expect(changes.isObserving)
            try await page.engine.closeTab(tab)
        }
    }

    @Test("an unload, soft or hard, drops the pending change flush and writes the cookie itself; nothing is flushed after it",
          .runLimit(.seconds(20)))
    func unloadSupersedes() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        for depth in [UnloadDepth.releasePages, .terminateProcesses] {
            try await Self.withPage { page in
                let changes = try #require(page.changes)
                let name = Self.newName("ofs_unload")
                try await Self.write(.script, name: name, on: page)
                _ = try await Self.waitUntil(.milliseconds(500)) { changes.stats.changes > 0 }
                let beforeUnload = changes.stats
                try await page.engine.unload(page.session, depth: depth)
                #expect(!changes.isObserving)
                #expect(await CookieStoreFiles.becomesOnDisk(name, profile: page.profile), "\(depth): \(CookieStoreFiles.notOnDisk(page.profile))")
                try await Task.sleep(for: .milliseconds(300))
                #expect(changes.stats.flushes == beforeUnload.flushes,
                        "\(depth): a change flush was asked after the unload began: before \(beforeUnload), after \(changes.stats)")
                #expect(!changes.hasWork, "\(depth)")
            }
        }
    }

    @Test("the quit's flush drops the pending change flush: one flush for the quit, none after it", .runLimit(.seconds(20)))
    func quitSupersedes() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try await Self.withPage { page in
            let changes = try #require(page.changes)
            let name = Self.newName("ofs_quit")
            try await Self.write(.script, name: name, on: page)
            _ = try await Self.waitUntil(.milliseconds(500)) { changes.stats.changes > 0 }
            let before = changes.stats
            let flush = page.engine.flushPersistentStateNow(timeout: .seconds(2))
            #expect(flush.method == .flushed, "\(flush)")
            #expect(flush.failures.isEmpty, "\(flush)")
            #expect(flush.elapsed < .milliseconds(500), "\(flush)")
            #expect(await CookieStoreFiles.becomesOnDisk(name, profile: page.profile), CookieStoreFiles.notOnDisk(page.profile))
            try await Task.sleep(for: .milliseconds(300))
            #expect(changes.stats.flushes == before.flushes, "a change flush was asked after the quit's: before \(before), after \(changes.stats)")
            #expect(!changes.hasWork)
        }
    }

    @Test("the change flush holds neither the session nor itself: both go with the engine", .runLimit(.seconds(20)))
    func noRetainCycle() async throws {
        weak var weakChanges: CookieChangeFlush?
        weak var weakSession: WebKitSession?
        weak var weakEngine: WebKitEngine?
        try await Self.withPage { page in
            try await Self.write(.script, name: Self.newName("ofs_cycle"), on: page)
            _ = try await Self.waitUntil(.milliseconds(500)) { page.changes?.stats.changes ?? 0 > 0 }
            weakChanges = page.changes
            weakSession = page.engine.sessions[page.session]
            weakEngine = page.engine
            #expect(weakChanges?.isObserving == true)
        }
        #expect(try await Self.waitUntil { weakChanges == nil && weakSession == nil && weakEngine == nil })
        #expect(weakEngine == nil, "the engine outlived its last reference")
        #expect(weakSession == nil, "the session outlived its engine")
        #expect(weakChanges == nil, "the change flush outlived its session")
    }

    // MARK: The kill (loginwindow's SIGKILL of the network process)

    /// One kill trial's outcome.
    struct Trial: Sendable, Codable {
        let write: String
        let changeFlush: Bool
        let delayAsked: Double
        let delayActual: Double
        let kept: Bool
        let onDisk: Bool
        let callbackAfter: Double?
        let confirmedAfter: Double?
        /// A flush answered after its network process ended, which the change flush counts as failed.
        let failedAfter: Double?
        let killedPID: Int32
        let goneAfter: Double
    }

    /// The network process WebKit lists for this process: exactly one, alive, or the trial cannot be run.
    static func networkProcess() throws -> pid_t {
        let pids = try SPIProcesses.networkingProcesses().map(\.pid).filter { $0 > 0 && $0 != getpid() }
        try #require(pids.count == 1, "WebKit lists \(pids.count) network processes for this test process (\(pids)); the trial needs exactly one")
        let pid = pids[0]
        try #require(kill(pid, 0) == 0, "network process \(pid) is not running")
        return pid
    }

    private static func isRunning(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// Sets a cookie on a fresh page, SIGKILLs the network process `delay` after the page's call came back, then reads the
    /// cookie through a new store object on the same store (a new network process, so from disk).
    static func killTrial(_ kind: Write, after delay: Duration, changeFlush: Bool) async throws -> Trial {
        let profile: UUID
        let name = newName("ofs_kill_\(kind.rawValue)")
        let trial: (delay: Double, callback: Double?, confirmed: Double?, failed: Double?, pid: pid_t, gone: Double)
        do {
            let page = try await openPage(changeFlush: changeFlush ? .standard : nil)
            profile = page.profile
            do {
                let pid = try networkProcess()
                let started = ContinuousClock.now
                let wrote = try await write(kind, name: name, on: page)
                try await Task.sleep(until: wrote + delay, tolerance: .milliseconds(1), clock: .continuous)
                // Only this pid, which WebKit lists as this process's network process, checked again just before.
                try #require(try SPIProcesses.networkingProcesses().map(\.pid) == [pid], "network process \(pid) changed before the kill")
                let killedAt = ContinuousClock.now
                try #require(kill(pid, SIGKILL) == 0, "kill(\(pid), SIGKILL) failed: errno \(errno)")
                while isRunning(pid), ContinuousClock.now - killedAt < .seconds(5) { try await Task.sleep(for: .milliseconds(2)) }
                try #require(!isRunning(pid), "network process \(pid) still ran 5 s after SIGKILL")
                let gone = ms(ContinuousClock.now - killedAt)
                // WebKit answers a flush that was out as its network process ends: let that answer come.
                try await Task.sleep(for: .milliseconds(20))
                trial = (ms(killedAt - wrote), ms(first(.change, after: started, in: page), after: wrote),
                         ms(first(.confirmed, after: started, in: page), after: wrote), ms(first(.failed, after: started, in: page), after: wrote),
                         pid, gone)
            } catch {
                await close(page)
                throw error
            }
            await closeKeepingStore(page)
        }
        let onDisk = CookieStoreFiles.isOnDisk(name, profile: profile)
        let kept = await freshStoreHolds(name, profile: profile)
        await CookieStoreFiles.remove(profile)
        return Trial(write: kind.rawValue, changeFlush: changeFlush, delayAsked: ms(delay), delayActual: trial.delay, kept: kept, onDisk: onDisk,
                     callbackAfter: trial.callback, confirmedAfter: trial.confirmed, failedAfter: trial.failed, killedPID: trial.pid,
                     goneAfter: trial.gone)
    }

    /// Closes the page with no flush of any kind (no unload), leaving the store for the read.
    private static func closeKeepingStore(_ page: Page) async {
        page.changes?.stopObserving(flushingLast: false)
        page.changes?.cancelPending()
        for summary in (try? await page.engine.tabs(in: page.session)) ?? [] { try? await page.engine.closeTab(summary.tab) }
        page.changes?.cancelPending()
        page.server.stop()
    }

    /// Whether a new store object for `profile` lists the cookie. Its network process is a new one, which reads the jar
    /// from disk.
    static func freshStoreHolds(_ name: String, profile: UUID) async -> Bool {
        let store = WKWebsiteDataStore(forIdentifier: profile)
        let cookies = await store.httpCookieStore.allCookies()
        return cookies.contains { $0.name == name }
    }

    /// The delay the default run kills at. The matrix (2026-12-26) kept the cookie in all 82 trials killed 61 ms or more
    /// after the write, in 3 of 22 killed 50-61 ms after and in none of 20 killed sooner: the flush was confirmed 50-61 ms
    /// after the write. 150 ms leaves room for a slow timer.
    static let boundUnderTest: Duration = .milliseconds(150)

    @Test("with the change flush, a cookie set 150 ms before a SIGKILL of the network process is kept, by header and by script",
          .runLimit(.seconds(20)), .runsAlone)
    func killKeepsCookie() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try #require(SPIRegistry.isUsable(.processInfo))
        for kind in Write.allCases {
            for _ in 0..<3 {
                let trial = try await Self.killTrial(kind, after: Self.boundUnderTest, changeFlush: true)
                print("COOKIE-KILL on \(Self.json(trial))")
                #expect(trial.kept, "the \(kind.rawValue) cookie was lost to a SIGKILL \(trial.delayActual) ms after it was set: \(Self.json(trial))")
                #expect(trial.onDisk == trial.kept, "\(Self.json(trial))")
            }
        }
    }

    @Test("without the change flush, a cookie set 150 ms before the SIGKILL is lost: WebKit writes it only about 2 s later",
          .runLimit(.seconds(20)), .runsAlone)
    func killLosesCookieWithoutFlush() async throws {
        try #require(SPIRegistry.isUsable(.processInfo))
        for kind in Write.allCases {
            for _ in 0..<2 {
                let trial = try await Self.killTrial(kind, after: Self.boundUnderTest, changeFlush: false)
                print("COOKIE-KILL off \(Self.json(trial))")
                // WebKit's behaviour, not Offstage's: a WebKit that writes at once is no failure.
                withKnownIssue("WebKit 22626 writes a cookie change about 2 s after it", isIntermittent: true) {
                    #expect(!trial.kept, "kept without the change flush: \(Self.json(trial))")
                }
            }
        }
    }

    /// Waits until the change flush has seen its network process end, at most `limit`.
    private static func waitForEnd(of changes: CookieChangeFlush, within limit: Duration = .seconds(2)) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while !changes.networkProcessEnded, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        return changes.networkProcessEnded
    }

    private static func killNetworkProcess() async throws -> pid_t {
        let pid = try networkProcess()
        try #require(kill(pid, SIGKILL) == 0, "kill(\(pid), SIGKILL) failed: errno \(errno)")
        let killedAt = ContinuousClock.now
        while isRunning(pid), ContinuousClock.now - killedAt < .seconds(5) { try await Task.sleep(for: .milliseconds(2)) }
        try #require(!isRunning(pid), "network process \(pid) still ran 5 s after SIGKILL")
        return pid
    }

    @Test("after a SIGKILL of the network process with the page open, the due flush is dropped and the store is observed again at the next page call and not before, twice over",
          .runLimit(.seconds(20)), .runsAlone)
    func observerSurvivesNetworkProcessCrash() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try #require(SPIRegistry.isUsable(.processInfo))
        try await Self.withPage { page in
            let changes = try #require(page.changes)
            for round in 1...2 {
                // A change whose flush is still due when the network process ends: it went with the process, and its flush
                // is dropped rather than start a new network process.
                let seen = changes.stats.changes
                try await Self.write(.script, name: Self.newName("ofs_pending"), on: page)
                _ = try await Self.waitUntil(.milliseconds(40)) { changes.stats.changes > seen }
                let beforeKill = changes.stats
                let pid = try await Self.killNetworkProcess()
                #expect(try await Self.waitForEnd(of: changes), "round \(round): the exit of network process \(pid) was not seen")
                // WebKit starts no network process by itself, and the change flush waits for a page call to observe again.
                try await Task.sleep(for: .milliseconds(300))
                let listed = (try? SPIProcesses.networkingProcesses().map(\.pid)) ?? []
                #expect(changes.reobservations == round - 1, "round \(round): observed again before any page call")
                #expect(changes.stats.flushes == beforeKill.flushes, "round \(round): a flush was asked after the network process ended: \(changes.stats)")
                #expect(!changes.hasWork, "round \(round)")
                #expect(listed.isEmpty, "round \(round): a network process was started with no page call: \(listed)")
                print("COOKIE-CRASH round \(round): killed \(pid) with \(beforeKill.changes > seen ? "a flush due" : "no change seen yet"); "
                      + "300 ms later, with no page call: flushes \(beforeKill.flushes) -> \(changes.stats.flushes), network processes listed: \(listed)")
                for kind in Write.allCases {
                    let before = changes.stats
                    let name = Self.newName("ofs_after_\(kind.rawValue)")
                    let wrote = try await Self.write(kind, name: name, on: page)
                    let onDisk = await CookieStoreFiles.becomesOnDisk(name, profile: page.profile, within: .milliseconds(1000))
                    let after = ContinuousClock.now
                    print("COOKIE-CRASH round \(round) \(kind.rawValue): callbacks \(before.changes) -> \(changes.stats.changes), file seen "
                          + "\(String(format: "%.1f", Self.ms(after - wrote))) ms after the call")
                    #expect(changes.stats.changes > before.changes, "round \(round): the \(kind.rawValue) change after the crash was not observed")
                    #expect(onDisk && after - wrote < .milliseconds(500), "round \(round): the \(kind.rawValue) cookie after the crash was not on disk within 500 ms")
                }
                #expect(changes.reobservations == round)
                #expect(!changes.networkProcessEnded)
            }
        }
    }

    @Test("a flush out when its network process is killed is answered, but not counted as written, and nothing more is asked",
          .runLimit(.seconds(20)), .runsAlone)
    func flushOutWhenKilled() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try #require(SPIRegistry.isUsable(.processInfo))
        let name = Self.newName("ofs_inflight")
        let page = try await Self.openPage()
        do {
            let changes = try #require(page.changes)
            let pid = try Self.networkProcess()
            let started = ContinuousClock.now
            try await Self.write(.script, name: name, on: page)
            try #require(try await Self.waitUntil(.milliseconds(40)) { changes.stats.changes > 0 }, "no change callback")
            // Stopped, the network process cannot answer the flush the change flush asks for in 50 ms; then it is killed.
            try #require(kill(pid, SIGSTOP) == 0, "kill(\(pid), SIGSTOP) failed: errno \(errno)")
            let asked = try await Self.waitUntil(.seconds(1)) { Self.first(.asked, after: started, in: page) != nil }
            let beforeKill = changes.stats
            try #require(try SPIProcesses.networkingProcesses().map(\.pid) == [pid], "network process \(pid) changed before the kill")
            try #require(kill(pid, SIGKILL) == 0, "kill(\(pid), SIGKILL) failed: errno \(errno)")
            let killedAt = ContinuousClock.now
            while Self.isRunning(pid), ContinuousClock.now - killedAt < .seconds(5) { try await Task.sleep(for: .milliseconds(2)) }
            #expect(asked, "no flush was asked of the stopped network process")
            #expect(beforeKill.confirmed == 0, "\(beforeKill)")
            let answered = try await Self.waitUntil(.milliseconds(500)) { Self.first(.failed, after: killedAt, in: page) != nil }
            try await Task.sleep(for: .milliseconds(300))
            let listed = (try? SPIProcesses.networkingProcesses().map(\.pid)) ?? []
            print("COOKIE-INFLIGHT: before the kill \(beforeKill); after \(changes.stats); network processes listed 300 ms later: \(listed)")
            #expect(answered, "the flush out was not answered as failed: \(changes.stats)")
            #expect(changes.stats.confirmed == 0, "a flush its network process never answered was counted as written: \(changes.stats)")
            #expect(changes.stats.flushes == beforeKill.flushes, "a flush was asked after the kill: \(changes.stats)")
            #expect(changes.networkProcessEnded)
            #expect(!changes.hasWork)
            #expect(listed.isEmpty, "a network process was started with no page call: \(listed)")
        } catch {
            for pid in (try? SPIProcesses.networkingProcesses().map(\.pid)) ?? [] where pid > 0 && pid != getpid() { kill(pid, SIGCONT) }
            await Self.close(page)
            throw error
        }
        await Self.closeKeepingStore(page)
        let kept = await Self.freshStoreHolds(name, profile: page.profile)
        #expect(!kept, "the cookie was kept though its flush was never written")
        await CookieStoreFiles.remove(page.profile)
    }

    /// The network processes WebKit lists for this test process, unfiltered, so one still starting counts too.
    private static func listedNetworkProcesses() -> [pid_t] { (try? SPIProcesses.networkingProcesses().map(\.pid)) ?? [] }

    /// Pins what the comments in `WebKitEngine+Durability.swift`, `WebKitEngine.unload`, `CookieChangeFlush` and
    /// `SPIConfiguration.flushCookiesToDisk`, and docs/architecture.md, say about a store with no network process running.
    @Test("a flush asked with no network process running, after a hard unload ended it or after a SIGKILL, is answered at once and starts none; adding the observer starts one",
          .runLimit(.seconds(10)), .runsAlone)
    func flushWithNoNetworkProcess() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try #require(SPIRegistry.isUsable(.processInfo))
        try #require(SPIRegistry.isUsable(.hardUnload))
        // A hard unload: its flush writes the jar, then it ends the network process (no page is loaded in any engine of the
        // process, as the test runs alone); the guarded flush is then asked of the same store, as a quit would.
        try await Self.withPage { page in
            let name = Self.newName("ofs_unloaded")
            try await Self.write(.script, name: name, on: page)
            let pid = try Self.networkProcess()
            try await page.engine.unload(page.session, depth: .terminateProcesses)
            try #require(page.engine.lastHardUnloadKeptNetworkProcess == false, "the hard unload kept the network process: a page is loaded elsewhere")
            let ended = try await Self.waitUntil(.seconds(5)) { !Self.isRunning(pid) && Self.listedNetworkProcesses().isEmpty }
            try #require(ended, "network process \(pid) still listed 5 s after the hard unload: \(Self.listedNetworkProcesses())")
            #expect(CookieStoreFiles.isOnDisk(name, profile: page.profile), CookieStoreFiles.notOnDisk(page.profile))
            let store = try #require(page.engine.sessions[page.session]?.dataStore)
            let asked = ContinuousClock.now
            var failure: String?
            do {
                try await SPIConfiguration.flushCookiesToDisk(of: store, timeout: .seconds(2))
            } catch {
                failure = "\(error)"
            }
            let answered = ContinuousClock.now - asked
            try await Task.sleep(for: .milliseconds(300))
            let listed = Self.listedNetworkProcesses()
            print("COOKIE-NO-NETWORK after a hard unload that ended \(pid): flush answered in \(String(format: "%.2f", Self.ms(answered))) ms "
                  + "(\(failure ?? "no error")); network processes listed 300 ms later: \(listed)")
            #expect(failure == nil, "the flush after the hard unload failed: \(failure ?? "")")
            #expect(answered < .milliseconds(100), "the flush after the hard unload took \(answered)")
            #expect(listed.isEmpty, "the flush after the hard unload started network process \(listed)")
            // Adding the observer with no network process running, which is why the change flush observes again only at a
            // page call after the network process ended.
            let changes = try #require(page.changes)
            changes.startObserving()
            try await Task.sleep(for: .milliseconds(300))
            let observing = Self.listedNetworkProcesses()
            changes.stopObserving(flushingLast: false)
            print("COOKIE-NO-NETWORK after the hard unload: adding the observer, network processes listed 300 ms later: \(observing)")
            #expect(!observing.isEmpty, "adding the observer started no network process: CookieChangeFlush and docs/architecture.md say it does")
        }
        // A logout: loginwindow kills the network process with the page open, then the quit flushes at once.
        try await Self.withPage { page in
            let changes = try #require(page.changes)
            let name = Self.newName("ofs_logout")
            try await Self.write(.script, name: name, on: page)
            _ = try await Self.waitUntil(.milliseconds(40)) { changes.stats.changes > 0 }
            let pid = try await Self.killNetworkProcess()
            #expect(try await Self.waitForEnd(of: changes), "the exit of network process \(pid) was not seen")
            let quit = page.engine.flushPersistentStateNow(timeout: .seconds(2))
            try await Task.sleep(for: .milliseconds(300))
            let listed = Self.listedNetworkProcesses()
            let onDisk = CookieStoreFiles.isOnDisk(name, profile: page.profile)
            print("COOKIE-NO-NETWORK after a SIGKILL of \(pid): the quit's flush \(quit); network processes listed 300 ms later: \(listed); "
                  + "the cookie set just before the kill on disk: \(onDisk)")
            #expect(quit.elapsed < .milliseconds(100), "the quit's flush waited for a network process that was gone: \(quit)")
            #expect(listed.isEmpty, "the quit's flush started network process \(listed)")
            // It says so instead of counting the store as flushed (ofs-e1k), and so does the menubar quit's flush.
            #expect(quit.method == .noNetworkProcess && quit.stores == 1 && quit.unwritten == 1 && quit.failures.isEmpty, "\(quit)")
            #expect(quit.description.hasPrefix("no-network-process: 1 persistent store in "), "\(quit)")
            let menubar = await page.engine.flushPersistentState(timeout: .seconds(2))
            #expect(menubar.method == .noNetworkProcess && menubar.unwritten == 1, "\(menubar)")
        }
    }

    @Test("the quit's flush reports a store it had no network process to write as not written, and leaves it unflushed; when the network processes cannot be listed it flushes as before",
          .runLimit(.seconds(10)))
    func quitWithoutNetworkProcessSaysSo() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try await Self.withPage { page in
            let name = Self.newName("ofs_unwritten")
            try await Self.write(.script, name: name, on: page)
            let session = try #require(page.engine.sessions[page.session])
            page.engine.listNetworkProcesses = { [] }
            let now = page.engine.flushPersistentStateNow(timeout: .seconds(2))
            #expect(now == PersistentStateFlush(method: .noNetworkProcess, stores: 1, elapsed: now.elapsed, unwritten: 1), "\(now)")
            let later = await page.engine.flushPersistentState(timeout: .seconds(2))
            #expect(later.method == .noNetworkProcess && later.unwritten == 1, "\(later)")
            #expect(session.hasUnflushedCookieActivity, "a store nothing was written for still counts as unwritten")
            // A process that is listed but has ended counts as none.
            page.engine.listNetworkProcesses = { [999_999] }
            #expect(page.engine.flushPersistentStateNow(timeout: .seconds(2)).method == .noNetworkProcess)
            // Unknown: process.info unavailable, a listed process with no pid yet (still launching), or this process's own
            // pid. The flush is asked, as before ofs-e1k.
            for (label, listing) in [("unavailable", nil), ("launching", [0]), ("own pid", [getpid()]),
                                     ("launching beside an ended one", [0, 999_999])] as [(String, [pid_t]?)] {
                page.engine.listNetworkProcesses = { listing }
                let unknown = page.engine.flushPersistentStateNow(timeout: .seconds(2))
                #expect(unknown.method == .flushed && unknown.unwritten == 0 && unknown.failures.isEmpty, "\(label): \(unknown)")
            }
            #expect(CookieStoreFiles.isOnDisk(name, profile: page.profile), CookieStoreFiles.notOnDisk(page.profile))
        }
    }

    @Test("without process.info there is no exit watch: after a SIGKILL the store stays unobserved until the last tab closes, whose flush writes a change made meanwhile, and a new tab observes again",
          .runLimit(.seconds(10)), .runsAlone)
    func noExitWatchWithoutProcessInfo() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        // The change flush gets no pid, as without process.info; the test itself still finds the process to kill.
        try #require(SPIRegistry.isUsable(.processInfo))
        try await Self.withPage(prepare: { $0.listNetworkProcesses = { nil } }) { page in
            let changes = try #require(page.changes)
            // Observing and flushing need no pid.
            let first = Self.newName("ofs_nowatch_first")
            let wrote = try await Self.write(.script, name: first, on: page)
            #expect(await CookieStoreFiles.becomesOnDisk(first, profile: page.profile, within: .milliseconds(1000)),
                    CookieStoreFiles.notOnDisk(page.profile))
            #expect(ContinuousClock.now - wrote < .milliseconds(500), "the first cookie reached disk \(ContinuousClock.now - wrote) after it was set")
            #expect(try await Self.waitUntil(.milliseconds(500)) { !changes.hasWork && changes.stats.confirmed >= 1 }, "\(changes.stats)")

            let pid = try await Self.killNetworkProcess()
            try await Task.sleep(for: .milliseconds(300))
            #expect(!changes.networkProcessEnded, "the exit of network process \(pid) was seen with no watch")
            #expect(changes.isObserving)
            // The next page call cannot tell that the network process ended, so the store is not observed again, and WebKit
            // reports no change from the network process it starts for the call.
            let before = changes.stats
            let meanwhile = Self.newName("ofs_nowatch_meanwhile")
            try await Self.write(.script, name: meanwhile, on: page)
            try await Task.sleep(for: .milliseconds(300))
            print("COOKIE-NO-WATCH: killed \(pid); a change after it: callbacks \(before.changes) -> \(changes.stats.changes), "
                  + "flushes \(before.flushes) -> \(changes.stats.flushes), on disk \(CookieStoreFiles.isOnDisk(meanwhile, profile: page.profile))")
            #expect(changes.reobservations == 0)
            // WebKit's behaviour, not Offstage's: a WebKit that keeps reporting after a crash is no failure.
            withKnownIssue("WebKit 22626 reports no change from a network process started after the observer was added", isIntermittent: true) {
                #expect(changes.stats.changes == before.changes, "the change after the kill was observed with no exit watch: \(changes.stats)")
            }

            // The last tab closing counts as a change, so its flush writes the jar, the change made meanwhile included.
            try await page.engine.closeTab(page.tab)
            #expect(!changes.isObserving)
            #expect(try await Self.waitUntil { !changes.hasWork }, "the flush after the close never ended: \(changes.stats)")
            #expect(CookieStoreFiles.isOnDisk(meanwhile, profile: page.profile),
                    "the change made while unobserved was not written by the close's flush: \(CookieStoreFiles.notOnDisk(page.profile))")

            // A new tab observes again: its change is seen and on disk within the usual window.
            let tab = try await page.engine.openTab(in: page.session)
            #expect(changes.isObserving)
            _ = try await page.engine.navigate(tab, to: .url(page.server.url("/cookie-page")), timeout: .seconds(15))
            let reopened = Page(engine: page.engine, server: page.server, profile: page.profile, session: page.session, tab: tab)
            let seen = changes.stats.changes
            let last = Self.newName("ofs_nowatch_last")
            let wroteLast = try await Self.write(.script, name: last, on: reopened)
            let onDisk = await CookieStoreFiles.becomesOnDisk(last, profile: page.profile, within: .milliseconds(1000))
            let after = ContinuousClock.now - wroteLast
            #expect(changes.stats.changes > seen, "the new tab's change was not observed: \(changes.stats)")
            #expect(onDisk && after < .milliseconds(500), "the new tab's cookie was not on disk within 500 ms: \(after)")
        }
    }

    // MARK: Cost

    /// What one cost scenario cost: the change flush's own count, and the network process's CPU time over the scenario.
    struct Cost: CustomStringConvertible {
        var stats = CookieChangeFlush.Stats()
        var networkCPU: Double = 0
        /// From the last write to the newest value seen in the cookie file, or nil when it was not seen within the poll.
        var newestOnDisk: Duration?
        var writesSpan: Duration = .zero

        var description: String {
            let perFlush = stats.confirmed > 0 ? ms(stats.flushTime) / Double(stats.confirmed) : 0
            return "writes over \(String(format: "%.0f", ms(writesSpan))) ms; newest value on disk "
                + "\(newestOnDisk.map { String(format: "%.1f ms", ms($0)) } ?? "not seen") after the last write; callbacks \(stats.changes), "
                + "flushes \(stats.flushes) (confirmed \(stats.confirmed), failed \(stats.failed)), flush time \(String(format: "%.2f", ms(stats.flushTime))) ms "
                + "(mean \(String(format: "%.2f", perFlush)) ms, longest \(String(format: "%.2f", ms(stats.longestFlush))) ms); "
                + "network process CPU \(String(format: "%.1f", networkCPU * 1000)) ms"
        }
    }

    private static func networkCPU() -> Double {
        ((try? SPIProcesses.networkingProcesses()) ?? []).reduce(0) { $0 + $1.userCPUSeconds + $1.systemCPUSeconds }
    }

    /// Sets `count` cookies with one script: a tight loop of `document.cookie` assignments.
    private static func setCookies(_ count: Int, prefix: String, on page: Page) async throws {
        _ = try await page.engine.evaluate("""
            for (let i = 0; i < \(count); i++) document.cookie = '\(prefix)_' + i + '=1; Path=/; Max-Age=2592000; SameSite=Lax'; return 1
            """, arguments: [:], world: .page, in: page.tab, timeout: .seconds(10))
    }

    /// 100 cookies in one tight loop, on a fresh store.
    private static func burstCost(changeFlush: Bool) async throws -> Cost {
        var cost = Cost()
        try await withPage(changeFlush: changeFlush ? .standard : nil) { page in
            let prefix = newName("ofs_burst")
            let cpu = networkCPU()
            let started = ContinuousClock.now
            try await setCookies(100, prefix: prefix, on: page)
            let ended = ContinuousClock.now
            cost.writesSpan = ended - started
            if await CookieStoreFiles.becomesOnDisk("\(prefix)_99", profile: page.profile, within: .milliseconds(3000)) { cost.newestOnDisk = .now - ended }
            try await Task.sleep(for: .milliseconds(300))
            cost.stats = page.changes?.stats ?? CookieChangeFlush.Stats()
            cost.networkCPU = networkCPU() - cpu
        }
        return cost
    }

    /// One cookie rewritten by a script call every 50 ms, `writes` times (100: 5 s), on a fresh store that first gets `jar`
    /// other cookies (the change flush's count is taken after those are written).
    private static func streamCost(changeFlush: Bool, jar: Int, writes: Int = 100) async throws -> Cost {
        var cost = Cost()
        try await withPage(changeFlush: changeFlush ? .standard : nil) { page in
            if jar > 0 {
                let prefix = newName("ofs_jar")
                try await setCookies(jar, prefix: prefix, on: page)
                _ = await CookieStoreFiles.becomesOnDisk("\(prefix)_\(jar - 1)", profile: page.profile, within: .milliseconds(3000))
                try await Task.sleep(for: .milliseconds(300))
            }
            let before = page.changes?.stats ?? CookieChangeFlush.Stats()
            let name = newName("ofs_stream")
            let token = UUID().uuidString.prefix(6).lowercased()
            let cpu = networkCPU()
            let start = ContinuousClock.now
            var last = start
            for index in 0..<writes {
                try await write(.script, name: name, value: "v\(index)x\(token)", on: page)
                last = .now
                try await Task.sleep(until: start + .milliseconds(50 * (index + 1)), tolerance: .milliseconds(1), clock: .continuous)
            }
            cost.writesSpan = last - start
            if await CookieStoreFiles.becomesOnDisk("v\(writes - 1)x\(token)", profile: page.profile, within: .milliseconds(changeFlush ? 1000 : 6000)) {
                cost.newestOnDisk = .now - last
            }
            try await Task.sleep(for: .milliseconds(300))
            let after = page.changes?.stats ?? CookieChangeFlush.Stats()
            cost.stats = CookieChangeFlush.Stats(changes: after.changes - before.changes, flushes: after.flushes - before.flushes,
                                                 confirmed: after.confirmed - before.confirmed, failed: after.failed - before.failed,
                                                 flushTime: after.flushTime - before.flushTime, longestFlush: after.longestFlush)
            cost.networkCPU = networkCPU() - cpu
        }
        return cost
    }

    /// What the default run checks of a burst and a stream with the change flush on.
    private static func expectBounded(burst: Cost, stream: Cost, label: String) {
        #expect(burst.newestOnDisk.map { $0 < .milliseconds(500) } == true, "burst: \(burst)")
        #expect(burst.stats.changes == 100, "one callback per cookie: \(burst)")
        #expect((1...2).contains(burst.stats.flushes), "burst: \(burst)")
        #expect(stream.newestOnDisk.map { $0 < .milliseconds(500) } == true, "\(label): \(stream)")
        // At most one flush per quiet period, so never more than one per change; measured: 42-46 for 100 changes.
        #expect(stream.stats.flushes <= stream.stats.changes, "\(label): \(stream)")
        #expect(stream.stats.failed == 0, "\(label): \(stream)")
    }

    @Test("cost: 100 cookies in a tight loop cost one flush; one cookie rewritten every 50 ms for 1 s costs at most a flush a change",
          .runLimit(.seconds(15)), .runsAlone)
    func cost() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        let burst = try await Self.burstCost(changeFlush: true)
        print("COOKIE-COST on burst of 100: \(burst)")
        let stream = try await Self.streamCost(changeFlush: true, jar: 0, writes: 20)
        print("COOKIE-COST on 1 s stream: \(stream)")
        Self.expectBounded(burst: burst, stream: stream, label: "1 s stream")
    }

    @Test("cost measured: the burst, and the stream for 5 s on a 1-cookie and a 250-cookie jar, change flush on and off (OFFSTAGE_MEASURE_COOKIE_KILL=1)",
          .enabled(if: measuresMatrix), .runLimit(.seconds(90)), .runsAlone)
    func costMeasured() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        for flush in [true, false] {
            let label = flush ? "on" : "off"
            let burst = try await Self.burstCost(changeFlush: flush)
            print("COOKIE-COST \(label) burst of 100: \(burst)")
            let stream = try await Self.streamCost(changeFlush: flush, jar: 0)
            print("COOKIE-COST \(label) stream: \(stream)")
            let bigJar = try await Self.streamCost(changeFlush: flush, jar: 250)
            print("COOKIE-COST \(label) stream on a 250-cookie jar: \(bigJar)")
            guard flush else { continue }
            Self.expectBounded(burst: burst, stream: stream, label: "stream")
            Self.expectBounded(burst: burst, stream: bigJar, label: "stream on a 250-cookie jar")
        }
    }

    // MARK: The matrix (opt-in)

    /// The measurements behind `CookieWriteWindow`'s constants, about 4 minutes in all: the cost on and off, the kill matrix
    /// and WebKit's own write delay.
    nonisolated static let measuresMatrix = ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_COOKIE_KILL"] == "1"

    @Test("matrix: kept of k trials per delay, change flush on and off, header and script (OFFSTAGE_MEASURE_COOKIE_KILL=1)",
          .enabled(if: measuresMatrix), .runLimit(.minutes(5)), .runsAlone)
    func matrix() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try #require(SPIRegistry.isUsable(.processInfo))
        let environment = ProcessInfo.processInfo.environment
        let delays = (environment["OFFSTAGE_COOKIE_KILL_DELAYS"] ?? "0,25,50,75,100,150,250,500,1000,2500")
            .split(separator: ",").compactMap { Int($0) }
        let trials = Int(environment["OFFSTAGE_COOKIE_KILL_TRIALS"] ?? "5") ?? 5
        var results: [Trial] = []
        for delay in delays {
            for trial in 0..<trials {
                for flush in [true, false] {
                    // Alternate the order, so neither write kind always runs first.
                    for kind in trial.isMultiple(of: 2) ? Write.allCases : Array(Write.allCases.reversed()) {
                        let result = try await Self.killTrial(kind, after: .milliseconds(delay), changeFlush: flush)
                        print("cookie-kill: \(Self.json(result))")
                        results.append(result)
                    }
                }
            }
        }
        for flush in [true, false] {
            for kind in Write.allCases {
                let row = delays.map { delay -> String in
                    let cell = results.filter { $0.changeFlush == flush && $0.write == kind.rawValue && $0.delayAsked == Double(delay) }
                    return "\(delay) ms \(cell.filter(\.kept).count)/\(cell.count)"
                }
                print("cookie-kill summary: flush \(flush ? "on" : "off") \(kind.rawValue): " + row.joined(separator: ", "))
            }
        }
        let confirmed = results.filter(\.changeFlush).compactMap(\.confirmedAfter).sorted()
        let callbacks = results.filter(\.changeFlush).compactMap(\.callbackAfter).sorted()
        if !confirmed.isEmpty {
            print("cookie-kill summary: callback after the call (ms) min \(callbacks.first!) median \(callbacks[callbacks.count / 2]) max \(callbacks.last!); "
                  + "flush confirmed after the call (ms) min \(confirmed.first!) median \(confirmed[confirmed.count / 2]) max \(confirmed.last!)")
        }

        // WebKit's own write, with no change flush: one cookie set on a quiet store of 1 or 250 cookies (the 250-cookie jar is
        // written 1 s before, so WebKit's 10 s rule applies: `ownWriteDelay`), and when it first
        // shows in the file (polled every 5 ms for 15 s).
        for jar in [0, 250] {
            for _ in 0..<3 {
                try await Self.withPage(changeFlush: nil) { page in
                    if jar > 0 {
                        let prefix = Self.newName("ofs_jar")
                        try await Self.setCookies(jar, prefix: prefix, on: page)
                        _ = await CookieStoreFiles.becomesOnDisk("\(prefix)_\(jar - 1)", profile: page.profile, within: .seconds(15))
                        try await Task.sleep(for: .seconds(1))
                    }
                    let name = Self.newName("ofs_own")
                    let wrote = try await Self.write(.script, name: name, on: page)
                    let seen = await CookieStoreFiles.becomesOnDisk(name, profile: page.profile, within: .seconds(15))
                    print("cookie-kill own-write: jar \(jar): \(seen ? String(format: "%.0f ms", Self.ms(ContinuousClock.now - wrote)) : "not within 15 s")")
                }
            }
        }
    }

    // MARK: WebKit's own write delay (opt-in, ofs-6qy)

    nonisolated static let measuresOwnWrite = ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_COOKIE_OWN_WRITE"] == "1"

    /// What sets WebKit's own write delay, with no change flush: the jar's size, or how recently the store was last written
    /// (the matrix's 250-cookie case writes its cookie 1 s after the jar itself reached disk). One cookie is set with
    /// `document.cookie` after `before` cookies were set and seen on disk, and `gap` later; the time until it shows in the
    /// file is printed (`cookie-own-write:` lines), polled every 5 ms for 20 s.
    @Test("WebKit's own write delay by jar size and by the time since the store's last write (OFFSTAGE_MEASURE_COOKIE_OWN_WRITE=1)",
          .enabled(if: measuresOwnWrite), .runLimit(.minutes(6)))
    func ownWriteDelay() async throws {
        var cases: [(label: String, before: Int, gap: Duration)] = [
            ("fresh store", 0, .zero), ("1 cookie written 1 s before", 1, .seconds(1)), ("50 cookies written 1 s before", 50, .seconds(1)),
            ("250 cookies written 1 s before", 250, .seconds(1)), ("1 cookie written 12 s before", 1, .seconds(12)),
            ("250 cookies written 12 s before", 250, .seconds(12)),
        ]
        // OFFSTAGE_OWN_WRITE_GAPS=5,8,9.5 measures only a 1-cookie jar written that many seconds before, to find the edge.
        if let gaps = ProcessInfo.processInfo.environment["OFFSTAGE_OWN_WRITE_GAPS"] {
            cases = gaps.split(separator: ",").compactMap { Double($0) }.map { ("1 cookie written \($0) s before", 1, .milliseconds(Int($0 * 1000))) }
        }
        for (label, before, gap) in cases {
            var delays: [String] = []
            for _ in 0..<3 {
                try await Self.withPage(changeFlush: nil) { page in
                    if before > 0 {
                        let prefix = Self.newName("ofs_jar")
                        try await Self.setCookies(before, prefix: prefix, on: page)
                        let landed = await CookieStoreFiles.becomesOnDisk("\(prefix)_\(before - 1)", profile: page.profile, within: .seconds(20))
                        try #require(landed, "\(label): the jar of \(before) never reached disk")
                        try await Task.sleep(for: gap)
                    }
                    let name = Self.newName("ofs_own")
                    let wrote = try await Self.write(.script, name: name, on: page)
                    let seen = await CookieStoreFiles.becomesOnDisk(name, profile: page.profile, within: .seconds(20))
                    delays.append(seen ? String(format: "%.0f", Self.ms(ContinuousClock.now - wrote)) : "over 20000")
                }
            }
            print("cookie-own-write: \(label): \(delays.joined(separator: ", ")) ms")
        }
    }

    static func json(_ trial: Trial) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(trial)).flatMap { String(data: $0, encoding: .utf8) } ?? "\(trial)"
    }
}
