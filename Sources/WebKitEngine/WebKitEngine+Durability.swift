import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// Getting persistent cookies onto disk before they can be lost (bug ofs-1t4.22). The measured
/// window and the timeouts are in `CookieWriteWindow`.
extension WebKitEngine {
    /// Flushes, or waits for, only the persistent stores that may hold unwritten changes
    /// (`WebKitSession.hasUnflushedCookieActivity`). A store an unload already flushed, with
    /// nothing changing since, is left alone: its jar is already on disk. (After a hard unload no
    /// network process runs, and a flush asked then is answered at once and starts none:
    /// `CookieChangeFlushTests.flushWithNoNetworkProcess`.)
    public func flushPersistentState(timeout: Duration) async -> PersistentStateFlush {
        let clock = ContinuousClock()
        let started = clock.now
        let persistent = persistentStoreSessions()
        cancelPendingChangeFlushes(of: persistent)
        let stores = persistent.filter(\.hasUnflushedCookieActivity)
        let upToDate = persistent.count - stores.count
        guard !stores.isEmpty else {
            return PersistentStateFlush(method: .nothingToWrite, stores: 0, upToDate: upToDate, elapsed: .zero)
        }

        guard isCookieFlushUsable() else {
            // The public fallback: no call makes the network process write, so wait until it has
            // written the newest change on its own, or the cap runs out.
            let wait = CookieWriteWindow.remainingWait(
                lastActivity: stores.compactMap(\.lastCookieActivity), now: clock.now,
                cap: min(timeout, CookieWriteWindow.longestWait))
            if wait > .zero { await fallbackSleep(wait) }
            return PersistentStateFlush(method: .waited, stores: stores.count, upToDate: upToDate, elapsed: clock.now - started)
        }

        if runningNetworkProcesses()?.isEmpty == true {
            return PersistentStateFlush(method: .noNetworkProcess, stores: stores.count, upToDate: upToDate,
                                        elapsed: clock.now - started, unwritten: stores.count)
        }

        // Every store at once, so one that never answers costs `timeout` and not more.
        let flushes = stores.map { session in Task { await flushCookies(of: session, timeout: timeout) } }
        var failures: [String] = []
        for flush in flushes {
            if let failure = await flush.value { failures.append(failure) }
        }
        return PersistentStateFlush(
            method: .flushed, stores: stores.count, upToDate: upToDate, elapsed: clock.now - started, failures: failures)
    }

    /// The same flush, finished (or timed out) before it returns, for a quit that AppKit wants
    /// answered at once: a logout, restart or shutdown (ofs-285.11).
    ///
    /// No Swift task and no main-queue hop is involved, because the caller may be running inside a
    /// main-queue block, where neither could run until it returned (ofs-gck). WebKit calls each
    /// completion on the main thread from the run loop, not the main queue, and `MainRunLoopWait`
    /// runs the run loop in every case (`MainRunLoopWaitTests`; `CookieDurabilityTests` runs this
    /// flush from inside a main-queue block). A store that has not confirmed within `timeout` is reported as a
    /// failure; a confirmation that comes later is still recorded. Without the guarded flush it waits
    /// for the network process's own write, as `flushPersistentState(timeout:)` does.
    ///
    /// At a logout loginwindow has usually killed the network process already (ofs-9q7). WebKit would
    /// answer a flush at once, start no network process and write nothing, so with no network
    /// process running the flush is not asked and the result says `no-network-process` (ofs-e1k,
    /// `CookieChangeFlushTests.flushWithNoNetworkProcess`): what reached disk is what the change
    /// flush (`CookieChangeFlush`) wrote before the kill. A kill during the flush itself (about a
    /// millisecond) is not told apart.
    public func flushPersistentStateNow(timeout: Duration) -> PersistentStateFlush {
        let clock = ContinuousClock()
        let started = clock.now
        let persistent = persistentStoreSessions()
        cancelPendingChangeFlushes(of: persistent)
        let stores = persistent.filter(\.hasUnflushedCookieActivity)
        let upToDate = persistent.count - stores.count
        guard !stores.isEmpty else {
            return PersistentStateFlush(method: .nothingToWrite, stores: 0, upToDate: upToDate, elapsed: .zero)
        }

        guard isCookieFlushUsable() else {
            let wait = CookieWriteWindow.remainingWait(
                lastActivity: stores.compactMap(\.lastCookieActivity), now: clock.now,
                cap: min(timeout, CookieWriteWindow.longestWait))
            if wait > .zero { MainRunLoopWait.run(until: clock.now + wait) { false } }
            return PersistentStateFlush(method: .waited, stores: stores.count, upToDate: upToDate, elapsed: clock.now - started)
        }

        if runningNetworkProcesses()?.isEmpty == true {
            return PersistentStateFlush(method: .noNetworkProcess, stores: stores.count, upToDate: upToDate,
                                        elapsed: clock.now - started, unwritten: stores.count)
        }

        // Every store at once, as the async flush does, so one that never answers costs `timeout`.
        let pending = PendingFlushes()
        var failures: [String] = []
        for session in stores {
            let id = session.id
            let askedAt = clock.now
            pending.sessions.insert(id)
            do {
                try SPIConfiguration.startCookieFlush(of: session.dataStore, features: session.spiFeatures) { [weak session] in
                    let confirm: @MainActor @Sendable () -> Void = {
                        session?.noteCookieFlush(askedAt: askedAt)
                        pending.sessions.remove(id)
                    }
                    // WebKit answers on the main thread; anything else goes through the run loop,
                    // which the wait below runs, and never through the main queue.
                    if Thread.isMainThread { MainActor.assumeIsolated(confirm) } else { MainRunLoopWait.perform(confirm) }
                }
            } catch {
                pending.sessions.remove(id)
                failures.append("\(Self.storeName(of: session)): \(error)")
            }
        }
        MainRunLoopWait.run(until: started + timeout) { pending.sessions.isEmpty }
        let timedOut = SPIError.timedOut(operation: "cookie flush", seconds: Double(timeout / .milliseconds(1)) / 1000)
        failures += stores.filter { pending.sessions.contains($0.id) }.map { "\(Self.storeName(of: $0)): \(timedOut)" }
        return PersistentStateFlush(
            method: .flushed, stores: stores.count, upToDate: upToDate, elapsed: clock.now - started, failures: failures)
    }

