import Foundation
import OffstageEngine
import os

// Going live on demand (ofs-57v.15, ofs-24d; docs/architecture.md, "Going live on demand").
//
// Pages stay hidden while driven. A hidden tab runs no animation frames and holds every animation at its start, so a page
// that adds its next control from a `requestAnimationFrame` callback or an animation's end never adds it there (measured:
// "Pages that wait on rendering"). Such a tab goes live in place, on its own: the same view moves into the session's
// window, which stays parked off every display at alpha 0, click-through, never key or main, and the app is never
// activated (the hosting switch's in-place path, `makeLive`). Going live on demand never replaces the view, so the page is
// never loaded again for it. Two kinds of cause:
//
// - The page waits on rendering (`RenderingWait`), and something is missing or at stake: an action whose role or text
//   target is not in the page, or is there but not ready in a way a frame can change (tried again once live), a condition
//   wait still unmet (it goes on waiting once live), a settle after an action or a navigation that reached its cap
//   (settled again once live), a screenshot (captured once live) or an action that fills a secret (it acts once live,
//   `goLiveForCredential`). A read, and a settle that settled, never take the tab live: nearly every real page asks for a
//   frame now and then (4 of 5 benchmark pages went live at their navigate when any settle or read did), and a live tab
//   does not suspend until idle hosting loads it again. The read reports the wait instead. A page that asked for no frame
//   and holds no animation stays hidden throughout.
// - The page's host is on `StallingHosts`, found when the tab's main frame commits a document there: the tab goes live
//   once no call into the page runs (at the end of the call that saw the commit, or at once).
//
// A tab that went live on demand stays live while its main frame shows documents on the host it went live on, or on a
// listed host. When it commits a document on any other host it leaves the session window in place, with its live
// popups, once no call into the page runs: the page is hidden again, with no reload, so a frame wait on the new page takes
// it live again; its process does not suspend until a switch to hidden replaces the view (the session-level switch, or
// idle hosting when it comes, ofs-3jg.5), since a view that has been live never suspends.
//
// Every switch is kept for `status` (`automaticSwitches`, with the cause in its reason), and a switch to live is told on
// the session's next reply (`PageNotice.wentLive`). When the switch cannot be made (the person has the session's window
// open, a call holds another live page of the session, the tab closed), the wait, action or settle reports the rendering
// wait with the reason (`RenderingWait.stayedHiddenBecause`); an action that fills a secret, and a screenshot, go on hidden.

/// Sites whose pages are known to stall in a hidden tab: a tab goes live as soon as its main frame shows one of their pages,
/// before any read. Keep the list short: each host here costs its tabs suspension while they show its pages. Add a host
/// only with a reproduction that a hidden tab stalls on it and a live one does not.
struct StallingHosts: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        /// A host name, lower case: it matches itself and its subdomains.
        let host: String
        /// Why it is listed, in Offstage's words, for `status` and the log.
        let why: String
    }

    let entries: [Entry]

    static let builtIn = StallingHosts(entries: [
        // Microsoft's sign-in (Entra ID). At a sitting on 2026-12-28 its authenticator step showed "Enter the code
        // displayed in the authenticator app" but never added the code input (input[name=otc]) in a hidden tab, while a
        // live tab added it at once (ofs-od0). The fixture frame-callbacks.html shows the classes of callback a hidden tab
        // never runs (animation frames, animation and transition ends); which one Microsoft's page uses is not confirmed,
        // so the host goes live on load instead of waiting for a read to find the wait.
        Entry(host: "login.microsoftonline.com",
              why: "Microsoft's sign-in, whose code step never added its code input in a hidden tab"),
    ])

    /// The entry `host` falls under: the same host, or a subdomain of a listed one. Nil for no host.
    func entry(for host: String?) -> Entry? {
        guard let host = host?.lowercased(), !host.isEmpty else { return nil }
        return entries.first { host == $0.host || host.hasSuffix("." + $0.host) }
    }
}

