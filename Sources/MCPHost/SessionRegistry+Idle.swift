import Foundation
import OffstageEngine
import RelayWire

// The idle tiers (ofs-3jg.4, ofs-3jg.5; docs/architecture.md, "Idle timer and tier 1"): the registry acts on what the idle
// clock reaches. Tier 1 returns the session's live pages to hidden hosting; tiers 2 and 3 are named hooks that only log until
// their tasks (ofs-3jg.8 releases the views, ofs-3jg.10 the store).

extension SessionRegistry {
    /// Starts the idle clock, if the registry has one: from now on each session that reaches a tier gets its action. Only the
    /// app's own launch calls it, so a report run changes nothing.
    public nonisolated func startIdleClock() {
        guard let idle else { return }
        let ledger = ledger
        idle.start(isKnown: { ledger.record(for: $0) != nil }) { [weak self] claudeSessionID, tier, idleFor, stillIdle in
            await self?.idleTierReached(tier, claudeSessionID: claudeSessionID, idleFor: idleFor, stillIdle: stillIdle)
        }
    }

    /// The session reached `tier` after `idleFor` with nothing happening. Returns tier 1's pass, nil when tier 1 was skipped
    /// because the session stopped being idle (`stillIdle`) before its switch ran.
    func idleTierReached(_ tier: IdleTier, claudeSessionID: String, idleFor: Duration,
                         stillIdle: @escaping @Sendable () -> Bool) async -> IdleTierOnePass? {
        switch tier {
        case .one: return await idleTierOne(claudeSessionID: claudeSessionID, idleFor: idleFor, stillIdle: stillIdle)
        case .two: idleTierTwo(claudeSessionID: claudeSessionID, idleFor: idleFor)
        case .three: idleTierThree(claudeSessionID: claudeSessionID, idleFor: idleFor)
        }
        return nil
    }

    /// Tier 1 (ofs-3jg.5): every page of the session that is live (it went live on demand, a reveal left it live, the dev hook
    /// made it live) or whose view was live goes back to hidden through the session-level switch, so its process suspends; a
    /// page already hidden in a view that was never live is left alone. A page the switch cannot move safely stays as the
    /// switch decides, with the reason in its report. The engine keeps each report that changed something among the session's
    /// automatic switches, logs it and tells the next reply of each page it loaded again; the pass (when, how long idle, the
    /// reports, or why the switch did not run) goes to the idle clock for `status`. The next action on the session wakes a
    /// suspended page.
    ///
    /// A call can begin while the tier makes its way here and on to the engine, so `stillIdle` is asked here and again by the
    /// engine once its switch's turn comes, before any page is touched; when it says no, nothing moves, no pass is kept (nil)
    /// and the log says the tier was skipped. The call that began starts a new idle period, whose tier 1 comes in its turn.
    func idleTierOne(claudeSessionID: String, idleFor: Duration, stillIdle: @escaping @Sendable () -> Bool) async -> IdleTierOnePass? {
        let at = ledger.now()
        guard let record = ledger.record(for: claudeSessionID), let session = record.engineSessionID, !record.tabs.isEmpty else {
            return IdleTierOnePass(at: at, idleFor: idleFor, reports: [])
        }
        let seconds = Int(IdleTimeouts.seconds(idleFor).rounded())
        let skipped = "idle: tier 1 after \(seconds) s skipped for browser \(session.rawValue): the session stopped being idle "
            + "(a call began or the person acted) before the switch ran, so its pages stay as they are"
        guard stillIdle() else {
            idle?.log(skipped)
            return nil
        }
        do {
            let reports: [HostingSwitchReport]
            if let idleHosting = engine as? any SessionIdleHosting {
                guard let switched = try await idleHosting.returnToHiddenWhenIdle(session, idleFor: idleFor, stillIdle: stillIdle) else {
                    idle?.log(skipped)
                    return nil
                }
                reports = switched
            } else if let hosting = engine as? any SessionHostingControl {
                reports = try await hosting.switchHosting(.hidden, ofSession: session, liveTab: nil)
            } else {
                return IdleTierOnePass(at: at, idleFor: idleFor, reports: [])
            }
            if !reports.isEmpty { idle?.log(Self.tierOneLine(reports, browser: session, seconds: seconds)) }
            return IdleTierOnePass(at: at, idleFor: idleFor, reports: reports)
        } catch {
            idle?.log("idle: tier 1 after \(seconds) s left browser \(session.rawValue)'s pages as they were: \(error.description)")
            return IdleTierOnePass(at: at, idleFor: idleFor, reports: [], problem: error.description)
        }
    }

    /// The log's line for a tier 1 that moved or checked pages: counts, and each page that will not suspend with why. Tab ids
    /// only, never a Claude session, site or title.
    static func tierOneLine(_ reports: [HostingSwitchReport], browser: SessionID, seconds: Int) -> String {
        let suspending = reports.filter(\.willSuspend).count
        var line = "idle: tier 1 after \(seconds) s: browser \(browser.rawValue), \(reports.count) page(s) back to hidden, "
            + "\(suspending) will suspend"
        for report in reports where !report.willSuspend {
            line += "; tab \(report.tab.rawValue) \(report.method.rawValue), will not suspend"
                + (report.reason.map { ": \($0)" } ?? "")
        }
        return line
    }

    /// Tier 2 (ofs-3jg.8 builds it: record the tabs, release the views, keep the store). Only logs for now.
    func idleTierTwo(claudeSessionID: String, idleFor: Duration) {
        idle?.log("idle: tier 2 after \(Int(IdleTimeouts.seconds(idleFor).rounded())) s: \(browserWords(of: claudeSessionID)); "
            + "releasing the views is not built yet, so nothing changed")
    }

    /// Tier 3 (ofs-3jg.10 builds it: release the store after a cookie flush). Only logs for now.
    func idleTierThree(claudeSessionID: String, idleFor: Duration) {
        idle?.log("idle: tier 3 after \(Int(IdleTimeouts.seconds(idleFor).rounded())) s: \(browserWords(of: claudeSessionID)); "
            + "releasing the store is not built yet, so nothing changed")
    }

    private nonisolated func browserWords(of claudeSessionID: String) -> String {
        ledger.record(for: claudeSessionID)?.engineSessionID.map { "browser \($0.rawValue)" } ?? "a session with no browser"
    }

    // MARK: Status and the dev hook

    /// The session's idle state for `status --json`; nil without an idle clock.
    nonisolated func idleStatus(ofClaudeSession claudeSessionID: String) -> SessionIdleStatus? {
        idle?.status(of: claudeSessionID)
    }

    /// The dev hook behind `offstage-mcp --dev-idle` (ofs-3jg.4): sets the session's own idle timeouts (a new idle period
    /// begins now unless something holds its clock), puts the product's back, or only reads the state; returns the session's
    /// idle state. Kept in memory only, and gone with the session.
    public func applyIdleRequest(_ request: IdleDevRequest, ofClaudeSession claudeSessionID: String) throws(SessionRegistryError) -> SessionIdleStatus {
        guard ledger.record(for: claudeSessionID) != nil else { throw .unknownSession(claudeSessionID) }
        guard let idle else { throw .engine(.invalidRequest("this app runs no idle clock")) }
        switch request {
        case .set(let timeouts): idle.setTimeouts(timeouts, for: claudeSessionID)
        case .standard: idle.setTimeouts(nil, for: claudeSessionID)
        case .status: break
        }
        return idle.status(of: claudeSessionID)
    }
}
