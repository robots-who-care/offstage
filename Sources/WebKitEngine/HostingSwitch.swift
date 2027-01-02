import Foundation
import OffstageEngine
import os
import SPIGuard
import WebKit

// The hosting switch (ofs-3jg.3; docs/architecture.md, "Hosting switch"): a tab moves between hidden and live hosting at
// run time.
//
// - Hidden to live moves the same web view into the live host window (`TabHost`), then measures that the page reports
//   itself visible and paints animation frames at 55 fps or more. In place is enough there (the idle-transition spike: a
//   re-attached view applied occlusion detection within 0.1 s). A page that reads below that bar stays live in place, with
//   the probe's reading in the report: a switch to live never replaces the view, since the restore loads the page again,
//   its load handlers run again and what it held in memory is lost (ofs-fyc). It used to be replaced by a view made for
//   live hosting; that never made a page render (the replacement read below the bar too, 20 of 20 times in the app while
//   the Mac's display was idle, every page there at about 30 fps), and it reloaded every page it touched.
// - Live to hidden replaces the web view: a view that has been live never reaches `suspended` again (0 of 23 in the
//   spike), and a fresh hidden view on the same store does (5 of 5, p50 7.9 s). The new view comes from
//   `WebViewFactory.makeReplacementWebView` (the same store and configuration), the tab keeps its id and delegates, its
//   history comes back through `interactionState` (the current page loads again) and its scroll position after that load.
// - A replacement is refused when it could re-send a form, lose a held dialog or an open file chooser, cut a navigation
//   short, break a popup's link to its opener, or drop what was typed into the page; the view then goes hidden in place,
//   which stops rendering and throttles timers but never suspends, and the report says why. The checks that read the
//   page await it, and the page's own timers run meanwhile, so every check that can be made without awaiting runs again
//   right before the swap, with nothing awaited in between, together with a check that the page did not navigate or
//   change its history since the checks began.
// - A live page's popups are live with it (they share its process and its opener link); they go back to hidden with it,
//   in place, since a popup and a page with popups are never replaced.
// - Every live view of a session is in the session's one host window (`SessionWindow`, ofs-ml8.2). Changing the session's
//   live tab never navigates the tab that stops being live: it and its popups leave the window in place (they are not
//   suspended), and the replacement that lets them suspend waits for an explicit switch to hidden (or tier 1, ofs-3jg.5),
//   which replaces a hidden page whose view was live as it replaces a live one. A page entering the window keeps its scroll
//   position: it is read before the attach and held after it, as after a replacement (spike 10 lost it on the first attach
//   after a load).
// - Nothing switches while a call into the page runs; such a switch is refused with a clear message (a hidden page whose
//   view was live, which a switch to hidden only tries to replace, keeps its view instead, with the reason). Calls that
//   arrive during a switch wait for it.

/// A point in a replacement where a test can act (`HostingSwitchState.replacementProbe`).
enum ReplacementStage: Equatable {
    /// The awaited checks have passed and the scroll position was read; the last synchronous check and the swap follow.
    case checked
    /// The new view is in place and its restore load was asked for; the switch follows that load next.
    case restoring
}

/// One session's switch bookkeeping: switches run one at a time, and page calls on a tab being moved wait for the move.
@MainActor
final class HostingSwitchState {
    private var isRunning = false
    private var queued: [CheckedContinuation<Void, Never>] = []
    private var moving: Set<TabID> = []
    private var settledWaiters: [CheckedContinuation<Void, Never>] = []
    /// For tests only (nil in the product): awaited at each `ReplacementStage`, so a test can raise a dialog, start a
    /// navigation or close the tab exactly in the gaps a replacement must survive.
    var replacementProbe: (@MainActor (ReplacementStage, WebKitTab) async -> Void)?
    /// For tests only (nil in the product): awaited in a switch to live after the scroll position was read and right before
    /// the view enters the session window, so a test can see what the read left behind.
    var enteringWindowProbe: (@MainActor (WebKitTab) async -> Void)?

    /// Runs `body` after every switch queued before it has ended.
    func serialized<Value>(_ body: () async throws(EngineError) -> Value) async throws(EngineError) -> Value {
        while isRunning { await withCheckedContinuation { queued.append($0) } }
        isRunning = true
        defer {
            isRunning = false
            if !queued.isEmpty { queued.removeFirst().resume() }
        }
        return try await body()
    }

    /// Marks `tabs` as being moved: page calls on them wait (`waitUntilSettled`) until `finishMoving`.
    func startMoving(_ tabs: [TabID]) { moving.formUnion(tabs) }

    func finishMoving(_ tabs: [TabID]) {
        moving.subtract(tabs)
        let waiters = settledWaiters
        settledWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    /// Waits while `tab` is being moved. Returns whether it waited.
    func waitUntilSettled(_ tab: TabID) async -> Bool {
        var waited = false
        while moving.contains(tab) {
            waited = true
            await withCheckedContinuation { settledWaiters.append($0) }
        }
        return waited
    }

    func isMoving(_ tab: TabID) -> Bool { moving.contains(tab) }

    /// How many switches wait for their turn behind the running one: for tests.
    var waitingSwitches: Int { queued.count }
}

/// What the rendering probe saw on a page that just went live: `document.visibilityState` and the animation-frame rate
/// over a short window, measured in the agent's world.
struct RenderingProbe: Equatable {
    var visibility: String
    var frames: Int
    var framesPerSecond: Double

