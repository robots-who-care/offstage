import Foundation
import OffstageEngine

/// The `click` tool (ofs-vhe.18; docs/feature-priorities.md section 6): clicks one element and says what the click led to.
/// It replaces browser_click, _check and _uncheck.
///
/// - **Target.** By snapshot ref, by role with an optional name, or by text, exactly one (`TargetArgument`). A role or text
///   target resolves against a new read of the page, which becomes the held read (ofs-vhe.12); more than one match, or
///   none, fails before anything is sent.
/// - **Input.** `BrowserEngine.perform(.click(target))`: the actionability checks wait up to 5 s for the element to be
///   visible, enabled, still and the one a click at its point would reach (ofs-vhe.13), then the input router sends the
///   click by the first route that can (SPI, then script, ofs-vhe.10). The reply's `input:` line names the route, and says
///   so when the page saw untrusted script events.
/// - **Settle.** After the click the tab settles like every action (`SettleAfterAction`, ofs-vhe.15), so a read right
///   after the reply sees what the click led to. The click and the settle run inside one load watch
///   (`watchingNextLoad`), so the reply can say the click loaded a new page, or that the load failed.
/// - **Dialogs** (docs/decisions.md, 2026-12-23, "Agent policies"): confirms and prompts are held by default, and a click
///   that opens one comes back at once with the page paused (`ActionOutcome.openedDialog`); the agent answers with the
///   dialog tool. `acceptDialogs` answers confirms in advance: the click and its settle run inside
///   `answeringDialogs(.acceptDialogs)`, so a confirm raised in reaction to the click, also from a timer during the
///   settle, is accepted and reported as answered in advance. The scope covers the tab while it is open (a confirm the page
///   raises on its own meanwhile too), not popups, and nothing after the reply. Prompts stay held: they need text.
/// - **Reply.** Offstage's outcome line (the ref clicked, and what the page did next), `pageChanged` (the address or title
///   changed, a load ran, or the page's text differs from before the click; left out when the page is paused and its
///   text cannot be read), the `input:` line, the resolved target and the actionability wait when there was one, the
///   settle line, then the clipboard writes the click caused (`withClipboardWrites`, before the page notices) and the
///   session's page notices. Page text (the resolved element's role and name, a failed load's error, the URL and title)
///   goes only in the untrusted block.
/// - **Failures.** An ambiguous or unmatched target (`TargetArgument.failureReply`), an element that never became
///   actionable or was refused (`ActionabilityReply.failureReply`), anything else with its recovery hint
///   (`EngineToolCall.message`). A failed click sent nothing a later call must account for, so it is not settled.
public struct ClickTool: ToolRunning {
    /// How long the click itself may take: resolving a role or text target, the actionability wait (at most
    /// `ActionabilityLoop.defaultCap`, 5 s, plus the last pass's stable check, about 1 s with the timer lease and 3.25 s
    /// without it) and the input route. The settle after it comes on top (`SettleAfterAction.longestWait`).
    public static let timeout: Duration = .seconds(10)
    /// How long each read of the page's text that decides `pageChanged` may take; one before the click and, when the
    /// address and title stayed, one after.
    static let textReadTimeout: Duration = .seconds(5)

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let timeout: Duration