/// Why a tab is live on demand, and the host it went live on (ofs-57v.15). Cleared when the tab goes hidden by any path.
struct LiveOnDemandMark: Equatable {
    var cause: LiveOnDemand.Cause
    /// The main frame's host when the tab went live; nil for a page with no host.
    var host: String?
}

/// A hosting change a tab's main-frame commit asked for, made once no call into the page runs (ofs-57v.15).
enum PendingHostingChange: Equatable {
    /// The tab is hidden and its page is on a listed host.
    case goLive(StallingHosts.Entry)
    /// The tab went live on demand and its page is now on another host that is not listed.
    case returnToHidden
}

enum LiveOnDemandLog {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "hosting")
}

extension WebKitSession {
    /// How long a page that just went live gets to run what it waited on before a read, or an action tried again: until
    /// its DOM has been quiet for `renderedQuietWindow`, at most this. The switch's rendering probe has already given it
    /// 600 ms of frames by then (`probeRendering`): a frame callback runs in the first, a 200 ms animation ends within it.
    static let renderedQuietCap: Duration = .seconds(1)
    static let renderedQuietWindow: Duration = .milliseconds(150)

    // MARK: Going live

    /// Makes the hidden `tab` live in place because its page needs rendering a hidden tab never does (`cause`), as `trigger`
    /// found. Never replaces the view: a page that reads below the live bar in place stays live in place, with the probe's
    /// reading in the report. Keeps every switch for `status`, the target's with the cause in its reason, marks the tab
    /// (`LiveOnDemandMark`) and records `PageNotice.wentLive` for the next reply. Returns nil when the tab is live afterward
    /// (or already was), else why it stayed hidden, in Offstage's words, logged here once.
    func goLiveOnDemand(_ tab: WebKitTab, because cause: LiveOnDemand.Cause, trigger: LiveOnDemand.Trigger) async -> String? {
        guard liveOnDemand != nil else { return "going live on demand is off" }
        guard let stayed = await switchLiveOnDemand(tab, because: cause, trigger: trigger) else { return nil }
        let host = if case .stallingHost(let host) = cause { " on \(host)" } else { "" }
        LiveOnDemandLog.logger.notice("live on demand (\(trigger.rawValue, privacy: .public)): tab \(tab.id.rawValue, privacy: .public)\(host, privacy: .public) stayed hidden: \(stayed, privacy: .public)")
        return stayed
    }

    /// `goLiveOnDemand` without the log.
    private func switchLiveOnDemand(_ tab: WebKitTab, because cause: LiveOnDemand.Cause, trigger: LiveOnDemand.Trigger) async -> String? {
        guard self.tab(tab.id) === tab, !tab.isClosed else { return "the tab closed" }
        guard tab.hostingMode == .hidden else { return nil }
        if isRevealed { return "the person has this session's window open, and Offstage changes no hosting while they do" }
        let reports: [HostingSwitchReport]
        do throws(EngineError) {
            reports = try await switchHosting(.live, of: tab)
        } catch {
            return "the switch was refused (\(error.description))"
        }
        // Another call on the tab took it live while this one waited for the switch: nothing of this call's to keep or tell.
        if tab.hostingMode == .live, reports.contains(where: { $0.tab == tab.id && $0.from == .live }) { return nil }
        let why = Self.liveOnDemandReason(cause, trigger: trigger)
        var target: HostingSwitchReport?
        for var report in reports {
            if report.tab == tab.id {
                report.reason = why + (report.reason.map { "; \($0)" } ?? "")
                target = report
            }
            keepAutomaticSwitch(report)
        }
        guard tab.hostingMode == .live, let target, target.to == .live else {
            return target?.reason ?? "the switch moved nothing"
        }
        tab.liveOnDemand = LiveOnDemandMark(cause: cause, host: tab.webView.url?.host?.lowercased())
        record(.wentLive(LiveOnDemand(tab: tab.id, cause: cause, trigger: trigger, elapsedMilliseconds: target.elapsedMilliseconds)))
        Self.logSwitch(target, trigger: "live on demand")
        return nil
    }

