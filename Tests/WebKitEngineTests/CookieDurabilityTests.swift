import Foundation
import OffstageEngine
import SPIGuard
import Testing

@testable import WebKitEngine

@Suite("Cookie write window", .registryIsolated, .timeLimit(.hangBackstop))
struct CookieWriteWindowTests {
    private let now = ContinuousClock.now

    @Test("no store ever used: no wait")
    func nothingUsed() {
        #expect(CookieWriteWindow.remainingWait(lastActivity: [], now: now, cap: .seconds(3)) == .zero)
    }

    @Test("waits until the newest change is a write delay old")
    func newestCounts() {
        let wait = CookieWriteWindow.remainingWait(
            lastActivity: [now - .seconds(10), now - .milliseconds(500)], now: now, writeDelay: .milliseconds(2500), cap: .seconds(3))
        #expect(wait == .seconds(2))
    }

    @Test("a change already written needs no wait; the cap bounds a fresh one")
    func bounds() {
        #expect(CookieWriteWindow.remainingWait(lastActivity: [now - .seconds(3)], now: now, cap: .seconds(3)) == .zero)
        #expect(CookieWriteWindow.remainingWait(lastActivity: [now], now: now, cap: .seconds(1)) == .seconds(1))
        #expect(CookieWriteWindow.remainingWait(lastActivity: [now], now: now, cap: .zero) == .zero)
    }

    @Test("the write delay covers the slowest write measured on macOS 27.3 (2.09 s), and the flush timeout the slowest flush (26 ms)")
    func measuredMargins() {
        #expect(CookieWriteWindow.writeDelay > .milliseconds(2090))
        #expect(CookieWriteWindow.unloadFlushTimeout > .milliseconds(26))
        #expect(CookieWriteWindow.unloadFlushTimeout <= .seconds(2))
    }
}

