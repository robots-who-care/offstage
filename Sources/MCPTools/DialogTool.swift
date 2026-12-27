import Foundation
import OffstageEngine

/// The `dialog` tool (ofs-vhe.27; docs/decisions.md, "v1 tool surface: dialog added"): answers the
/// confirm or prompt held on a tab (page policies, ofs-vhe.17) and reports what the page did next.
///
/// It answers the tab's oldest held dialog. After the answer it waits only for a main-frame load the
/// answer starts, the way `navigate` waits for its own: `loadWait` gives a load half a second to
/// begin, then `navigate`'s default cap to finish. Settle-after-action (ofs-vhe.15) later replaces
/// this with the settle every action gets. Another dialog the page opens ends the wait at once and
/// is reported as held.
///
/// The reply: Offstage's outcome line (what the page did next), `pageChanged` when the answer
/// changed the address or title or loaded a page, the answered dialog's line
/// (`PageNoticeText.answered`), the page's URL and title in the untrusted block with the dialog's
/// message, then the session's page notices. `pageChanged` is left out when no load ran and the
/// address and title stayed: the page was paused, so its content before the answer could not be
/// read, and an unchanged address says nothing about the rest of the page.
///
/// `prompt_text` may be sensitive (a page can prompt for anything): no reply, log or file quotes it;
/// the answered line gives only its length, and the relay's trace writes only its length too
/// (`HelperRelay.TraceRedaction`).
public struct DialogTool: ToolRunning {
    /// The wait after an answer: half a second for a load to begin (the settle Playwright MCP gives
    /// every action, docs/native-app-research.md), then `navigate`'s default cap for it to finish.
    public static let loadWait = DialogLoadWait(startWindow: .milliseconds(500), timeout: NavigateTool.defaultTimeout)

    private let engine: any BrowserEngine
    private let tabs: any TabResolving
    private let loadWait: DialogLoadWait

    public init(engine: any BrowserEngine, tabs: any TabResolving, loadWait: DialogLoadWait = DialogTool.loadWait) {
        self.engine = engine
        self.tabs = tabs
        self.loadWait = loadWait
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        let arguments = ToolArguments(call.arguments)
        let answer = try Self.answer(from: arguments)
        let tab = try await tabs.resolveTab(for: call.caller, requested: arguments.string("tab"))
        let reply: ToolReply
        do {
            reply = try await respond(with: answer, on: tab)
        } catch {
            reply = .failure(EngineToolCall.message(for: error))
        }
        // Dialogs still open (another one the page raised, ones on other tabs), alerts accepted and
        // permissions refused since the last reply (ofs-vhe.17).
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Answering

    private func respond(with answer: DialogAnswer, on tab: TabTarget) async throws(EngineError) -> ToolReply {
        guard let oldest = try await engine.openDialogs(in: tab.tab).first else { return Self.nothingHeld }
        if case .accept(promptText: .some) = answer, oldest.kind != .prompt {
            return .failure("prompt_text is only for a prompt, and dialog \(oldest.id) is a \(oldest.kind.rawValue). Nothing was answered; call dialog again without prompt_text.")
        }
        let before = try await Self.summary(of: tab, using: engine)
        let outcome: DialogAnswerOutcome
        do {
            outcome = try await engine.answerDialog(answer, in: tab.tab, thenWaiting: loadWait)
        } catch .invalidRequest {
            // Dismissed (its tab closed, the time limit) between the check and the answer.
            return Self.nothingHeld
        }
        // The answer is given: a session gone by now reads as a closed tab, not as a failed call.
        let after = (try? await Self.summary(of: tab, using: engine)) ?? nil
        var reply = Self.reply(for: outcome, before: before, after: after, on: tab.tab)
        reply.notices.insert(PageNoticeText.answered(outcome.answered, with: answer, actingOn: tab.tab), at: 0)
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

    private static func reply(for outcome: DialogAnswerOutcome, before: TabSummary?, after: TabSummary?, on tab: TabID) -> ToolReply {
        let answered = "Answered the \(outcome.answered.kind.rawValue)."
        guard let after else {
            // Closed by the page, the user or another call during the wait: the tab's close ends it.
            return ToolReply(outcome: "\(answered) The tab then closed.", pageChanged: true)
        }
        // A title that was empty before is one WebKit had not published yet (a page paused during its
        // load, as `NavigateTool` notes for a cold first load), not one the answer changed.
        let retitled = before?.title.map { !$0.isEmpty && $0 != after.title } ?? false
        let moved = after.url != before?.url || retitled
        let page = PageContent(url: after.url?.absoluteString, title: after.title?.isEmpty == false ? after.title : nil)
        switch outcome.next {
        case .noLoad where moved:
            return ToolReply(outcome: "\(answered) The page changed its address or title without loading a new page.",
                             pageChanged: true, page: page)
        case .noLoad:
            // "Started no new page load", not "loaded nothing": a page paused during its own load
            // finishes that load after the answer, and only settle-after-action (ofs-vhe.15) waits for it.
            return ToolReply(outcome: "\(answered) The answer started no new page load; read the page to see what changed.", page: page)
        case .loaded(let navigation):
            var parts = [answered, "The page then loaded a new page."]
            if !navigation.redirectedFrom.isEmpty {
                let count = navigation.redirectedFrom.count
                parts.append("Followed \(count) redirect\(count == 1 ? "" : "s").")
            }
            if navigation.isStillLoading { parts.append("It is usable but was still loading when the wait ended.") }
            let landed = PageContent(url: (navigation.url ?? after.url)?.absoluteString, title: navigation.title ?? after.title)
            return ToolReply(outcome: parts.joined(separator: " "), pageChanged: true, page: landed)
        case .loadFailed(let error):
            return ToolReply(outcome: "\(answered) The page then tried to load a new page: \(EngineToolCall.message(for: error))",
                             pageChanged: moved ? true : nil, page: page)
        case .heldDialog(let next):
            let place = next.tab == tab ? "" : " on tab \(next.tab)"
            return ToolReply(outcome: "\(answered) The page then opened another dialog (dialog \(next.id)\(place)), which pauses it until it is answered.",
                             pageChanged: moved ? true : nil, page: page)
        }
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