    /// The reason a switch to live on demand gives in `status`: Offstage's words and counts, a listed host by its entry.
    static func liveOnDemandReason(_ cause: LiveOnDemand.Cause, trigger: LiveOnDemand.Trigger) -> String {
        switch cause {
        case .renderingWait(let wait):
            "live on demand (\(trigger.rawValue)): the hidden page \(wait.waitedOn), which a hidden tab never runs"
        case .stallingHost(let host):
            "live on demand (\(trigger.rawValue)): \(host) is listed as a site whose pages stall in a hidden tab"
        case .key(let key):
            "live on demand (\(trigger.rawValue)): \(key) is \(LiveOnDemandKeys.keyHiddenPagesCannotReceive)"
        }
    }

    /// Lets a page that just went live run what it waited on: until its DOM has been quiet for `renderedQuietWindow`,
    /// counting quiet from before the call, at most `renderedQuietCap`. A held dialog or a closed tab ends it at once.
    func letPageRender(_ tab: WebKitTab) async {
        let request = SettleRequest(signals: [.dom], quietWindow: Self.renderedQuietWindow, cap: Self.renderedQuietCap,
                                    unthrottlesTimers: false, countsQuietBeforeStart: true, remembersPolling: false)
        let wait = tab.settle.makeWait(request)
        _ = try? await whileUnblocked(tab, observesOnly: true) { () async throws(EngineError) -> Bool in
            _ = await wait.run()
            return true
        }
    }

    /// What `tab`'s hidden page waits on, read as its own call (a pure read in Offstage's world), for an action whose target
    /// was missing or not ready, a credential action or a screenshot; nil when it waits on nothing, the tab is live, or the
    /// read failed.
    func renderingWaitAsCall(of tab: WebKitTab) async -> RenderingWait? {
        guard tab.hostingMode == .hidden, !tab.isClosed else { return nil }
        return (try? await whileUnblocked(tab, kind: .read, observesOnly: true) { () async throws(EngineError) -> RenderingWait? in
            await tab.renderingWait()
        }) ?? nil
    }

    /// Before an action that fills a secret (sign_in's and fill_totp's form search and fills, a fill of a secret field):
    /// makes the hidden `tab` live in place when its page waits on rendering, and lets the page run what it waited on, so a
    /// sign-in or code page whose fields take input only while animation frames run (or that adds them from one) gets them
    /// before anything is typed (ofs-24d). It sends the page nothing and reads only counts in Offstage's world, so the
    /// secret-action rules stand as they are: the action still runs once, never tried again, its failures reduced to fixed
    /// categories, and the fill lock works as on any tab (a switch to live in place touches no lock). A tab that is live,
    /// a page that waits on nothing, going live on demand off, or the person having the session's window open leave
    /// everything as it is. Returns nil when the action can go on with the tab live or needing nothing, else why the tab
    /// stayed hidden (logged by `goLiveOnDemand`; the action goes on hidden).
    @discardableResult
    func goLiveForCredential(_ tab: WebKitTab) async -> String? {
        guard liveOnDemand != nil, tab.hostingMode == .hidden, !isRevealed else { return nil }
        guard let wait = await renderingWaitAsCall(of: tab) else { return nil }
        if let stayed = await goLiveOnDemand(tab, because: .renderingWait(wait), trigger: .credential) { return stayed }
        await letPageRender(tab)
        return nil
    }

    // MARK: Commits: listed hosts, and back to hidden