/// Bug ofs-1t4.22 on the real engine: a persistent cookie the network process holds only in memory
/// (it writes about 2 s after a change) is written by `unload` and by `flushPersistentState`.
///
/// Each test uses a fresh persistent store and deletes it afterward, whether it passed or not. It
/// reads only that store's own cookie file, under this test process's own WebKit folder, for the
/// test cookie's name. Only soft unloads are used: ending the network process would disturb the
/// other suites, which run alongside in this process. The change flush (ofs-9q7) is off in every
/// rig, so what writes the cookie here is the unload's or the quit's flush alone; it has its own
/// suite, `CookieChangeFlushTests`.
@MainActor
@Suite("Cookie durability", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct CookieDurabilityTests {
    private struct Rig {
        let engine: WebKitEngine
        let server: LoopbackServer
        let session: SessionID
        let profile: UUID
        let cookie: String
        /// When the cookie first showed in the running store.
        let setAt: ContinuousClock.Instant
    }

    /// Runs `body` with a persistent session whose page has just set a 30-day cookie, seen in the
    /// running store, then closes the session's pages and deletes the store, also when something
    /// threw. `flushes: false` runs the engine as on a macOS without the flush.
    /// A rig whose cookie is not on disk yet. The network process writes a cookie about 2 s after it
    /// is set (spike 7), so on a loaded machine it can land before the test's flush, and such a run
    /// shows nothing. Up to three fresh rigs are tried before the test fails.
    private func withUnwrittenRig(_ body: (Rig) async throws -> Void) async throws {
        try await untilShown { rig in
            try await body(rig)
            return nil
        }
    }

    /// Runs `body` on fresh rigs whose cookie is not on disk yet, until one run shows what the test is for: `body` returns
    /// nil when its run did, or why it could not (the network process may have written the cookie itself), and is then
    /// run again on a fresh rig. A run that shows nothing records no issue, and its checks are not made; three such runs
    /// fail the test with their reasons, so a product that never shows it still fails.
    private func untilShown(_ body: (Rig) async throws -> String?) async throws {
        var reasons: [String] = []
        for run in 1...3 {
            var shown = false
            try await withRig { rig in
                guard !Self.isOnDisk(rig.cookie, profile: rig.profile) else {
                    reasons.append("the cookie reached disk before the flush")
                    return
                }
                if let reason = try await body(rig) { reasons.append(reason) } else { shown = true }
            }
            if shown { return }
            print("COOKIE-RECORD run \(run) showed nothing, made again: \(reasons.last ?? "")")
        }
        Issue.record("no run of 3 could show it, the machine too loaded: \(reasons.joined(separator: "; "))")
    }

    private func withRig(flushes: Bool = true, _ body: (Rig) async throws -> Void) async throws {
        let engine = WebKitEngine()
        engine.cookieChangeFlush = nil
        if !flushes { engine.isCookieFlushUsable = { false } }
        let server = try await LoopbackServer.start()
        let profile = UUID()
        var session: SessionID?
        do {
            let created = try await engine.createSession(SessionOptions(storage: .persistent(profile: profile)))
            session = created
            let tab = try await engine.openTab(in: created)
            let cookie = "ofs_durable_\(UUID().uuidString.prefix(8).lowercased())"
            _ = try await engine.navigate(tab, to: .url(server.url("/set-persistent-cookie/\(cookie)")), timeout: .seconds(15))
            let deadline = ContinuousClock.now + .seconds(5)
            while try await !engine.exportState(of: created).cookies.contains(where: { $0.name == cookie }) {
                try #require(ContinuousClock.now < deadline, "the cookie never reached the running store")
                try await Task.sleep(for: .milliseconds(10))
            }
            try await body(Rig(engine: engine, server: server, session: created, profile: profile, cookie: cookie, setAt: .now))
        } catch {
            await Self.cleanUp(engine: engine, session: session, server: server, profile: profile)
            throw error
        }
        await Self.cleanUp(engine: engine, session: session, server: server, profile: profile)
    }

    private static func cleanUp(engine: WebKitEngine, session: SessionID?, server: LoopbackServer, profile: UUID) async {
        // WebKit refuses to remove a store a live web view still uses.
        if let session { try? await engine.unload(session, depth: .releasePages) }
        server.stop()
        await CookieStoreFiles.remove(profile)
    }

    private static func isOnDisk(_ cookie: String, profile: UUID) -> Bool { CookieStoreFiles.isOnDisk(cookie, profile: profile) }

    private static func becomesOnDisk(_ cookie: String, profile: UUID) async -> Bool {
        await CookieStoreFiles.becomesOnDisk(cookie, profile: profile)
    }

    private static func notOnDisk(_ profile: UUID) -> Comment { CookieStoreFiles.notOnDisk(profile) }

    /// A run shows the flush only when the cookie was not on disk before the unload and the unload ended well inside the
    /// network process's own 2 s delay. In full runs the cookie was on disk before the unload in some runs (ofs-nox): other
    /// tests held the main actor for seconds between the set and the check. Such a run, and one whose unload ended late
    /// because the main actor was held meanwhile (its lag, `MainActorLag`, accounts for the lateness), shows nothing and is
    /// made again on a fresh rig (`untilShown`). An unload that is late by itself fails at once.
    @Test("unload writes a persistent session's just-set cookie before it returns, well inside the network process's 2 s delay")
    func unloadWritesCookie() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        let bound = Duration.milliseconds(1500)
        try await untilShown { rig in
            let lag = MainActorLag()
            try await rig.engine.unload(rig.session, depth: .releasePages)
            let age = ContinuousClock.now - rig.setAt
            let held = lag.stop().total
            let onDisk = await Self.becomesOnDisk(rig.cookie, profile: rig.profile)
            if age >= bound, age - held < bound {
                return "the unload ended \(age) after the cookie was set, \(held) of it the main actor held by other work"
            }
            #expect(onDisk, Self.notOnDisk(rig.profile))
            #expect(age < bound, "the unload ended \(age) after the cookie was set (main-actor lag \(held)); the network process may have written it itself")
            return nil
        }
    }

    @Test("after the unload's flush the quit leaves the store alone, until a page opens in the session again")
    func quitSkipsFlushedStore() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try await withRig { rig in
            try await rig.engine.unload(rig.session, depth: .releasePages)
            let skipped = await rig.engine.flushPersistentState(timeout: .seconds(2))
            #expect(skipped == PersistentStateFlush(method: .nothingToWrite, stores: 0, upToDate: 1, elapsed: .zero), "\(skipped)")
            #expect(skipped.description == "nothing-to-write: 0 persistent stores in 0 ms (1 up to date)")

            _ = try await rig.engine.openTab(in: rig.session)
            let flushed = await rig.engine.flushPersistentState(timeout: .seconds(2))
            #expect(flushed.method == .flushed, "\(flushed)")
            #expect(flushed.stores == 1)
            #expect(flushed.upToDate == 0)
            #expect(flushed.failures.isEmpty, "\(flushed)")
        }
    }

    @Test("unload ends the session's event streams before it waits for the flush, so a stream started meanwhile keeps its events")
    func streamsEndBeforeFlush() async throws {
        @MainActor final class Box { var stream: AsyncStream<EngineEvent>? }
        try await withRig { rig in
            let before = try await rig.engine.events(for: rig.session)
            let during = Box()
            let usable = rig.engine.isCookieFlushUsable
            rig.engine.isCookieFlushUsable = { [weak engine = rig.engine, session = rig.session] in
                // Runs inside the unload, just before its flush: a caller starting a stream now.
                if during.stream == nil { during.stream = engine?.sessions[session]?.makeEventStream() }
                return usable()
            }
            try await rig.engine.unload(rig.session, depth: .releasePages)
            #expect(await Self.ends(before, within: .seconds(5)), "the stream from before the unload did not end")

            let stream = try #require(during.stream, "the unload never asked whether it could flush")
            let tab = try await rig.engine.openTab(in: rig.session)
            _ = try await rig.engine.navigate(tab, to: .url(rig.server.url("/final")), timeout: .seconds(15))
            let first = await Self.firstEvent(of: stream, within: .seconds(5))
            #expect(first != nil, "the stream started during the unload's flush got no event: the unload ended it")
        }
    }

    /// True when the stream ends within `limit`, whatever it delivers first.
    private static func ends(_ stream: AsyncStream<EngineEvent>, within limit: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { for await _ in stream {}; return true }
            group.addTask { try? await Task.sleep(for: limit); return false }
            let ended = await group.next() ?? false
            group.cancelAll()
            return ended
        }
    }

    /// The stream's first event, or nil if it ended or `limit` passed first.
    private static func firstEvent(of stream: AsyncStream<EngineEvent>, within limit: Duration) async -> EngineEvent? {
        await withTaskGroup(of: EngineEvent?.self) { group in
            group.addTask { await stream.first { _ in true } }
            group.addTask { try? await Task.sleep(for: limit); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    @MainActor private final class Asked { var waits: [Duration] = [] }

    @Test("without the flush the quit's fallback waits until the network process has written the cookie")
    func fallbackWaits() async throws {
        try await withRig(flushes: false) { rig in
            try await rig.engine.unload(rig.session, depth: .releasePages)
            // The window the flush closes, and what a quit here would have lost before the fix. It
            // is WebKit's behavior, not Offstage's: a WebKit that writes at once is no failure.
            withKnownIssue("WebKit 22626 writes a cookie change about 2 s after it", isIntermittent: true) {
                #expect(!Self.isOnDisk(rig.cookie, profile: rig.profile), "on disk right after an unload without the flush")
            }

            // The wait asked for is bounded; the time it took is not, as other suites in this
            // process can hold the main actor (one 6 s test made a 2.5 s wait last 8 s).
            let asked = Asked()
            let sleep = rig.engine.fallbackSleep
            rig.engine.fallbackSleep = { wait in
                asked.waits.append(wait)
                await sleep(wait)
            }
            let flush = await rig.engine.flushPersistentState(timeout: .milliseconds(2500))
            #expect(flush.method == .waited)
            #expect(flush.stores == 1)
            #expect(asked.waits.count == 1, "\(asked.waits)")
            let wait = try #require(asked.waits.first)
            #expect(wait > .milliseconds(1500), "asked for \(wait)")
            #expect(wait <= .milliseconds(2500), "asked for \(wait)")
            #expect(flush.elapsed >= wait, "\(flush)")
            #expect(await Self.becomesOnDisk(rig.cookie, profile: rig.profile), "the network process had not written it when the wait ended: \(flush)")
        }
    }

    @Test("flushPersistentState writes a persistent store with a page still open, and has nothing to do for ephemeral ones")
    func flushForQuit() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        let ephemeral = WebKitEngine()
        _ = try await ephemeral.createSession(SessionOptions(storage: .ephemeral))
        let nothing = await ephemeral.flushPersistentState(timeout: .seconds(2))
        #expect(nothing.method == .nothingToWrite)
        #expect(nothing.stores == 0)
        #expect(nothing.upToDate == 0)

        try await withUnwrittenRig { rig in
            _ = try await rig.engine.createSession(SessionOptions(storage: .ephemeral))
            // The flush's time less the main actor's lag over it (`MainActorLag`): WebKit's completion is a main-actor job,
            // and under other worktrees' load a flush took 1.12 s (ofs-w0s).
            let lag = MainActorLag()
            let flush = await rig.engine.flushPersistentState(timeout: .seconds(2))
            let held = lag.stop().total
            #expect(flush.method == .flushed, "\(flush)")
            #expect(flush.stores == 1)
            #expect(flush.failures.isEmpty, "\(flush)")
            #expect(flush.elapsed - held < .milliseconds(500), "\(flush), main-actor lag \(held)")
            #expect(await Self.becomesOnDisk(rig.cookie, profile: rig.profile), "\(Self.notOnDisk(rig.profile)) after the flush: \(flush)")
        }
    }

    /// What a block on the main queue saw: the flush, and whether a second block queued before it
    /// ran in the meantime.
    private struct InsideMainQueueBlock: Sendable {
        let flush: PersistentStateFlush
        let mainQueueDrained: Bool
    }

    @MainActor private final class Ran: Sendable { var ran = false }

    @Test("flushPersistentStateNow, started inside a main-queue block where no main-actor task can run, writes the store before it returns (ofs-285.11)")
    func flushNowInsideMainQueueBlock() async throws {
        try #require(SPIRegistry.isUsable(.cookieFlush))
        try await withUnwrittenRig { rig in
            let engine = rig.engine
            let seen = await withCheckedContinuation { (continuation: CheckedContinuation<InsideMainQueueBlock, Never>) in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let probe = Ran()
                        DispatchQueue.main.async { MainActor.assumeIsolated { probe.ran = true } }
                        let flush = engine.flushPersistentStateNow(timeout: .seconds(2))
                        continuation.resume(returning: InsideMainQueueBlock(flush: flush, mainQueueDrained: probe.ran))
                    }
                }
            }
            #expect(!seen.mainQueueDrained, "the main queue drained during the flush, so this run did not test the case without it")
            #expect(seen.flush.method == .flushed, "\(seen.flush)")
            #expect(seen.flush.stores == 1)
            #expect(seen.flush.failures.isEmpty, "\(seen.flush)")
            #expect(seen.flush.elapsed < .milliseconds(500), "\(seen.flush)")
            let onDisk = await Self.becomesOnDisk(rig.cookie, profile: rig.profile)
            #expect(onDisk, "\(Self.notOnDisk(rig.profile)) after the flush: \(seen.flush)")

            // Confirmed, so a second quit finds nothing left once the page is gone.
            try await rig.engine.unload(rig.session, depth: .releasePages)
            #expect(rig.engine.flushPersistentStateNow(timeout: .seconds(2)).method == .nothingToWrite)
        }
    }

    @Test("flushPersistentStateNow without the flush waits for the network process's write, bounded by its timeout")
    func flushNowFallback() async throws {
        try await withRig(flushes: false) { rig in
            let started = ContinuousClock.now
            let flush = rig.engine.flushPersistentStateNow(timeout: .milliseconds(300))
            let elapsed = ContinuousClock.now - started
            #expect(flush.method == .waited, "\(flush)")
            #expect(flush.stores == 1)
            #expect(elapsed >= .milliseconds(300), "a page is open, so the whole capped wait is due: \(elapsed)")
            #expect(elapsed < .milliseconds(1500), "\(elapsed)")
        }
        let ephemeral = WebKitEngine()
        _ = try await ephemeral.createSession(SessionOptions(storage: .ephemeral))
        #expect(ephemeral.flushPersistentStateNow(timeout: .seconds(2)) == PersistentStateFlush(method: .nothingToWrite, stores: 0, elapsed: .zero))
    }
}