    /// The bar for "live" (the idle-transition spike): visible, and 55 frames a second or more.
    static let minimumFramesPerSecond = 55.0
    var isRendering: Bool { visibility == "visible" && framesPerSecond >= Self.minimumFramesPerSecond }
}

/// What a replacement did, for the switch's report.
struct ViewReplacement {
    var restoreNavigations: Int
    var scroll: CGPoint?
    var scrollRestored: Bool?
    /// What went wrong with the restore load, in Offstage's words; nil when it loaded.
    var problem: String?
}

/// How a replacement ended once its checks passed: replaced, or kept back by what the last check before the swap found.
enum ReplacementOutcome {
    case replaced(ViewReplacement)
    /// Nothing changed: the old view is still the tab's. In Offstage's words.
    case refused(String)
}

/// The page as it was when a switch began checking it: the last check before the swap compares the page with it, so a
/// page that loaded another document, moved in its history or changed its address meanwhile keeps its view (the checks
/// were about the page as it was).
@MainActor
struct ReplacementBaseline {
    private let view: WKWebView
    private let commits: Int
    private let item: WKBackForwardListItem?
    private let url: URL?

    init(_ tab: WebKitTab) {
        view = tab.webView
        commits = tab.mainFrameCommits
        item = tab.webView.backForwardList.currentItem
        url = tab.webView.url
    }

    /// What changed in `tab` since, in Offstage's words; nil when nothing did.
    func change(in tab: WebKitTab) -> String? {
        if tab.webView !== view { return "the tab's view changed" }
        if tab.mainFrameCommits != commits { return "the page loaded another document" }
        if tab.webView.backForwardList.currentItem !== item { return "the page moved in its history" }
        if tab.webView.url != url { return "the page changed its address" }
        return nil
    }
}

enum HostingSwitchLog {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "hosting")
}

extension WebKitSession {
    /// How long the restore load in a replacement view may take to begin, then to finish.
    static let restoreLoadWait = WebKitTab.LoadWait(startWindow: .seconds(5), timeout: .seconds(30))

    // MARK: Switches

    /// Moves `tab` to `mode`. For `.live`, every live tab of the session outside `tab`'s opener group (the page at the root
    /// of its opener chain and the popups opened from it) leaves the session window first, in place and with no navigation
    /// (ofs-ml8.2), so at most one page of the session is live afterward, with its popups; a tab that is live already is
    /// brought to the front of the window. For `.hidden`, the live popups the page opened (and theirs) return to hidden
    /// with it, and a page whose view was live is replaced when that is safe, whether it is live now or went hidden in
    /// place before. Refused (`invalidRequest`) when a call into one of the pages whose hosting it would change is running;
    /// a hidden page whose view was live, which a switch to hidden only tries to replace, is not refused for a running call
    /// but keeps its view, and its report says why (as at session level). Returns one report per tab moved or checked, the
    /// target last.
    ///
    /// While the session is revealed to the person (ofs-ml8.3), a switch that would move a page in or out of their window
    /// is refused (`invalidRequest`): every switch to live, and a switch to hidden that changes a live page. A hidden page
    /// waiting for its replacement may still be replaced: it is not in the window.
    ///
    /// A switch to live never loads a page again (`makeLive`): the page and everything it holds are the same afterward.
    func switchHosting(_ mode: HostingMode, of tab: WebKitTab) async throws(EngineError) -> [HostingSwitchReport] {
        try await hostingSwitches.serialized { () async throws(EngineError) -> [HostingSwitchReport] in
            guard self.tab(tab.id) === tab else { throw .unknownTab(tab.id) }
            let others = switch mode {
            case .live: liveTabs(outsideOpenerGroupOf: tab)
            case .hidden: livePopups(openedFrom: tab)
            }
            let changing = others + (tab.hostingMode != mode ? [tab] : [])
            if isRevealed, mode == .live || !changing.isEmpty { throw .invalidRequest(Self.revealedRefusal) }
            // Page calls wait for every page the switch moves or checks.
            let moving = changing + (Self.awaitsReplacement(tab, to: mode) ? [tab] : [])
            try refuseWhileCallsRun(changing)
            hostingSwitches.startMoving(moving.map(\.id))
            defer {
                hostingSwitches.finishMoving(moving.map(\.id))
                noteHostingState()
            }
            var reports: [HostingSwitchReport] = []
            switch mode {
            case .live:
                // The window stays open while the old live tab leaves and this one enters (ofs-ml8.2).
                try await sessionWindow.keepingOpen { () async throws(EngineError) in
                    for other in others { reports.append(leaveSessionWindow(other)) }
                    reports.append(await makeLive(tab))
                }
            case .hidden:
                for other in others { reports.append(await returnToHidden(other)) }
                reports.append(await returnToHidden(tab))
            }
            for report in reports { Self.log(report) }
            return reports
        }
    }

    /// Whether a switch to `mode` checks `tab` for a replacement without changing its hosting: a hidden page whose view was
    /// live (it left the session window in place, ofs-ml8.2), asked to go hidden. The checks run again on every such
    /// switch, since what refused the last replacement (a running call, popups, unsubmitted input) may have ended.
    private static func awaitsReplacement(_ tab: WebKitTab, to mode: HostingMode) -> Bool {
        mode == .hidden && tab.hostingMode == .hidden && tab.currentViewWasLive
    }

    /// The session-level switch. `.hidden` returns every live tab to hidden, tries to replace every hidden tab whose view
    /// was live (so it can be suspended), and tabs opened later open hidden. `.live` makes `liveTab` (nil: the newest tab)
    /// live, the others leaving the session window in place, and each tab opened later becomes the live one
    /// (`openTabFollowingHosting`). Refused while the session is revealed to the person (ofs-ml8.3), except a switch to live
    /// with no tab to move. Idle tier 1 runs the switch to hidden through `returnToHiddenWhenIdle`.
    func switchSessionHosting(_ mode: HostingMode, liveTab: TabID? = nil) async throws(EngineError) -> [HostingSwitchReport] {
        switch mode {
        case .live:
            guard let target = liveTab.flatMap({ tab($0) }) ?? tabs.last else {
                opensTabsLive = true
                noteHostingState()
                return []
            }
            let reports = try await switchHosting(.live, of: target)
            opensTabsLive = true
            noteHostingState()
            return reports
        case .hidden:
            return try await returnSessionToHidden(trigger: nil, onlyIf: nil) ?? []
        }
    }