    /// A main-frame commit in `tab` (`WebKitTab.onDocumentCommit`): a hidden tab whose page is now on a listed host is due to
    /// go live, and a tab live on demand whose page is now on another host that is not listed is due back to hidden. The
    /// change is made once no call into the page runs: at once when none does, else when the call ends (`whileUnblocked`);
    /// a return to hidden also waits for calls into the tab's live popups, which move with it. The change needs no call of
    /// its own, so it is made whether or not the person has paused the agent: it sends no page any input, and the session
    /// window stays off every display. The hosting switch's own restore loads are not the page going anywhere and change
    /// nothing.
    func mainFrameCommitted(in tab: WebKitTab) {
        guard let hosts = liveOnDemand, !tab.isRestoringView, !tab.isClosed else { return }
        let host = tab.webView.url?.host?.lowercased()
        switch tab.hostingMode {
        case .hidden:
            tab.pendingHostingChange = hosts.entry(for: host).map(PendingHostingChange.goLive)
        case .live:
            guard let mark = tab.liveOnDemand else { return }
            tab.pendingHostingChange = host == mark.host || hosts.entry(for: host) != nil ? nil : .returnToHidden
        }
        guard tab.pendingHostingChange != nil, !tab.hasPageCallRunning else { return }
        Task { @MainActor [weak self, weak tab] in
            guard let self, let tab else { return }
            await self.applyPendingHostingChange(of: tab)
        }
    }

    /// Makes the hosting change a commit asked for (`mainFrameCommitted`), when no call into the page runs; while one does,
    /// it stays pending for that call's end. A switch that cannot be made is logged and dropped: the next commit asks
    /// again, and an action with a missing target, an unmet wait or a capped settle on a page that waits on rendering still
    /// goes live on its own.
    func applyPendingHostingChange(of tab: WebKitTab) async {
        guard let change = tab.pendingHostingChange else { return }
        guard self.tab(tab.id) === tab, !tab.isClosed else {
            tab.pendingHostingChange = nil
            return
        }
        guard !tab.hasPageCallRunning else { return }
        tab.pendingHostingChange = nil
        switch change {
        case .goLive(let entry):
            guard tab.hostingMode == .hidden else { return }
            // A switch that cannot be made is logged there.
            _ = await goLiveOnDemand(tab, because: .stallingHost(entry.host), trigger: .load)
        case .returnToHidden:
            guard tab.hostingMode == .live, tab.liveOnDemand != nil else { return }
            if await !returnToHiddenInPlace(tab) { tab.pendingHostingChange = .returnToHidden }
        }
    }

    /// Why a tab live on demand left the session window, in `status`.
    static let backToHiddenReason = "back to hidden: the tab went live on demand, and its page is now on another host that "
        + "is not listed, so it left the session window in place, with no reload; its process will not suspend until a "
        + "switch to hidden replaces its view"

    /// Takes a tab live on demand, and its live popups, out of the session window in place: no navigation, no reload; the
    /// pages report hidden and their timers are throttled again, but they are not suspended (their views were live). False
    /// when a call into one of them runs, so it waits for that call's end (`whileUnblocked` makes it when a call into the
    /// tab or into one of its popups ends); true otherwise (moved, or nothing to move).
    private func returnToHiddenInPlace(_ tab: WebKitTab) async -> Bool {
        let moved = try? await hostingSwitches.serialized { () async throws(EngineError) -> Bool in
            guard self.tab(tab.id) === tab, !tab.isClosed, tab.hostingMode == .live, tab.liveOnDemand != nil else { return true }
            // What the person sees changes only by their own hand (ofs-ml8.3).
            guard !isRevealed else { return true }
            let moving = livePopups(openedFrom: tab) + [tab]
            guard !moving.contains(where: \.hasPageCallRunning) else { return false }
            hostingSwitches.startMoving(moving.map(\.id))
            defer {
                hostingSwitches.finishMoving(moving.map(\.id))
                noteHostingState()
            }
            for page in moving {
                let started = ContinuousClock.now
                page.moveInPlace(to: .hidden)
                let report = HostingSwitchReport(tab: page.id, from: .live, to: .hidden, method: .inPlace, reason: Self.backToHiddenReason,
                                                 willSuspend: false, elapsedMilliseconds: Self.milliseconds(since: started))
                keepAutomaticSwitch(report)
                Self.logSwitch(report, trigger: "live on demand")
            }
            return true
        }
        return moved ?? true
    }
}
