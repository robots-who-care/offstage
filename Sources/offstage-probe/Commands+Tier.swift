import Foundation
import OffstageEngine
import WebKit

/// The idle-unload tiers of docs/roadmap.md M8, as spike 7 exercises them:
/// tier 1 the hidden page under `.suspend` until its process is suspended; tier 2 the views
/// released and the store kept; tier 3 the store object released too. A probe restart (quit,
/// then serve again on the same store) stands in for an app quit.
extension Probe {
    /// `wait-suspended` (alias `tier1`) `[--timeout S]`: waits, without touching the page,
    /// until its process reads suspended.
    func waitSuspended(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        guard session.placement == .windowless || session.placement == .offscreen else {
            throw ProbeError.refused("tier 1 is a hidden page under .suspend; this page is \(session.placement.rawValue)")
        }
        let webView = try session.webView
        let seconds = await PageProcess.waitUntilSuspended(webView, timeout: try arguments.seconds("timeout", default: 30))
        return ["suspended": seconds != nil, "seconds": seconds as Any, "process": PageProcess.describe(webView)]
    }

    /// `tier2 [--kill] [--flush] [--no-restore]`: closes the tab and opens a new one at the same
    /// URL in the same session (same store object). `--kill` uses the engine's hard unload, which
    /// also ends the page's process and the network process. `--flush` first writes the store's
    /// cookies to disk through the guarded SPI (ofs-1t4.22). `--no-restore` leaves the session
    /// with no tab, as the product's close does, so no network process starts again; only
    /// `cookies`, `session-close` and `quit` work on the session after it.
    func tier2(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let request = try UnloadRequest(arguments)
        let depth = try unloadDepth(request, for: session)
        let url = try session.webView.url
        let flushMs = try await flushIfAsked(request, in: session)
        let unloadStarted = ContinuousClock.now
        try await session.releasePages(depth: depth)
        let unloadMs = unloadStarted.duration(to: .now).milliseconds
        let afterUnload = PageProcess.counts()
        guard request.restoresPage else {
            return ["depth": "\(depth)", "flushMs": flushMs as Any, "unloadMs": unloadMs, "processesAfterUnload": afterUnload,
                    "restored": false, "session": describe(session)]
        }
        let restoreStarted = ContinuousClock.now
        try await session.openTab()
        try await restore(url, in: session)
        return ["depth": "\(depth)", "flushMs": flushMs as Any, "unloadMs": unloadMs, "processesAfterUnload": afterUnload,
                "restoreMs": restoreStarted.duration(to: .now).milliseconds, "session": describe(session)]
    }

    /// `tier3 [--kill] [--flush] [--carry-cookies]`: as tier 2, then drops the store object and
    /// reopens the store by identifier. `--carry-cookies` exports the cookies first and imports
    /// them into the new session (session cookies included), as the product's tier-2 export would.
    func tier3(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let request = try UnloadRequest(arguments)
        let depth = try unloadDepth(request, for: session)
        let url = try session.webView.url
        let cookies = request.carriesCookies ? try await session.engine.exportState(of: session.sessionID).cookies : []
        let flushMs = try await flushIfAsked(request, in: session)
        let started = ContinuousClock.now
        var reply = try await session.releaseStore(depth: depth, carrying: cookies)
        try await restore(url, in: session)
        reply["depth"] = "\(depth)"
        reply["flushMs"] = flushMs as Any
        reply["totalMs"] = started.duration(to: .now).milliseconds
        reply["storeSharedWith"] = sharers(of: session)
        reply["session"] = describe(session)
        return reply
    }

    /// `flush-cookies [--timeout S]`: asks the session store's network process to write its
    /// cookies to disk (`persistence.cookie-flush`, guarded SPI) and reports how long it took.
    func flushCookies(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let flushMs = try await session.flushCookies(timeout: try arguments.seconds("timeout", default: 5, maximum: 60))
        return ["flushMs": flushMs, "store": session.store.description, "processes": PageProcess.counts()]
    }

    // MARK: Helpers

    private func unloadDepth(_ request: UnloadRequest, for session: ProbeSession) throws(ProbeError) -> UnloadDepth {
        guard request.kills else { return .releasePages }
        try refuseHardUnload(besides: session)
        return .terminateProcesses
    }

    private func flushIfAsked(_ request: UnloadRequest, in session: ProbeSession) async throws -> Double? {
        guard request.flushesCookies else { return nil }
        return try await session.flushCookies(timeout: request.flushTimeout)
    }

    private func restore(_ url: URL?, in session: ProbeSession) async throws {
        guard let url else { return }
        _ = try await session.engine.navigate(session.tabID, to: .url(url), timeout: .seconds(60))
        session.afterMainFrameLoad()
    }
}

/// What `tier2` and `tier3` were asked to do around the unload.
struct UnloadRequest: Equatable {
    /// `--kill`: the engine's hard unload (page and network process ended).
    var kills: Bool
    /// `--flush`: write the store's cookies to disk before the unload starts.
    var flushesCookies: Bool
    /// `--flush-timeout S` (default 5): how long the flush may take before the command fails.
    var flushTimeout: Duration
    /// `--carry-cookies` (tier 3): export the cookies before the release, import them after.
    var carriesCookies: Bool
    /// False with `--no-restore` (tier 2): no new tab after the unload.
    var restoresPage: Bool

    init(_ arguments: ProbeArguments) throws(ProbeError) {
        kills = arguments.flag("kill")
        flushesCookies = arguments.flag("flush")
        flushTimeout = try arguments.seconds("flush-timeout", default: 5, maximum: 60)
        carriesCookies = arguments.flag("carry-cookies")
        restoresPage = !arguments.flag("no-restore")
    }
}