    /// The session-level switch to hidden (`switchSessionHosting(.hidden)`). `trigger` names what asked for it in the hosting
    /// log (idle tier 1); nil for the dev hook. `proceed`, asked once the switch's turn comes (after any switch already
    /// running) and before any tab is touched, skips the switch when false, and the answer is nil: idle tier 1's check that
    /// the session is still idle, since a call can begin while the tier makes its way here.
    private func returnSessionToHidden(trigger: String?,
                                       onlyIf proceed: (@Sendable () -> Bool)?) async throws(EngineError) -> [HostingSwitchReport]? {
        try await hostingSwitches.serialized { () async throws(EngineError) -> [HostingSwitchReport]? in
            if let proceed, !proceed() { return nil }
            if isRevealed { throw .invalidRequest(Self.revealedRefusal) }
            // Live tabs, and hidden tabs whose view was live (they left the session window in place, ofs-ml8.2). Only a live
            // tab's running call refuses the switch; a hidden one with a call running keeps its view, and its report says why.
            let moving = tabs.filter { $0.hostingMode == .live || $0.currentViewWasLive }
            try refuseWhileCallsRun(moving.filter { $0.hostingMode == .live })
            opensTabsLive = false
            hostingSwitches.startMoving(moving.map(\.id))
            defer {
                hostingSwitches.finishMoving(moving.map(\.id))
                noteHostingState()
            }
            var reports: [HostingSwitchReport] = []
            for tab in moving { reports.append(await returnToHidden(tab)) }
            for report in reports { Self.logSwitch(report, trigger: trigger) }
            return reports
        }
    }

    // MARK: Idle tier 1 (ofs-3jg.5)

    /// What every switch of idle tier 1 says first, before the switch's own reason.
    static func idleTierOneCause(idleFor: Duration) -> String {
        "idle tier 1: the session had no call and nothing from the person for \(idleSeconds(idleFor)) s, so its pages went back "
            + "to hidden hosting"
    }

    /// `idleFor` in whole seconds, rounded.
    static func idleSeconds(_ idleFor: Duration) -> Int {
        Int((Double(idleFor.components.seconds) + Double(idleFor.components.attoseconds) / 1e18).rounded())
    }

    /// Idle tier 1: the session-level switch to hidden, because the session was idle for `idleFor`. Every live page, and every
    /// hidden page whose view was live (it left the session window in place: a page that went live on demand and came back on
    /// another host, one a reveal left live, the session's previous live tab), is replaced by a hidden view when that is safe,
    /// so its process suspends; otherwise it goes hidden in place, or keeps its view, and its report says why. A page hidden in
    /// a view that was never live is not touched, so a suspended page stays suspended. Later tabs open hidden. Every report
    /// goes back to the caller, its reason starting with the idle cause; each that changed something is kept for `status` as
    /// an automatic switch (an `unchanged` one, a page that still cannot be replaced, would be kept again at every idle period
    /// and push out the other automatic switches), and the hosting log names `idle tier 1`. A replaced page was loaded again,
    /// so the tab's next reply says so and that refs from before are stale (`PageNotice.pageReloaded`, `.idleTierOne`).
    ///
    /// `stillIdle` is asked once the switch's turn comes and before any tab is touched: false skips the switch, and the answer
    /// is nil. Refused like the session-level switch: while the session is revealed, or a live page has a call running.
    func returnToHiddenWhenIdle(idleFor: Duration,
                                stillIdle: @escaping @Sendable () -> Bool) async throws(EngineError) -> [HostingSwitchReport]? {
        guard let reports = try await returnSessionToHidden(trigger: "idle tier 1", onlyIf: stillIdle) else { return nil }
        let cause = Self.idleTierOneCause(idleFor: idleFor)
        let seconds = Self.idleSeconds(idleFor)
        return reports.map { report in
            var kept = report
            kept.reason = cause + (report.reason.map { "; \($0)" } ?? "")
            if report.method != .unchanged { keepAutomaticSwitch(kept) }
            if report.method == .replaced { record(.pageReloaded(tab: report.tab, cause: .idleTierOne(idleSeconds: seconds))) }
            return kept
        }
    }

    /// A new tab, hosted as the session's switch asks: hidden, or, after a session-level switch to live, live, with the
    /// tab that was live (and its popups) leaving the session window first, in place and with no navigation (ofs-ml8.2).
    /// When one of those has a call running it cannot be moved, so the new tab opens hidden instead and the session keeps
    /// its one live page. While the session is revealed to the person (ofs-ml8.3) it opens hidden too: the page they see
    /// stays.
    func openTabFollowingHosting() async throws(EngineError) -> WebKitTab {
        guard opensTabsLive else { return try openTab(hosting: .hidden) }
        return try await hostingSwitches.serialized { () async throws(EngineError) -> WebKitTab in
            guard !isRevealed else {
                HostingSwitchLog.logger.notice("a new tab opens hidden: the session is shown to the person")
                return try openTab(hosting: .hidden)
            }
            let live = tabs.filter { $0.hostingMode == .live }
            guard !live.contains(where: \.hasPageCallRunning) else {
                HostingSwitchLog.logger.notice("a new tab opens hidden: the session's live tab has a call running")
                return try openTab(hosting: .hidden)
            }
            hostingSwitches.startMoving(live.map(\.id))
            defer { hostingSwitches.finishMoving(live.map(\.id)) }
            // The window stays open while the old live tab leaves and the new one enters (ofs-ml8.2).
            return try await sessionWindow.keepingOpen { () async throws(EngineError) -> WebKitTab in
                for tab in live { Self.log(leaveSessionWindow(tab)) }
                return try openTab(hosting: .live)
            }
        }
    }

