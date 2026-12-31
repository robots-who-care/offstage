import Foundation
import OffstageEngine
import os
import WebKit

// Agent script calls that outlive their timeout (ofs-zrb; docs/architecture.md, "The evaluate tool", "An abandoned call").
//
// WebKit keeps a `callAsyncJavaScript` call open until the promise the wrapped function returns settles, and an open call
// keeps the page's web content process in the foreground: a hidden page whose script awaited a promise held in a global
// was never suspended again (measured at ofs-5uz.23). Offstage's timeout only stops waiting. So when `evaluate` gives up,
// Offstage runs the call's end in the page (`AgentScript.runner`, `AgentScript.endSource`): the wrapper's promise settles,
// WebKit completes the call and the process is free to go to the background and be suspended. The script itself goes on.
//
// The end needs the page's main thread. A page that cannot run it (busy in a long script, or a page-world call whose page
// broke the end's globals, or a call whose document was replaced while something kept the old one alive) keeps the call
// open; for a hidden tab, `abandonedCallGrace` after the timeout, the session replaces the view as the hosting switch
// does (same store, configuration, tab id, history and scroll), with every refusal of that path applied, and records it
// as a hosting switch. A refusal, and a live tab (whose view is kept), are recorded too, with the reason.

/// One agent script call (`evaluate`), from the moment it is sent: its end's id and key, and what became of it after
/// Offstage gave up on it.
@MainActor
final class AgentScriptCall {
    /// How WebKit answered the call.
    enum Answer: String, Sendable {
        /// The end ran (`[2]`): the wrapper's promise settled because Offstage ended it.
        case ended
        /// The script returned, or threw inside the wrapper.
        case finished
        /// WebKit failed the call: its promise was collected, the page went away, or another error.
        case failed
    }

    /// Why Offstage gave up on the call (`abandon(_:because:)`).
    enum Abandonment: Sendable, Equatable {
        /// The evaluate's time limit ran out.
        case timeout
        /// A repeatable evaluate ended with the call open: the page's navigation cut the run off.
        case navigation
    }

    let id = AgentScript.newEndToken()
    let key = AgentScript.newEndToken()
    let world: ScriptWorld
    /// The view the call ran in. A replacement drops it, and WebKit then has no call to keep open.
    private(set) weak var view: WKWebView?
    let started = ContinuousClock.now
    private(set) var abandonedAt: ContinuousClock.Instant?
    private(set) var abandonment: Abandonment?
    private(set) var endSentAt: ContinuousClock.Instant?
    /// What the end found when it ran: true when it found the call's end and called it.
    private(set) var endFound: Bool?
    private(set) var endAnsweredAt: ContinuousClock.Instant?
    private(set) var answeredAt: ContinuousClock.Instant?
    private(set) var answer: Answer?

    init(world: ScriptWorld, view: WKWebView) {
        self.world = world
        self.view = view
    }

    /// WebKit still holds the call: it has not answered and its view is alive.
    var isOpen: Bool { answeredAt == nil && view != nil }

    func abandoned(because reason: Abandonment) {
        abandonedAt = .now
        abandonment = reason
    }

    func endSent() { endSentAt = .now }

    func endAnswered(found: Bool) {
        endFound = found
        endAnsweredAt = .now
    }

    func answered(_ result: Result<Any, any Error>) {
        guard answeredAt == nil else { return }
        answeredAt = .now
        switch result {
        case .success(let reply):
            answer = ((reply as? [Any])?.first as? NSNumber)?.intValue == 2 ? .ended : .finished
        case .failure:
            answer = .failed
        }
    }

    /// How long after the timeout WebKit answered; nil while it has not, or for a call that did not time out.
    var answeredAfterTimeout: Duration? {
        guard let abandonedAt, let answeredAt else { return nil }
        return abandonedAt.duration(to: answeredAt)
    }
}

enum AbandonedCallLog {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "abandoned-call")
}

extension WebKitSession {
    /// The default grace: how long after its timeout an abandoned call may hold a hidden page's process before the
    /// fallback replaces the view.
    static let defaultAbandonedCallGrace: Duration = .seconds(10)

    /// The most automatic switches the session keeps for `status`.
    static let maximumAutomaticSwitches = 10

    /// `tab` gave up on `call` at its timeout: runs the call's end in the page, counted as a call into the page by the
    /// clipboard capture (in the page's world the end runs page code, with the gesture every `callAsyncJavaScript` call
    /// carries), and checks again after the grace.
    func scriptCallAbandoned(_ call: AgentScriptCall, on tab: WebKitTab) {
        let clipboardCall = clipboard.beginCall()
        let once = OnceFlag()
        let endClipboardCall: @MainActor () -> Void = { [weak self] in
            guard once.claim() else { return }
            self?.clipboard.endCall(clipboardCall)
        }
        tab.sendEnd(for: call, answered: endClipboardCall)
        let grace = abandonedCallGrace
        Task { @MainActor [weak self, weak tab] in
            try? await Task.sleep(for: grace, tolerance: .milliseconds(100))
            // A page still busy when the grace ends counts as a writer no longer; an end it runs later gives a gesture the
            // capture does not see, so a write then is dropped, not given to anyone.
            endClipboardCall()
            guard let self, let tab else { return }
            await self.replaceViewHeldOpen(by: call, on: tab)
        }
    }

