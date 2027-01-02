import Foundation
import OffstageEngine

/// The `dialog` tool (ofs-vhe.27): answers the
/// confirm or prompt held on a tab (page policies, ofs-vhe.17) and reports what the page did next.
///
/// It answers the tab's oldest held dialog, then settles like every action (`SettleAfterAction`,
/// ofs-vhe.15): the page's load done, no request in flight and the DOM quiet for 500 ms, capped at
/// 10 s. The answer and the settle run inside `BrowserEngine.watchingNextLoad`, so the reply can say
/// whether the answer loaded a new page, and whether that load failed: a load that begins at once, a
/// page that fetches before it navigates (the fetch holds the settle until the load begins), and a
/// page paused in its own load handler (the settle waits for that load to finish, though it is not a
/// load the answer started). Another dialog the page opens, or the tab closing, ends the wait at once.
///
/// The reply: Offstage's outcome line (what the page did next), `pageChanged` when the answer
/// changed the address or title or loaded a page, the settle line, the answered dialog's line
/// (`PageNoticeText.answered`), the page's URL and title in the untrusted block with the dialog's
/// message, then the session's page notices. `pageChanged` is left out when no load ran and the
/// address and title stayed: the page was paused, so its content before the answer could not be
/// read, and an unchanged address says nothing about the rest of the page.
///
/// `prompt_text` may be sensitive (a page can prompt for anything): no reply, log or file quotes it;
/// the answered line gives only its length, and the relay's trace writes only its length too
/// (`HelperRelay.TraceRedaction`).
public struct DialogTool: ToolRunning {
    private let engine: any BrowserEngine
    private let tabs: any TabResolving