    /// The live tabs outside `tab`'s opener group: every live tab whose opener chain starts at another page. Those leave
    /// the session window when `tab` goes live; `tab`'s own live popups (and its opener, for a popup) stay with it.
    func liveTabs(outsideOpenerGroupOf tab: WebKitTab) -> [WebKitTab] {
        let group = rootOpener(of: tab)
        return tabs.filter { $0 !== tab && $0.hostingMode == .live && rootOpener(of: $0) != group }
    }

    // MARK: The session window (ofs-ml8.2)

    /// Shows `tab` in the session window: brings its view to the front of the window, behind which the session's other
    /// live views stay. No navigation, and no view moves in or out of the window. Refused (`invalidRequest`) for a tab
    /// hosted hidden, which the window does not hold, and while the session is revealed (ofs-ml8.3): what the person sees
    /// changes only by their own hand. Waits for a running switch.
    func showTab(_ tab: WebKitTab) async throws(EngineError) {
        try await hostingSwitches.serialized { () async throws(EngineError) in
            guard self.tab(tab.id) === tab else { throw .unknownTab(tab.id) }
            guard !isRevealed else { throw .invalidRequest(Self.revealedRefusal) }
            guard tab.hostingMode == .live else {
                throw .invalidRequest("tab \(tab.id) is hosted hidden, so the session window does not hold it; switch it live first")
            }
            tab.showInSessionWindow()
        }
    }

    /// The tab the session window shows (its frontmost view); nil when the session has no live page.
    var shownTab: WebKitTab? { tabs.first { $0.isShownInSessionWindow } }

    /// Takes every live tab out of the session window in place, which closes it: at quit. No navigation and no
    /// replacement; the tabs report hidden afterward.
    func closeSessionWindow() {
        for tab in tabs where tab.hostingMode == .live { tab.moveInPlace(to: .hidden) }
        sessionWindow.close()
        noteHostingState()
    }

    /// The live tabs `tab`'s page opened, and the ones those opened in turn, in the session's order.
    func livePopups(openedFrom tab: WebKitTab) -> [WebKitTab] {
        var openers: Set<TabID> = [tab.id]
        var grew = true
        while grew {
            grew = false
            for candidate in tabs where !openers.contains(candidate.id) {
                guard let opener = candidate.openedBy, openers.contains(opener) else { continue }
                openers.insert(candidate.id)
                grew = true
            }
        }
        return tabs.filter { $0 !== tab && openers.contains($0.id) && $0.hostingMode == .live }
    }

    private func refuseWhileCallsRun(_ tabs: [WebKitTab]) throws(EngineError) {
        guard let busy = tabs.first(where: \.hasPageCallRunning) else { return }
        throw .invalidRequest("tab \(busy.id) has a call running (an action, navigation, read, wait or script); its hosting "
            + "cannot switch until that call ends, so switch it afterward")
    }

    private static func log(_ report: HostingSwitchReport) {
        logSwitch(report, trigger: nil)
    }

    /// The hosting log's line for a switch: the dev hook's and the automatic ones (`trigger`, such as an abandoned call).
    static func logSwitch(_ report: HostingSwitchReport, trigger: String?) {
        let reason = report.reason ?? "-"
        let cause = trigger.map { " (\($0))" } ?? ""
        HostingSwitchLog.logger.notice("""
            hosting switch\(cause, privacy: .public): tab \(report.tab.rawValue, privacy: .public) \
            \(report.from.rawValue, privacy: .public) -> \(report.to.rawValue, privacy: .public) \
            \(report.method.rawValue, privacy: .public) in \(Int(report.elapsedMilliseconds), privacy: .public) ms; \
            reason: \(reason, privacy: .public)
            """)
    }

    // MARK: Hidden to live

