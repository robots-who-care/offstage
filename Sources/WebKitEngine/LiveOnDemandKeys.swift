import Foundation
import OffstageEngine
import SPIGuard

// Going live on demand for a key hidden pages cannot receive (ofs-cmq; docs/architecture.md, "Going live on demand" and
// "The press tool").
//
// WebKit's key press, the only key route of a tab hosted hidden, has no spelling for Home, End, PageUp or PageDown: it
// types their letters (measured, ofs-pn5, `KeyPress.keyPressSpellings`). The NSEvent route presses them, one trusted
// keydown and keyup each, but only on a tab hosted live. So a press of one of them, alone or with modifiers
// (`KeyPress.liveOnDemandKey`), on a hidden tab first makes the tab live in place through the same path as every other
// cause of going live on demand (`goLiveOnDemand`, the hosting switch's in-place `makeLive`): the same view moves into the
// session's window, parked at (-30000, -30000) at alpha 0, click-through, never key or main, the app never activated, and
// the page is never loaded again for it. The key then goes by the input router as on any live tab: the SPI route rules it
// out up front and the NSEvent route sends it to the page's focus. The switch is kept for `status` with the cause `key`
// and the trigger `press`, the session's next reply says the tab went live and why (`PageNotice.wentLive`), and the tab's
// later life is that of every tab live on demand (`LiveOnDemandMark`): it stays live while its pages are on that host, and
// goes back to hidden in place when it loads a page on another host that is not listed.
//
// The tab stays hidden, with the reason and nothing sent, when going live on demand is off (the dev tools and the
// engine's own measurements), the session's input is pinned to a route other than NSEvent (the SPI route has no such key
// and the script route presses no keys), a session window is shown to the person (the NSEvent route injects nothing then),
// or the switch is refused (a call running in another live page of the session). While the person has this session's own
// window open the press waits for the hand-back as every action does (the human lease), then is refused `humanActive`.

/// The fixed words of going live on demand for a key (ofs-cmq).
enum LiveOnDemandKeys {
    /// What follows the key in the switch's reason (`status`, the log): `Home is a key hidden pages cannot receive: ...`.
    static let keyHiddenPagesCannotReceive = "a key hidden pages cannot receive: WebKit's key press, a hidden tab's only key "
        + "route, has no Home, End, PageUp or PageDown, so it goes by NSEvent on a live tab"

    /// Why a session pinned to `route` keeps the tab hidden for such a key; nil for the NSEvent route, which presses it.
    static func pinnedRouteReason(_ route: ActionRoute) -> String? {
        switch route {
        case .nsevent: nil
        case .spi: "this session's input is pinned to the SPI route, whose key press has no such key"
        case .script, .scriptEditing: "this session's input is pinned to the script route, which presses no keys"
        }
    }
}

extension WebKitEngine: LiveKeyHostingControl {
    public func goLive(forKey key: KeyPress, in tab: TabID) async throws(EngineError) -> String? {
        let (session, target) = try lookup(tab)
        return try await session.goLiveForKey(key, in: target)
    }
}

extension WebKitSession {
    /// Makes the hidden `tab` live in place so it can take `key`, a press of a key hidden pages cannot receive
    /// (`KeyPress.liveOnDemandKey`); see the file's notes. Sends the page nothing. Nil when the tab can take the key now
    /// (it was live, or went live for it), else why it stays hidden, in Offstage's words. Throws `humanActive` when the
    /// person still has this session's window open after the human lease's brief wait, `blockedByDialog` while a dialog
    /// pauses the page (the press would fail on it anyway), and `unknownTab` for a tab that closed.
    func goLiveForKey(_ key: KeyPress, in tab: WebKitTab) async throws(EngineError) -> String? {
        guard tab.hostingMode == .hidden else { return nil }
        guard key.liveOnDemandKey != nil else {
            return "Offstage makes a tab live for a key only for Home, End, PageUp and PageDown, alone or with modifiers"
        }
        guard liveOnDemand != nil else { return "going live on demand is off" }
        if case .only(let route) = tab.inputRouter.mode, let pinned = LiveOnDemandKeys.pinnedRouteReason(route) { return pinned }
        guard tab.inputRouter.drivers.contains(where: { $0.route == .nsevent }) else { return "this session has no NSEvent input route" }
        // An action waits for the person to hand the page back (the human lease); so does the switch this action needs.
        if await isHeldByPersonAfterLease() { throw .humanActive }
        guard self.tab(tab.id) === tab, !tab.isClosed else { throw .unknownTab(tab.id) }
        if let dialog = blockingDialog(for: tab) { throw .blockedByDialog(dialog) }
        guard tab.hostingMode == .hidden else { return nil }
        // The NSEvent route injects nothing while any session window is shown to the person, so going live would not help.
        let revealed = InjectionScope.revealedCount
        if revealed > 0 { return InjectionScope.Refusal.sessionRevealed(count: revealed).description }
        return await goLiveOnDemand(tab, because: .key(key.keys), trigger: .press)
    }

    /// For a press that reaches the engine with no press tool before it (the engine's own callers, the tests): a press of
    /// a key hidden pages cannot receive on a hidden tab goes live first (`goLiveForKey`), as the press tool has it do. A
    /// press at a WebKit node id is the SPI route's alone and is left to it. When the tab stays hidden and no route is left
    /// for the press, the no-route error is thrown here, nothing sent, ending with why the tab was not made live.
    func goLiveForPress(_ action: PageAction, in tab: WebKitTab) async throws(EngineError) {
        guard liveOnDemand != nil, tab.hostingMode == .hidden, case .press(let keys, let target) = action,
              let key = KeyPress.parse(keys), key.liveOnDemandKey != nil else { return }
        if case .node? = target { return }
        guard let why = try await goLiveForKey(key, in: tab) else { return }
        let plan = tab.inputRouter.plan(for: action, textExtractionEnabled: tab.isTextExtractionEnabled, hostWindow: tab.hostWindow,
                                        features: SPIFeatures.of(tab.webView))
        guard plan.drivers.isEmpty else { return }
        let error = InputRouter.noRoute(for: action, ruledOut: plan.ruledOut)
        guard case .capabilityUnavailable(let detail, let gap) = error else { throw error }
        throw .capabilityUnavailable(detail + "; Offstage did not make the tab live for it: " + why, gap: gap)
    }
}
