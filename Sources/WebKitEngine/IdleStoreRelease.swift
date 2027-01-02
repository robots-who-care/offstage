import Foundation
import OffstageEngine
import os
import SPIGuard
import WebKit

// Idle tier 3 (ofs-3jg.10; docs/architecture.md, "Idle tier 3, Unload Now and the relaunch restore").
//
// - The session's pages go first as at tier 2 (`releaseViewsWhenIdle`: the same rules decide what may go, the views'
//   processes end, the cookies are written). A tab that must stay loaded keeps the whole store: releasing the store would
//   take the page's logins from under it.
// - The cookies are written once more (nothing to do when the release just wrote them; without the guarded flush, the
//   release waits for the network process's own write instead), then, with nothing awaited between
//   the caller's last idle check and the release, the engine forgets the session and lets go of its store object
//   (`forgetSessionAndStore`). No cookie is exported or imported: the next store object reads what the store keeps on disk,
//   so persistent cookies and site storage come back and session-only cookies do not, as after a browser restart.
// - A store object another session of the engine uses stays open for it (a profile's sessions share one live jar), and a
//   store object let go is held weakly until WebKit frees it, so a restore in the meantime gets the same object back and the
//   engine never runs two objects for one store (ofs-3jg.18's cookie loss needed an old object's release while a new one
//   ran, with a cookie import).
// - With no session of any engine loaded (no page, no released tabs waiting) and no other live session on the same store
//   object, the shared network process is ended through the guarded private call, as a hard unload ends it; it writes the
//   jar as it ends. Without the call, the network process
//   ends on its own once the last store object of the process is gone (measured for non-persistent stores in
//   harness/bench.md, "Floor after close"; `IdleTierThreeTests` checks the persistent case).

extension WebKitEngine: SessionStoreReleasing {
    public func releaseStoreWhenIdle(_ session: SessionID,
                                     stillIdle: @escaping @Sendable () -> Bool) async throws(EngineError) -> StoreRelease? {
        let target = try self.session(session)
        let started = ContinuousClock.now
        if target.isRevealed { throw .invalidRequest(WebKitSession.revealedRefusal) }
        var released: [ReleasedTab] = []
        var kept: [KeptTab] = []
        if !target.tabs.isEmpty {
            guard let pass = try await releaseViewsWhenIdle(session, stillIdle: stillIdle) else { return nil }
            released = pass.released
            kept = pass.kept
        } else if !stillIdle() {
            return nil
        }
        let elapsed = { WebKitSession.milliseconds(since: started) }
        if !kept.isEmpty {
            let release = StoreRelease(
                released: released, kept: kept, storeReleased: false, elapsedMilliseconds: elapsed(),
                problem: "\(kept.count == 1 ? "a tab" : "\(kept.count) tabs") had to stay loaded, so the session's store stays with them")
            lastStoreRelease = release
            return release
        }
        // The release wrote the cookies as its pages went; this covers a session whose pages tier 2 released earlier.
        target.cookieChanges?.cancelPending()
        let flushProblem: String?
        var waited: Duration = .zero
        if isCookieFlushUsable() {
            flushProblem = await flushCookies(of: target, timeout: CookieWriteWindow.unloadFlushTimeout)
        } else {
            flushProblem = nil
            waited = await waitForOwnCookieWrite(of: target)
        }
        // A call may have begun while the cookies were written. From here to the release nothing is awaited.
        guard stillIdle(), sessions[session] === target, target.tabs.isEmpty, !target.isRevealed else {
            let release = StoreRelease(
                released: released, kept: [], storeReleased: false, elapsedMilliseconds: elapsed(),
                problem: "the session stopped being idle (a call began or the person acted) before its store was released, so its "
                    + "store stays and its pages open again on it")
            lastStoreRelease = release
            return release
        }
        target.holdsReleasedTabs = false
        target.finishEventStreams()
        let store = target.dataStore
        let shared = forgetSessionAndStore(target)
        let network: NetworkProcessOutcome
        if Self.networkProcessInUse || shared {
            network = .keptForOtherSessions
            // A non-persistent store's data goes now, as at a session's end: the network process keeps running for the others.
            if !store.isPersistent, !shared { await Self.removeAllData(of: store) }
        } else if (try? SPIConfiguration.terminateNetworkProcess(of: store, features: spiFeatures)) != nil {
            network = .ended
        } else {
            network = .leftToWebKit
        }
        let release = StoreRelease(released: released, kept: [], storeReleased: true, storeShared: shared, networkProcess: network,
                                   elapsedMilliseconds: elapsed())
        lastStoreRelease = release
        IdleReleaseLog.logger.notice("""
            idle tier 3 of session \(session.rawValue, privacy: .public): store released\
            \(shared ? " (another session keeps the store object open)" : "", privacy: .public), \
            \(released.count, privacy: .public) tab(s) released now, network process \(network.rawValue, privacy: .public), \
            in \(Int(release.elapsedMilliseconds), privacy: .public) ms\(flushProblem.map { "; cookie flush: \($0)" } ?? "", privacy: .public)\
            \(waited > .zero ? "; waited \(Int(waited / .milliseconds(1))) ms for the network process to write the cookies" : "", privacy: .public)
            """)
        return release
    }

    /// Without the guarded flush nothing makes the network process write a persistent store's cookies, and a change it holds
    /// unwritten is lost when the store object goes. Once the session is forgotten the quit's own wait
    /// (`flushPersistentState`) no longer covers its store, so the release waits here, as that fallback does, until the
    /// network process has written the newest change on its own (`CookieWriteWindow.remainingWait`, at most `longestWait`).
    /// After hours idle nothing is that recent and it waits nothing; right after the pages went it waits about `writeDelay`.
    /// Returns the wait asked for.
    private func waitForOwnCookieWrite(of session: WebKitSession) async -> Duration {
        guard session.isPersistent, session.hasUnflushedCookieActivity else { return .zero }
        let wait = CookieWriteWindow.remainingWait(lastActivity: session.lastCookieActivity.map { [$0] } ?? [], now: .now,
                                                   cap: CookieWriteWindow.longestWait)
        if wait > .zero { await fallbackSleep(wait) }
        return wait
    }
}