    /// Moves the hidden `tab` into the session window in place and measures it. Never replaces the view: a page that reads
    /// below the live bar stays live in place, with the probe's reading in the report's reason.
    func makeLive(_ tab: WebKitTab) async -> HostingSwitchReport {
        let started = ContinuousClock.now
        guard !tab.isClosed else {
            return HostingSwitchReport(tab: tab.id, from: .hidden, to: .hidden, method: .unchanged, reason: "the tab closed",
                                       willSuspend: false, elapsedMilliseconds: 0)
        }
        guard tab.hostingMode != .live else {
            // Already in the session window: shown at the front, nothing else changes (ofs-ml8.2).
            tab.showInSessionWindow()
            return HostingSwitchReport(tab: tab.id, from: .live, to: .live, method: .unchanged, willSuspend: false,
                                       elapsedMilliseconds: Self.milliseconds(since: started))
        }
        // The scroll position before the view enters the window: spike 10 lost it on the first window attach after a load,
        // so it is applied again and held after the attach (`keptScroll`), while the rendering probe runs. Measured with
        // the session window (SessionWindowTests, macOS 27.3): an attach kept the position by itself in 26 of 26 moves,
        // sampled every 25 ms for 1.5 to 2 s; the keep stays as the guard for the case spike 10 saw, and runs alongside the
        // probe, so it adds no time (a switch 0.61 s instead of 1.15 s with the keep after the probe).
        // The read is one more script of Offstage's own, like the rendering probe: not a page call, so it opens no call
        // (it cannot refuse a switch or count as the agent acting), and it leaves the fill lock alone. On a suspended page it
        // wakes the process (to background) 5 to 7 ms before the attach would (to foreground); a page that does not answer
        // delays the attach by at most `scrollReadBeforeAttachTimeout`, then goes live with no keep (SessionWindowTests,
        // "the scroll read before a view enters the session window").
        let scroll = tab.webView.url != nil && blockingDialog(for: tab) == nil
            ? await tab.scrollPosition(timeout: Self.scrollReadBeforeAttachTimeout) : nil
        guard !tab.isClosed else {
            return HostingSwitchReport(tab: tab.id, from: .hidden, to: .hidden, method: .unchanged, reason: "the tab closed during the switch",
                                       willSuspend: false, elapsedMilliseconds: Self.milliseconds(since: started))
        }
        if let probe = hostingSwitches.enteringWindowProbe { await probe(tab) }
        tab.moveInPlace(to: .live)
        guard tab.webView.url != nil else {
            return HostingSwitchReport(tab: tab.id, from: .hidden, to: .live, method: .inPlace,
                                       reason: "not measured: the tab has no page yet", willSuspend: false,
                                       elapsedMilliseconds: Self.milliseconds(since: started))
        }
        guard blockingDialog(for: tab) == nil else {
            return HostingSwitchReport(tab: tab.id, from: .hidden, to: .live, method: .inPlace,
                                       reason: "not measured: a held dialog pauses the page", willSuspend: false,
                                       elapsedMilliseconds: Self.milliseconds(since: started))
        }
        // Every path below awaits the keep: canceled, its retries would not wait between passes.
        async let keeping = keptScroll(scroll, on: tab)
        var inPlace = await tab.probeRendering()
        var firstProbe: String?
        if inPlace?.isRendering != true {
            // Once more, for the report's reading: rendering can take a moment to come back (the first switch after a build
            // has read below the bar in place, then 60 fps 400 ms later; one run saw 0 fps in place and in a replacement,
            // then 60 fps a few seconds later). Either way the page stays live in place.
            firstProbe = inPlace.map { "the first probe read \($0.visibility) at \(Self.rate($0.framesPerSecond)) fps" }
                ?? "the page did not answer the first probe"
            try? await Task.sleep(for: .milliseconds(400))
            inPlace = await tab.probeRendering() ?? inPlace
        }
        // The keep ends before the switch returns: what the caller does next starts from the position it held.
        let kept = await keeping
        let keptX = kept == nil ? nil : scroll.map { Double($0.x) }
        let keptY = kept == nil ? nil : scroll.map { Double($0.y) }
        if let inPlace, inPlace.isRendering {
            return HostingSwitchReport(tab: tab.id, from: .hidden, to: .live, method: .inPlace,
                                       reason: firstProbe.map { "\($0); the probe 400 ms later passed" },
                                       visibility: inPlace.visibility, framesPerSecond: inPlace.framesPerSecond,
                                       scrollX: keptX, scrollY: keptY, scrollRestored: kept, willSuspend: false,
                                       elapsedMilliseconds: Self.milliseconds(since: started))
        }
        // Below the bar: live in place all the same. A replacement would load the page again (ofs-fyc).
        let measured = inPlace.map { "in place the page reported \($0.visibility) at \(Self.rate($0.framesPerSecond)) fps" }
            ?? "in place the page did not answer the rendering probe"
        return HostingSwitchReport(tab: tab.id, from: .hidden, to: .live, method: .inPlace,
                                   reason: "\(measured); kept in place, since a switch to live never loads the page again",
                                   visibility: inPlace?.visibility, framesPerSecond: inPlace?.framesPerSecond,
                                   scrollX: keptX, scrollY: keptY, scrollRestored: kept, willSuspend: false,
                                   elapsedMilliseconds: Self.milliseconds(since: started))
    }

    /// How long the scroll read before an attach may wait for the page: the attach waits for it. A suspended page answered
    /// in 5 to 7 ms, a running one in about 1 ms (SessionWindowTests, macOS 27.3); a page busy in a long script gets no
    /// keep rather than a later attach.
    static let scrollReadBeforeAttachTimeout: Duration = .seconds(1)

    /// Reads the scroll position `scroll` back after a view entered the session window, and applies it again until it
    /// holds (`WebKitTab.restoreScroll`). Nil when there was nothing to keep (no position read, or the page at the top), true
    /// when it held, false when it did not.
    private func keptScroll(_ scroll: CGPoint?, on tab: WebKitTab) async -> Bool? {
        guard let scroll, scroll != .zero, !tab.isClosed, blockingDialog(for: tab) == nil else { return nil }
        return await tab.restoreScroll(to: scroll)
    }

    // MARK: Changing the live tab (ofs-ml8.2)

    /// Why a page left the session window because another tab became the session's live one, in Offstage's words.
    static let liveTabChangedReason = "another tab became the session's live tab, so the page left the session window in place, "
        + "with no navigation; it will not be suspended until a switch to hidden replaces its view"

    /// Takes a live tab out of the session window in place, because another tab became the session's live one: the same
    /// view, no navigation, the page reports hidden and its timers are throttled, but it is not suspended (its view was
    /// live). A switch to hidden later replaces the view when that is safe (`returnToHidden`).
    func leaveSessionWindow(_ tab: WebKitTab) -> HostingSwitchReport {
        let started = ContinuousClock.now
        guard tab.hostingMode == .live, !tab.isClosed else {
            return HostingSwitchReport(tab: tab.id, from: .hidden, to: .hidden, method: .unchanged,
                                       willSuspend: !tab.currentViewWasLive, elapsedMilliseconds: Self.milliseconds(since: started))
        }
        tab.moveInPlace(to: .hidden)
        return HostingSwitchReport(tab: tab.id, from: .live, to: .hidden, method: .inPlace, reason: Self.liveTabChangedReason,
                                   willSuspend: false, elapsedMilliseconds: Self.milliseconds(since: started))
    }

