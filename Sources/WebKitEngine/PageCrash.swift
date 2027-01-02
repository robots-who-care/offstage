import Foundation
import os
import OffstageEngine
import WebKit

/// What a tab kept when its page process ended on its own (ofs-3jg.13): the history state WebKit still held (back and forward
/// and saved form state) and the address, for the reload the next call makes.
struct PageCrash: Equatable {
    /// `WKWebView.interactionState` read as the process ended; nil when WebKit gave none (the tab had no page).
    var history: Data?
    var url: URL?
    var at: ContinuousClock.Instant
    /// A main-frame load had begun and not committed when the process ended: `history` then carries that load, which the
    /// recovery does not load again (`WebKitSession.recoverCrashedTabs`).
    var hadUncommittedLoad = false
}

extension WebKitTab {
    /// `webViewWebContentProcessDidTerminate`: the page's process ended and Offstage did not end it. Offstage's own endings
    /// (a hard unload, tier 2 or 3, a close) detach the tab's delegates first, so they never arrive here; a closed tab is
    /// ignored all the same. The address kept is the committed document's (`committedURL`), read before the tracker forgets
    /// the load: a load that had not committed (a server that never answered) is not the page to reload.
    func noteProcessEndedOnItsOwn() {
        guard !isClosed else { return }
        crashCount += 1
        crash = PageCrash(history: webView.interactionState as? Data, url: committedURL, at: .now, hadUncommittedLoad: hasUncommittedLoad)
        WebContentCrashTally.note()
        PageCrashLog.logger.notice("""
            tab \(self.id.rawValue, privacy: .public): the page's process ended on its own (crash or memory pressure); \
            \(self.crash?.history == nil ? "no history state kept" : "history state kept", privacy: .public)
            """)
    }
}

enum PageCrashLog {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "crash")

    /// The kind of failure a call reports when its page's process ended (`WebKitSession.whileUnblocked`'s `failsAs`): the
    /// kind the call's own failures have, so a navigation still fails as a navigation.
    enum CallKind: Sendable {
        /// A call that loads a page (`navigate`, the read-only switch's reload). It may run on a tab whose process ended,
        /// since its load starts a new one.
        case navigation
        /// Input to the page: an action, a fill, the target an action resolves.
        case action
        /// Everything else that needs the page: a script, a read, a wait, a screenshot.
        case script

        func engineError(_ message: String) -> EngineError {
            switch self {
            case .navigation: .navigationFailed(message)
            case .action: .actionFailed(message)
            case .script: .scriptFailed(message)
            }
        }
    }

    /// What a call is told when its page's process ended (an error, not a timeout): while it ran (`inFlight`), or before it
    /// reached the page (the tab was still marked, so nothing ran). In a session the person has revealed the page is in their
    /// window, which Offstage does not load a page in under them, so the words say who reloads it.
    static func message(inFlight: Bool, revealed: Bool) -> String {
        let when = inFlight ? "while this call ran, so the call did not finish" : "before this call reached the page, so nothing ran"
        let reload = revealed
            ? "the page is in the person's window, which shows it blank until they reload it there (the window's Reload), and "
                + "Offstage reloads it on the first call after they hand the page back or close the window"
            : "Offstage reloads the page on the next call"
        return "the page's process ended (a crash, or the system reclaiming its memory) \(when); \(reload); unsaved page state "
            + "is lost"
    }

    /// `message` for a call that was running in a session the person has not revealed.
    static let inFlightMessage = message(inFlight: true, revealed: false)

    /// The error a call gets when its page's process ended while it ran: the failures a dead page makes (WebKit's
    /// terminated-process error, its odd result-type error for a script, a timeout, a load or an action that never
    /// finished) become one that names the crash, in the call's own kind. A call refused because the process had already
    /// ended keeps its words (nothing ran). Refusals and the agent's own errors stay.
    static func crashError(replacing error: EngineError, as kind: CallKind, revealed: Bool) -> EngineError {
        switch error {
        case .navigationFailed(let said), .actionFailed(let said), .scriptFailed(let said):
            said == message(inFlight: false, revealed: revealed) ? error : kind.engineError(message(inFlight: true, revealed: revealed))
        case .timedOut, .pageKeptNavigating, .scriptKeptNavigating:
            kind.engineError(message(inFlight: true, revealed: revealed))
        default: error
        }
    }

    /// The error for a call that reached a tab still marked as crashed (`WebKitTab.crash`): nothing is sent to a page whose
    /// process is gone.
    static func refusal(as kind: CallKind, revealed: Bool) -> EngineError {
        kind.engineError(message(inFlight: false, revealed: revealed))
    }

    /// Whether WebKit ended a call because the page's process ended.
    static func isTermination(_ error: any Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == WKErrorDomain && nsError.code == WKError.Code.webContentProcessTerminated.rawValue
    }
}