    public init(engine: any BrowserEngine, tabs: any TabResolving) {
        self.engine = engine
        self.tabs = tabs
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let arguments = ToolArguments(call.arguments)
        let answer = try Self.answer(from: arguments)
        let tab = try await tabs.resolveTab(for: call.caller, requested: arguments.string("tab"))
        let reply: ToolReply
        do {
            reply = try await respond(with: answer, on: tab)
        } catch {
            reply = EngineToolCall.failureReply(for: error)
        }
        // Dialogs still open (another one the page raised, ones on other tabs), alerts accepted and
        // permissions refused since the last reply (ofs-vhe.17).
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Answering

    /// What the answer led to: the answered dialog, the settle after it, and the first main-frame load
    /// that began meanwhile.
    struct Answered: Sendable, Equatable {
        var dialog: PageDialog
        var settle: Result<SettleOutcome, EngineError>
        var load: MainFrameLoad
    }

    private func respond(with answer: DialogAnswer, on tab: TabTarget) async throws(EngineError) -> ToolReply {
        guard let oldest = try await engine.openDialogs(in: tab.tab).first else { return Self.nothingHeld }
        if case .accept(promptText: .some) = answer, oldest.kind != .prompt {
            return .failure("prompt_text is only for a prompt, and dialog \(oldest.id) is a \(oldest.kind.rawValue). Nothing was answered; call dialog again without prompt_text.")
        }
        let before = try await Self.summary(of: tab, using: engine)
        let answered: Answered
        do {
            let engine = self.engine
            let watched = try await engine.watchingNextLoad(in: tab.tab) { () async throws(EngineError) in
                let dialog = try await engine.answerDialog(answer, in: tab.tab)
                return (dialog: dialog, settle: await SettleAfterAction.wait(in: tab.tab, using: engine))
            }
            answered = Answered(dialog: watched.value.dialog, settle: watched.value.settle, load: watched.load)
        } catch .invalidRequest {
            // Dismissed (its tab closed, the time limit) between the check and the answer.
            return Self.nothingHeld
        }
        // The answer is given: a session gone by now reads as a closed tab, not as a failed call.
        let after = (try? await Self.summary(of: tab, using: engine)) ?? nil
        var reply = Self.reply(for: answered, before: before, after: after, on: tab.tab)
        reply.notices.insert(PageNoticeText.answered(answered.dialog, with: answer, actingOn: tab.tab), at: 0)
        return reply
    }

    /// The tab's address and title, from the engine's tab list: it never needs the page, so it
    /// answers while another dialog pauses it. Nil when the tab has closed.
    private static func summary(of tab: TabTarget, using engine: any BrowserEngine) async throws(EngineError) -> TabSummary? {
        try await engine.tabs(in: tab.session).first { $0.tab == tab.tab }
    }

    /// What nothing held on the tab tells the agent to do.
    static let nothingHeld = ToolReply.failure(
        "No confirm or prompt is open on this tab, so there is nothing to answer. "
            + "Alerts need no answer: Offstage presses OK itself. If a reply named a dialog on another tab, call dialog with that tab.")

    // MARK: Reply

    static func reply(for answered: Answered, before: TabSummary?, after: TabSummary?, on tab: TabID) -> ToolReply {
        let opening = "Answered the \(answered.dialog.kind.rawValue)."
        guard let after else {
            // Closed by the page, the user or another call during the wait: the tab's close ends it.
            return ToolReply(outcome: "\(opening) The tab then closed.", pageChanged: true)
        }
        var held: PageDialog?
        if case .success(let outcome) = answered.settle, case .heldDialog(let dialog)? = outcome.reason { held = dialog }
        // A title that was empty before is one WebKit had not published yet (a page paused during its
        // load, as `NavigateTool` notes for a cold first load), not one the answer changed.
        let retitled = before?.title.map { !$0.isEmpty && $0 != after.title } ?? false
        let moved = after.url != before?.url || retitled
        var page = PageContent(url: after.url?.absoluteString, title: after.title?.isEmpty == false ? after.title : nil)
        var parts = [opening]
        var pageChanged: Bool? = moved ? true : nil
        switch answered.load {
        case .none where moved:
            parts.append("The page changed its address or title without loading a new page.")
        case .none where held == nil:
            // "Started no new page load", not "loaded nothing": a page paused during its own load
            // finishes that load after the answer; the settle waited for it, but it is not the answer's.
            parts.append("The answer started no new page load; read the page to see what changed.")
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
            page = PageContent(url: (navigation.url ?? after.url)?.absoluteString, title: navigation.title ?? after.title)
            pageChanged = true
        case .failed(let error):
            // A load error names its address, which the page chose: in the page block only (ofs-285.7), as click's.
            parts.append("The page then tried to load a new page, which failed; the error is in the page block.")
            page.body = "load error: \(error.description)"
        }
        if let held {
            let place = held.tab == tab ? "" : " on tab \(held.tab)"
            parts.append("The page then opened another dialog (dialog \(held.id)\(place)), which pauses it until it is answered.")
        }
        var reply = ToolReply(outcome: parts.joined(separator: " "), pageChanged: pageChanged, page: page)
        // The outcome line already says when another dialog ended the wait.
        if held == nil { reply = reply.withSettle(answered.settle) }
        return reply
    }

    // MARK: Arguments

    /// The answer the call asks for. `prompt_text` goes with accept only: Cancel sends no text.
    static func answer(from arguments: ToolArguments) throws(EngineError) -> DialogAnswer {
        let promptText = try arguments.string("prompt_text")
        switch try arguments.string("action") {
        case "accept"?: return .accept(promptText: promptText)
        case "dismiss"?:
            guard promptText == nil else { throw .invalidRequest("prompt_text goes with accept; dismiss presses Cancel and sends no text") }
            return .dismiss
        case nil: throw .invalidRequest("give an action: accept or dismiss")
        case let other?: throw .invalidRequest("action must be accept or dismiss, not \"\(Self.quoted(other))\"")
        }
    }

    /// An unknown action, quoted short, so a long value cannot fill the reply.
    private static func quoted(_ text: String) -> String {
        text.count > 40 ? String(text.prefix(40)) + "…" : text
    }
}