    // MARK: Live to hidden

    /// Returns a live tab to hidden: a replacement when it is safe, in place otherwise (with the reason). A hidden tab whose
    /// view was live (it left the session window in place) is replaced the same way when that is safe, and otherwise
    /// stays as it is (`unchanged`, with the reason).
    func returnToHidden(_ tab: WebKitTab) async -> HostingSwitchReport {
        let started = ContinuousClock.now
        let from = tab.hostingMode
        guard from == .live || tab.currentViewWasLive else {
            return HostingSwitchReport(tab: tab.id, from: .hidden, to: .hidden, method: .unchanged,
                                       willSuspend: !tab.currentViewWasLive,
                                       elapsedMilliseconds: Self.milliseconds(since: started))
        }
        let baseline = ReplacementBaseline(tab)
        var refusal = await replacementRefusal(for: tab)
        do {
            if refusal == nil {
                switch try await replaceView(of: tab, hosting: .hidden, checkedAgainst: baseline) {
                case .replaced(let replacement):
                    return HostingSwitchReport(tab: tab.id, from: from, to: .hidden, method: .replaced, reason: replacement.problem,
                                               restoreNavigations: replacement.restoreNavigations,
                                               scrollX: replacement.scroll.map { Double($0.x) }, scrollY: replacement.scroll.map { Double($0.y) },
                                               scrollRestored: replacement.scrollRestored, willSuspend: !tab.isClosed,
                                               elapsedMilliseconds: Self.milliseconds(since: started))
                case .refused(let late):
                    refusal = late
                }
            }
        } catch {
            // Nothing changed (the factory refused, a gate missing): the old view stays, hidden in place.
            refusal = "a replacement view could not be made (\(error.description))"
        }
        // A tab closed while the page was checked is gone with its view; there is nothing left to host.
        guard !tab.isClosed else {
            return HostingSwitchReport(tab: tab.id, from: from, to: from, method: .unchanged, reason: "the tab closed during the switch",
                                       willSuspend: false, elapsedMilliseconds: Self.milliseconds(since: started))
        }
        let reason = "not replaced, so the page will not be suspended: \(refusal ?? "-")"
        guard from == .live else {
            return HostingSwitchReport(tab: tab.id, from: .hidden, to: .hidden, method: .unchanged, reason: reason, willSuspend: false,
                                       elapsedMilliseconds: Self.milliseconds(since: started))
        }
        tab.moveInPlace(to: .hidden)
        return HostingSwitchReport(tab: tab.id, from: .live, to: .hidden, method: .inPlace, reason: reason, willSuspend: false,
                                   elapsedMilliseconds: Self.milliseconds(since: started))
    }

    /// Why `tab`'s view must not be replaced now, in Offstage's words (never page text), or nil when a replacement is safe.
    /// Checked in this order, the cheap ones first; the last one runs a script in every frame. The page runs meanwhile, so
    /// `replaceView` makes the checks that need no await again right before the swap (`lastRefusal`).
    func replacementRefusal(for tab: WebKitTab) async -> String? {
        // A fill lock whose fields were cleared since is lifted first, as a read would lift it (ofs-57v.7).
        if tab.fillLockState.isHeld, blockingDialog(for: tab) == nil { await tab.releaseFillLockIfSpent(timeout: .seconds(2)) }
        if let refusal = immediateRefusal(for: tab) { return refusal }
        if let unsaved = await tab.unsavedFormInput() { return unsaved }
        return nil
    }

    /// The checks of `replacementRefusal` that read no page: what Offstage itself knows about the tab now.
    private func immediateRefusal(for tab: WebKitTab) -> String? {
        if tab.isClosed || self.tab(tab.id) !== tab { return "the tab closed during the switch" }
        if let dialog = blockingDialog(for: tab) {
            return dialog.tab == tab.id ? "a \(dialog.kind.rawValue) is held on the page; answer it first"
                : "a \(dialog.kind.rawValue) held by a page sharing its process pauses it"
        }
        if tab.openFileChoosers > 0 { return "a file chooser is open" }
        if tab.openedBy != nil { return "the tab is a popup, linked to the page that opened it (window.opener)" }
        if tabs.contains(where: { $0.openedBy == tab.id }) { return "the page has popups open that are linked to it" }
        if tab.webView.isLoading { return "a navigation is running (the page is still loading)" }
        if tab.fillLockState.isHeld { return "a secret was filled into the page and waits for its submit" }
        if tab.hasPageCallRunning { return "a call into the page is running" }
        switch tab.historyHoldsFormSubmission {
        case true?:
            return tab.currentPageCameFromFormSubmission
                ? "the page came from a form submission (POST), and restoring it would send the form again"
                : "the tab's history holds a page from a form submission (POST), which a restored history could send again"
        case nil:
            return "Offstage cannot tell whether the tab's history holds a form submission (the resource-load observer does not "
                + "tell main-frame documents apart), so a restore could send a form again"
        case false?:
            break
        }
        if tab.settle.requests.sawFrameDocumentPost {
            return "a frame of the tab's pages posted a form (POST), which a restored history could send again"
        }
        // A tab that never loaded a page has nothing to restore or lose.
        if tab.webView.backForwardList.currentItem != nil, tab.webView.interactionState == nil {
            return "WebKit gave no history state to restore"
        }
        return nil
    }