    public init(engine: any BrowserEngine, tabs: any TabResolving, timeout: Duration = ClickTool.timeout) {
        self.engine = engine
        self.tabs = tabs
        self.timeout = timeout
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let arguments = ToolArguments(call.arguments)
        // Checked before the tab is resolved: a bad request takes no page notices.
        guard let target = try TargetArgument.parse(call.arguments) else {
            throw EngineError.invalidRequest("give the element as ref (from a snapshot read), as role with an optional name, or as text")
        }
        let acceptingDialogs = try arguments.bool("acceptDialogs") ?? false
        let tab = try await tabs.resolveTab(for: call.caller, requested: arguments.string("tab"))
        let reply: ToolReply
        do {
            reply = try await click(target, acceptingDialogs: acceptingDialogs, on: tab)
        } catch {
            reply = Self.failureReply(for: error)
        }
        // Dialogs held or answered in advance, alerts accepted, permissions refused and clipboard writes no outcome
        // carried (ofs-vhe.17, ofs-vhe.32).
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Clicking

    /// What the click led to: the engine's outcome, the settle after it (nil when the click opened a dialog that pauses
    /// the page, so there is nothing to wait for) and the first main-frame load that began meanwhile.
    struct Clicked: Sendable, Equatable {
        var outcome: ActionOutcome
        var settle: Result<SettleOutcome, EngineError>?
        var load: MainFrameLoad
    }

    private func click(_ target: ElementTarget, acceptingDialogs: Bool, on tab: TabTarget) async throws(EngineError) -> ToolReply {
        // The tab before the click, for `pageChanged` and the tabs the page opens. Neither read can stop the click: one
        // that fails (a held dialog, a blank tab) leaves the change to the address and title alone.
        let tabsBefore = (try? await engine.tabs(in: tab.session)) ?? []
        let summaryBefore = tabsBefore.first { $0.tab == tab.tab }
        var textBefore: String?
        if summaryBefore?.url != nil { textBefore = try? await engine.read(tab.tab, as: .text, timeout: Self.textReadTimeout).body }
        let engine = self.engine, timeout = self.timeout
        let clicked: Clicked
        if acceptingDialogs {
            // The click and its settle inside the scope: a confirm the page raises after the click returns (a handler's
            // await, a timer) is still covered while the page settles.
            clicked = try await engine.answeringDialogs(.acceptDialogs, in: tab.tab) { () async throws(EngineError) -> Clicked in
                try await Self.clickAndSettle(target, in: tab.tab, using: engine, timeout: timeout)
            }
        } else {
            clicked = try await Self.clickAndSettle(target, in: tab.tab, using: engine, timeout: timeout)
        }
        // The click went through: a session gone by now reads as a closed tab, not as a failed call.
        let tabsAfter = try? await engine.tabs(in: tab.session)
        let after = tabsAfter?.first { $0.tab == tab.tab }
        var pageChanged = Self.pageChanged(before: summaryBefore, after: after, load: clicked.load)
        // Same address and title: the text decides, unless a dialog pauses the page and it cannot be read.
        if pageChanged == nil, let textBefore, Self.pausingDialog(clicked) == nil,
           let textAfter = try? await engine.read(tab.tab, as: .text, timeout: Self.textReadTimeout).body {
            pageChanged = textAfter != textBefore
        }
        let opened = (tabsAfter ?? []).filter { summary in !tabsBefore.contains { $0.tab == summary.tab } }.map(\.tab)
        return Self.reply(for: clicked, target: target, tab: tab.tab, acceptingDialogs: acceptingDialogs,
                          after: after, pageChanged: pageChanged, newTabs: opened)
    }

    /// The click, then (unless it opened a dialog that pauses the page) the settle, inside one load watch.
    static func clickAndSettle(_ target: ElementTarget, in tab: TabID, using engine: any BrowserEngine,
                               timeout: Duration) async throws(EngineError) -> Clicked {
        let watched = try await engine.watchingNextLoad(in: tab) { () async throws(EngineError) -> Clicked in
            let outcome = try await engine.perform(.click(target), in: tab, timeout: timeout)
            // The page is paused until the dialog is answered: a settle would end at once on it.
            guard outcome.openedDialog == nil else { return Clicked(outcome: outcome, settle: nil, load: .none) }
            return Clicked(outcome: outcome, settle: await SettleAfterAction.wait(in: tab, using: engine), load: .none)
        }
        var clicked = watched.value
        clicked.load = watched.load
        return clicked
    }

    // MARK: Change detection

    /// Whether the click changed the page, as far as the tab list and the load watch tell: true for a closed tab, a load
    /// that arrived, or a new address or title; nil when only the page's text can tell.
    static func pageChanged(before: TabSummary?, after: TabSummary?, load: MainFrameLoad) -> Bool? {
        guard let after else { return true }
        if case .loaded = load { return true }
        if let before, before.url != after.url || before.title != after.title { return true }
        return nil
    }

    /// The dialog that paused the page during the click or its settle, if any.
    static func pausingDialog(_ clicked: Clicked) -> PageDialog? {
        if let dialog = clicked.outcome.openedDialog { return dialog }
        if case .success(let settle)? = clicked.settle, case .heldDialog(let dialog)? = settle.reason { return dialog }
        return nil
    }

    // MARK: Reply

    static func reply(for clicked: Clicked, target: ElementTarget, tab: TabID, acceptingDialogs: Bool,
                      after: TabSummary?, pageChanged: Bool?, newTabs: [TabID]) -> ToolReply {
        let outcome = clicked.outcome
        var parts = [opening(outcome, target: target)]
        var body: [String] = []
        if let resolved = outcome.resolvedTarget { body.append("clicked: " + TargetArgument.elementLine(resolved.element)) }
        let paused = pausingDialog(clicked)
        if after == nil {
            parts.append("The tab then closed.")
        } else {
            switch clicked.load {
            case .none:
                break
            case .pending:
                parts.append("The page then began to load a new page, which had not arrived when the wait ended.")
            case .loaded(let navigation):
                parts.append("The page then loaded a new page.")
                if !navigation.redirectedFrom.isEmpty {
                    let count = navigation.redirectedFrom.count
                    parts.append("Followed \(count) redirect\(count == 1 ? "" : "s").")
                }
                if navigation.isStillLoading { parts.append("It is usable but was still loading when the wait ended.") }
            case .failed(let error):
                // A load error names its address, which the page chose: in the page block only.
                parts.append("The page then tried to load a new page, which failed; the error is in the page block.")
                body.append("load error: \(error.description)")
            }
            if let paused {
                let place = paused.tab == tab ? "" : " on tab \(paused.tab)"
                parts.append("The page then opened a \(paused.kind.rawValue) (dialog \(paused.id)\(place)), which pauses it until it is answered.")
                if acceptingDialogs && paused.kind == .prompt {
                    parts.append("acceptDialogs accepts confirms only: a prompt needs text, so answer it with the dialog tool.")
                }
            }
        }
        var details: [String] = []
        if let resolved = outcome.resolvedTarget { details += TargetArgument.resolvedDetails(resolved) }
        if let waited = ActionabilityReply.waitedDetail(outcome) { details.append(waited) }
        if !newTabs.isEmpty {
            let listed = newTabs.map(\.rawValue).joined(separator: ", ")
            details.append("new tab\(newTabs.count == 1 ? "" : "s"): \(listed), opened by the page during the click; "
                + "the current tab stays this one: select \(newTabs.count == 1 ? "it" : "one") with tabs to act on it")
        }
        var page: PageContent?
        if let after {
            page = PageContent(url: after.url?.absoluteString, title: after.title?.isEmpty == false ? after.title : nil)
        }
        if !body.isEmpty {
            page = page ?? PageContent()
            page?.body = body.joined(separator: "\n")
        }
        var reply = ToolReply(outcome: parts.joined(separator: " "), pageChanged: pageChanged, page: page, details: details)
            .withInput(from: outcome)
        // The outcome line already says when the tab closed or a dialog paused the page.
        if let settle = clicked.settle, after != nil, paused == nil { reply = reply.withSettle(settle) }
        return reply.withClipboardWrites(from: outcome)
    }

    /// "Clicked the element at ref 212.", or "Clicked the element." when the ref does not look like one of the engine's.
    static func opening(_ outcome: ActionOutcome, target: ElementTarget) -> String {
        var ref = outcome.resolvedTarget?.ref
        if ref == nil, case .ref(let given) = target { ref = given }
        guard let ref, TargetArgument.isRefShaped(ref) else { return "Clicked the element." }
        return "Clicked the element at ref \(ref)."
    }

    /// The reply for a click that failed: an ambiguous or unmatched target, an element that did not become actionable or
    /// was refused, or any other engine error with its recovery hint. The caller adds the page notices.
    static func failureReply(for error: EngineError) -> ToolReply {
        TargetArgument.failureReply(for: error)
            ?? ActionabilityReply.failureReply(for: error)
            ?? .failure(EngineToolCall.message(for: error))
    }
}