    /// The sessions whose store `flushPersistentStateNow` still waits for.
    @MainActor private final class PendingFlushes {
        var sessions: Set<SessionID> = []
    }

    /// How a store is named in a failure line, as the async flush names it: by the session that uses it, never by the
    /// store's identifier, which stands for a profile and goes to the quit's log line (ofs-5mq.2).
    private static func storeName(of session: WebKitSession) -> String {
        "the store of session \(session.id.rawValue)"
    }

    /// Asks the session's network process to write its cookie jar now, if the store is persistent,
    /// something may have changed it since its last confirmed flush, and the guarded flush is
    /// available. Returns why it did not confirm, or nil when it did or had nothing to do.
    func flushCookies(of session: WebKitSession, timeout: Duration) async -> String? {
        guard session.isPersistent, session.hasUnflushedCookieActivity, isCookieFlushUsable() else { return nil }
        let askedAt = ContinuousClock.now
        do {
            try await SPIConfiguration.flushCookiesToDisk(of: session.dataStore, timeout: timeout, features: session.spiFeatures)
            session.noteCookieFlush(askedAt: askedAt)
            return nil
        } catch {
            return "\(Self.storeName(of: session)): \(error)"
        }
    }

    /// The network processes WebKit runs for this app that have not ended, or nil when they cannot be
    /// listed (`process.info` unavailable: the flush is then asked as before). Every store of the
    /// process shares one, and one that has ended held whatever its stores had not written, so with
    /// none running a flush has nothing to write (ofs-e1k). A store that never needed one (nothing
    /// changed it) is not asked at all, so an empty list here means the process ended.
    /// A listed process with no pid yet (one still launching) or an impossible one counts as unknown, so
    /// the flush is asked as before rather than skipped.
    private func runningNetworkProcesses() -> [pid_t]? {
        guard let pids = listNetworkProcesses(), !pids.contains(where: { $0 <= 0 || $0 == getpid() }) else { return nil }
        return pids.filter { !CookieChangeFlush.hasEnded($0) }
    }

    /// Drops the change flushes waiting to be asked for (ofs-9q7): the quit's own flush, asked for now, covers every change
    /// before it, and a change flush timer firing during the quit's wait would only add a second flush. One already out is
    /// left to finish; it delays nothing, as the quit waits only for its own.
    private func cancelPendingChangeFlushes(of sessions: [WebKitSession]) {
        for session in sessions { session.cookieChanges?.cancelPending() }
    }

    /// Every session on a persistent store. Two sessions on one profile are both flushed: a flush
    /// costs about a millisecond, and nothing here relies on WebKit sharing their jar.
    private func persistentStoreSessions() -> [WebKitSession] {
        sessions.values.filter(\.isPersistent).sorted { $0.id.rawValue < $1.id.rawValue }
    }
}