    /// The last check before the swap, with nothing awaited between it and the swap: every check that reads no page, again
    /// (a page timer may have raised a dialog, started a navigation or submitted a form while the page was read), and the
    /// page compared with `baseline` (the checks were about that page).
    private func lastRefusal(for tab: WebKitTab, checkedAgainst baseline: ReplacementBaseline) -> String? {
        if tab.isClosed || self.tab(tab.id) !== tab { return "the tab closed during the switch" }
        guard let late = immediateRefusal(for: tab) ?? baseline.change(in: tab) else { return nil }
        return "\(late) (found by the last check before the view would have been replaced)"
    }

    // MARK: The replacement

    /// Replaces `tab`'s view with a fresh one hosted `hosting`, restores the history (the current page loads again) and
    /// the scroll position. The caller ran `replacementRefusal` after taking `baseline`; the last check runs here, right
    /// before the swap, and refuses (nothing changed) when the page changed meanwhile or the tab closed. Throws only before
    /// anything changed, when the factory refuses to make the view.
    /// `alsoRefusing` is one more check for the last check before the swap, from the caller (the abandoned-call fallback:
    /// the call ended meanwhile); nil when there is nothing more to check.
    func replaceView(of tab: WebKitTab, hosting: HostingMode, checkedAgainst baseline: ReplacementBaseline,
                     alsoRefusing extra: (@MainActor () -> String?)? = nil) async throws(EngineError) -> ReplacementOutcome {
        let scroll = tab.webView.backForwardList.currentItem != nil ? await tab.scrollPosition() : nil
        if let probe = hostingSwitches.replacementProbe { await probe(.checked, tab) }
        // From here to the swap nothing is awaited: what the last check sees is what the swap acts on.
        if let late = lastRefusal(for: tab, checkedAgainst: baseline) { return .refused(late) }
        if let late = extra?() { return .refused("\(late) (found by the last check before the view would have been replaced)") }
        let old = tab.webView
        let state = old.backForwardList.currentItem != nil ? old.interactionState : nil
        let replacement = try WebViewFactory.makeReplacementWebView(replacing: old, startsMuted: isAudioMuted, hosting: hosting,
                                                                    domPasteGate: domPasteGate, prepare: readOnly.prepare)
        let commitsBefore = tab.mainFrameCommits
        _ = tab.swapView(to: replacement, hosting: hosting)
        var outcome = ViewReplacement(restoreNavigations: 0, scroll: state == nil ? nil : scroll)
        guard let state else { return .replaced(outcome) }
        let load = tab.watchRestoreLoad()
        // The restore's commit is the switch's own: going live on demand ignores it (ofs-57v.15).
        tab.isRestoringView = true
        defer { tab.isRestoringView = false }
        replacement.interactionState = state
        if let probe = hostingSwitches.replacementProbe { await probe(.restoring, tab) }
        let next = await raceAgainstDialogs(on: tab) { await tab.followLoad(load, wait: Self.restoreLoadWait) }
        tab.isRestoringView = false
        switch next {
        case .loaded: break
        case .noLoad: outcome.problem = "the restored history started no load"
        case .loadFailed(let error): outcome.problem = "the restore load failed: \(error.description)"
        case .heldDialog(let dialog): outcome.problem = "the restored page holds a \(dialog.kind.rawValue)"
        }
        outcome.restoreNavigations = tab.mainFrameCommits - commitsBefore
        // A tab closed during the restore keeps nothing to scroll.
        if tab.isClosed {
            outcome.problem = "the tab closed during the restore" + (outcome.problem.map { " (\($0))" } ?? "")
            return .replaced(outcome)
        }
        if let scroll, outcome.problem == nil, scroll != .zero {
            outcome.scrollRestored = await tab.restoreScroll(to: scroll)
        } else if scroll == .zero {
            outcome.scrollRestored = true
        }
        return .replaced(outcome)
    }

    /// Runs `operation`, ending it early with `.heldDialog` when a dialog pauses `tab`'s page meanwhile (the restored page
    /// may raise one while it loads). The operation's own wait is left to run out in the background, as in `whileUnblocked`.
    private func raceAgainstDialogs(on tab: WebKitTab,
                                    _ operation: @escaping @MainActor () async -> WebKitTab.FollowedLoad) async -> WebKitTab.FollowedLoad {
        if let dialog = blockingDialog(for: tab) { return .heldDialog(dialog) }
        let race = FirstResult<WebKitTab.FollowedLoad>()
        let running = Task { @MainActor in race.finish(await operation()) }
        let key = UUID()
        dialogWatchers[key] = { [weak self, weak tab] dialog in
            guard let self, let tab, self.dialog(dialog, pauses: tab) else { return }
            race.finish(.heldDialog(dialog))
            running.cancel()
        }
        defer { dialogWatchers[key] = nil }
        return await race.value()
    }

    static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
    }

    private static func rate(_ value: Double) -> String { String(format: "%.1f", value) }
}

extension WebKitTab {
    // MARK: Probes (Offstage's own scripts, in the agent world; never the agent's)

