import Foundation
import OffstageEngine
import WebKit

extension WebKitSession {
    /// How long turning read-only on waits for each tab's reload.
    static let readOnlyReloadWait: Duration = .seconds(15)

    /// Turns read-only on (ofs-5uz.32, `ReadOnlyMode`): the layers go on every open view, then each loaded tab, oldest
    /// first, gets a view built with every layer (a hidden tab the hosting switch can replace: the same address, its history
    /// restored) or is loaded again, so the sockets, workers and APIs its page opened before end. A page that came from a
    /// form POST is kept: loading it again would send the form again, which read-only refuses. A tab in the person's window
    /// is kept as well (the person's page is never reloaded under them); the layers apply from its next load.
    func turnOnReadOnly(at now: Date = Date()) async -> ReadOnlyChange {
        guard !readOnly.isOn else { return ReadOnlyChange(wasAlreadyOn: true, layers: readOnly.layers) }
        await readOnly.turnOn(at: now)
        for tab in tabs { readOnly.apply(to: tab.webView) }
        var changes: [ReadOnlyTabChange] = []
        for tab in tabs { changes.append(await refreshForReadOnly(tab)) }
        return ReadOnlyChange(wasAlreadyOn: false, layers: readOnly.layers, tabs: changes)
    }

    /// Turns read-only off: the handler, the rule list and the flags come off every open view. Nothing is loaded again.
    func turnOffReadOnly() {
        guard readOnly.isOn else { return }
        for tab in tabs { readOnly.remove(from: tab.webView) }
        readOnly.turnOff()
    }

    private func refreshForReadOnly(_ tab: WebKitTab) async -> ReadOnlyTabChange {
        guard self.tab(tab.id) === tab, !tab.isClosed else { return .kept(tab.id, reason: "the tab closed") }
        guard tab.webView.url != nil, tab.webView.backForwardList.currentItem != nil else { return .blank(tab.id) }
        if tab.currentPageCameFromFormSubmission {
            return .kept(tab.id, reason: "its page came from a form submission (POST), and loading it again would send the form "
                + "again, which read-only refuses; what the page opened before stays open until it loads another page")
        }
        if isRevealed {
            return .kept(tab.id, reason: "the person is using this session's pages in a window, and Offstage does not reload "
                + "their page; the layers apply from its next load")
        }
        if tab.hostingMode == .hidden, await replaceForReadOnly(tab) { return .replaced(tab.id) }
        do throws(EngineError) {
            _ = try await whileUnblocked(tab, failsAs: .navigation) { () async throws(EngineError) in
                try await tab.navigate(to: .reload, timeout: Self.readOnlyReloadWait)
            }
            return .reloaded(tab.id)
        } catch .timedOut {
            return .reloaded(tab.id)
        } catch {
            return .kept(tab.id, reason: "loading it again failed (\(error.description)); the layers apply from its next load")
        }
    }

    /// Replaces a hidden tab's view through the hosting switch's path, as the abandoned-call fallback does
    /// (`AbandonedCalls.swift`). False when the switch refuses (a popup, popups open, a held dialog, a fill lock, a form
    /// submission in its history, unsaved input, ...): the tab is loaded again instead.
    private func replaceForReadOnly(_ tab: WebKitTab) async -> Bool {
        let replaced = try? await hostingSwitches.serialized { () async throws(EngineError) -> Bool in
            guard self.tab(tab.id) === tab, !tab.isClosed, tab.hostingMode == .hidden else { return false }
            hostingSwitches.startMoving([tab.id])
            defer {
                hostingSwitches.finishMoving([tab.id])
                noteHostingState()
            }
            let baseline = ReplacementBaseline(tab)
            guard await replacementRefusal(for: tab) == nil else { return false }
            switch try await replaceView(of: tab, hosting: .hidden, checkedAgainst: baseline) {
            case .replaced: return true
            case .refused: return false
            }
        }
        return replaced == true
    }
}

extension WebKitEngine: SessionReadOnlyControl {
    public func turnOnReadOnly(in session: SessionID) async throws(EngineError) -> ReadOnlyChange {
        try await self.session(session).turnOnReadOnly()
    }

    public func turnOffReadOnly(in session: SessionID) async throws(EngineError) {
        try self.session(session).turnOffReadOnly()
    }

    public func readOnlyState(of session: SessionID) async throws(EngineError) -> ReadOnlyState? {
        try self.session(session).readOnly.state
    }
}