    /// The fallback, tried once per call: when `call` is still open and its view is still the tab's, a hidden tab's view
    /// is replaced as the hosting switch replaces one (`replacementRefusal`, then `replaceView`, with every refusal); a
    /// live tab is left alone (its view is live, so it would not be suspended either way). Either way the outcome is
    /// recorded as a hosting switch (`automaticSwitches`, the hosting log): `replaced`, or `unchanged` with the refusal or
    /// the live hosting as its reason, so `status` says why the page is still awake. A replacement queues a
    /// `pageReloaded` notice for the next reply. A call kept open stays open until it ends or its view is replaced
    /// otherwise (a live tab's switch back to hidden replaces it unless refused).
    @discardableResult
    func replaceViewHeldOpen(by call: AgentScriptCall, on tab: WebKitTab) async -> HostingSwitchReport? {
        guard call.isOpen, call.view === tab.webView, self.tab(tab.id) === tab, !tab.isClosed else { return nil }
        let grace = abandonedCallGrace.components
        let held = Int((Double(grace.seconds) + Double(grace.attoseconds) / 1e18).rounded())
        let afterNavigation = call.abandonment == .navigation
        let cause = afterNavigation
            ? "a script call left open by a navigation still held the page's process awake \(held) s after the evaluate ended"
            : "a script call that timed out still held the page's process awake \(held) s after its timeout"
        let report = try? await hostingSwitches.serialized { () async throws(EngineError) -> HostingSwitchReport? in
            // Checked again: the call may have ended, or the tab moved, while an earlier switch ran.
            guard call.isOpen, call.view === tab.webView, self.tab(tab.id) === tab, !tab.isClosed else { return nil }
            guard tab.hostingMode == .hidden else {
                // Checked inside the queue, so a switch to hidden that was running has finished and replaced the view
                // (the guard above then returned) or kept it.
                return HostingSwitchReport(tab: tab.id, from: tab.hostingMode, to: tab.hostingMode, method: .unchanged,
                                           reason: "\(cause); not replaced: the tab is live, and a live view is not replaced "
                                               + "for a call (a live page is not suspended either way); the call stays open until "
                                               + "it ends or the view is replaced, as a switch back to hidden does unless refused",
                                           willSuspend: false, elapsedMilliseconds: 0)
            }
            let started = ContinuousClock.now
            hostingSwitches.startMoving([tab.id])
            defer {
                hostingSwitches.finishMoving([tab.id])
                noteHostingState()
            }
            let baseline = ReplacementBaseline(tab)
            var refusal = await replacementRefusal(for: tab)
            var replacement: ViewReplacement?
            if refusal == nil {
                do throws(EngineError) {
                    let ended: @MainActor () -> String? = { call.isOpen ? nil : "the call ended" }
                    switch try await replaceView(of: tab, hosting: .hidden, checkedAgainst: baseline, alsoRefusing: ended) {
                    case .replaced(let done): replacement = done
                    case .refused(let late): refusal = late
                    }
                } catch {
                    refusal = "a replacement view could not be made (\(error.description))"
                }
            }
            let elapsed = Self.milliseconds(since: started)
            guard let replacement else {
                // The end came after all (a page busy past the grace runs it once it is free): nothing to record.
                guard call.isOpen else {
                    AbandonedCallLog.logger.notice("""
                        the timed-out script call on tab \(tab.id.rawValue, privacy: .public) ended while the fallback \
                        checked the page; its view is kept
                        """)
                    return nil
                }
                return HostingSwitchReport(tab: tab.id, from: .hidden, to: .hidden, method: .unchanged,
                                           reason: "\(cause); not replaced, so the page will not be suspended until the call ends: \(refusal ?? "-")",
                                           willSuspend: false, elapsedMilliseconds: elapsed)
            }
            let problem = replacement.problem.map { "; \($0)" } ?? ""
            return HostingSwitchReport(tab: tab.id, from: .hidden, to: .hidden, method: .replaced,
                                       reason: "\(cause), so its view was replaced and the page restored\(problem)",
                                       restoreNavigations: replacement.restoreNavigations,
                                       scrollX: replacement.scroll.map { Double($0.x) }, scrollY: replacement.scroll.map { Double($0.y) },
                                       scrollRestored: replacement.scrollRestored, willSuspend: !tab.isClosed,
                                       elapsedMilliseconds: elapsed)
        }
        guard let report else { return nil }
        recordAutomaticSwitch(report)
        if report.method == HostingSwitchReport.Method.replaced {
            record(.pageReloaded(tab: tab.id, cause: afterNavigation ? .scriptCallLeftByNavigation(secondsAfterEnd: held)
                                                                     : .abandonedScriptCall(secondsAfterTimeout: held)))
        }
        return report
    }

    /// Keeps `report` for `status` (the newest `maximumAutomaticSwitches`) and logs it as every hosting switch is logged,
    /// naming the abandoned call as what made the engine switch.
    func recordAutomaticSwitch(_ report: HostingSwitchReport) {
        keepAutomaticSwitch(report)
        Self.logSwitch(report, trigger: "abandoned call")
    }

    /// Keeps `report` for `status` only, for a switch `switchHosting` made and logged itself (a screenshot that needed the
    /// page to render, ofs-5uz.11).
    func keepAutomaticSwitch(_ report: HostingSwitchReport) {
        automaticSwitches.append(report)
        if automaticSwitches.count > Self.maximumAutomaticSwitches {
            automaticSwitches.removeFirst(automaticSwitches.count - Self.maximumAutomaticSwitches)
        }
    }
}

/// True once: for a cleanup that two paths may run.
@MainActor
private final class OnceFlag {
    private var claimed = false

    func claim() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