    /// `document.visibilityState` and the animation-frame rate over `window`, measured by the page's own clock. Nil when
    /// the page did not answer in time, or left the document meanwhile.
    ///
    /// The promise is settled by the page's frames or its timer, or by `pagehide` (ofs-zrb): a document that leaves stops
    /// both, and WebKit would then keep the call, and the page's process in the foreground, open after the timeout.
    func probeRendering(window: Duration = .milliseconds(600)) async -> RenderingProbe? {
        let milliseconds = Int(window.components.seconds * 1000) + Int(window.components.attoseconds / 1_000_000_000_000_000)
        let script = """
            return await new Promise(resolve => {
              const times = [];
              let finished = false;
              const hidden = event => {
                if (!event.isTrusted || finished) return;
                finished = true;
                removeEventListener('pagehide', hidden);
                resolve(null);
              };
              addEventListener('pagehide', hidden);
              const finish = () => {
                if (finished) return;
                finished = true;
                removeEventListener('pagehide', hidden);
                const span = times.length > 1 ? times[times.length - 1] - times[0] : 0;
                resolve({ visibility: document.visibilityState, frames: times.length,
                          fps: span > 0 ? (times.length - 1) * 1000 / span : 0 });
              };
              const start = performance.now();
              const frame = t => {
                times.push(t);
                if (performance.now() - start >= windowMs) return finish();
                requestAnimationFrame(frame);
              };
              requestAnimationFrame(frame);
              setTimeout(finish, windowMs + 250);
            });
            """
        guard case .object(let fields)? = try? await evaluate(script, arguments: ["windowMs": .number(Double(milliseconds))],
                                                              timeout: window + .seconds(3)),
              case .string(let visibility)? = fields["visibility"] else { return nil }
        func number(_ key: String) -> Double {
            if case .number(let value)? = fields[key] { return value }
            return 0
        }
        return RenderingProbe(visibility: visibility, frames: Int(number("frames")), framesPerSecond: number("fps"))
    }

    /// The main frame's scroll position; nil when the page did not answer within `timeout`.
    func scrollPosition(timeout: Duration = .seconds(3)) async -> CGPoint? {
        guard case .array(let values)? = try? await evaluate("return [scrollX, scrollY]", arguments: [:], timeout: timeout),
              values.count == 2, case .number(let x) = values[0], case .number(let y) = values[1] else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// Scrolls the main frame back to `point` and checks that it stays there. True when it read back within a pixel and
    /// held for `hold`.
    ///
    /// Reading back right once is not enough: WebKit moves a restored page once more shortly after its load ends. Measured
    /// in `HostingSwitchTests` on macOS 27.3: the position read back right, then it was 0 about 50 to 60 ms later, in 4
    /// of 5 runs, whether or not the page had set `history.scrollRestoration` to `manual`; applied again, it held for
    /// 3 s. So the position is applied again whenever a read finds it moved, until it has held for `hold`. A page
    /// whose content arrives late, so it is not tall enough at first, gets the same retries, up to `limit`.
    func restoreScroll(to point: CGPoint, hold: Duration = .milliseconds(500), limit: Duration = .seconds(3)) async -> Bool {
        let deadline = ContinuousClock.now + limit
        var heldSince: ContinuousClock.Instant?
        while true {
            let script = heldSince == nil ? "window.scrollTo(x, y); return [scrollX, scrollY]" : "return [scrollX, scrollY]"
            if case .array(let values)? = try? await evaluate(script, arguments: ["x": .number(Double(point.x)), "y": .number(Double(point.y))],
                                                              timeout: .seconds(3)),
               values.count == 2, case .number(let x) = values[0], case .number(let y) = values[1],
               abs(x - Double(point.x)) <= 1, abs(y - Double(point.y)) <= 1 {
                let now = ContinuousClock.now
                if let since = heldSince {
                    if now - since >= hold { return true }
                } else {
                    heldSince = now
                }
            } else {
                heldSince = nil  // moved (or no answer): apply it again on the next pass
            }
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Form fields whose value the page or the agent changed and that were not submitted, counted in every frame the
    /// reader reaches (open and closed shadow roots included): text fields and areas whose value differs from their
    /// default, checkboxes and radios whose checked state does, selects whose selection does. A replacement would lose
    /// them. Returns the refusal, or nil when there are none. Content typed into an editing host, and state a page keeps
    /// only in script, are not seen (docs/architecture.md, "Hosting switch", gaps).
    func unsavedFormInput() async -> String? {
        let frames: ReaderFrameList
        do {
            frames = try await ReaderFrames(webView: webView).enumerate(timeout: .seconds(5))
        } catch {
            return "Offstage could not check the page for unsubmitted form input (\(error.description))"
        }
        var changed = 0
        for frame in frames.frames {
            guard let reply = try? await ReaderFrames(webView: webView).call(Self.unsavedInputExpression, in: frame, timeout: .seconds(3)),
                  let count = reply as? Int else {
                return "Offstage could not check a frame of the page for unsubmitted form input"
            }
            changed += count
        }
        if changed > 0 { return "the page has \(changed) form field\(changed == 1 ? "" : "s") changed and not submitted" }
        if !frames.isComplete {
            return "Offstage could not check \(frames.omitted) frame\(frames.omitted == 1 ? "" : "s") of the page for unsubmitted form input"
        }
        return nil
    }

    private static let unsavedInputExpression = """
        (() => {
          const skipped = new Set(['hidden', 'submit', 'button', 'reset', 'image', 'file']);
          let changed = 0;
          const visit = root => {
            for (const element of root.querySelectorAll('*')) {
              if (element.shadowRoot) visit(element.shadowRoot);
              if (element instanceof HTMLSelectElement) {
                if (Array.from(element.options).some(option => option.selected !== option.defaultSelected)) changed++;
              } else if (element instanceof HTMLTextAreaElement) {
                if (element.value !== element.defaultValue) changed++;
              } else if (element instanceof HTMLInputElement) {
                const type = (element.type || 'text').toLowerCase();
                if (type === 'checkbox' || type === 'radio') {
                  if (element.checked !== element.defaultChecked) changed++;
                } else if (!skipped.has(type) && element.value !== element.defaultValue) {
                  changed++;
                }
              }
            }
          };
          visit(document);
          return changed;
        })()
        """
}
