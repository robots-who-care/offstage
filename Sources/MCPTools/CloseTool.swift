import Foundation
import MCP
import OffstageEngine

/// The `close` tool (ofs-3jg.12): releases every page of the calling session. Their WebContent processes exit, and the
/// session's spill folder and its idle tier 2 record go. The profile and its saved logins stay: a later `navigate` in the
/// same Claude session builds a new browser session on the same profile, logged in as before.
///
/// - **No arguments.** The schema is empty; a stray argument is refused as every tool refuses one.
/// - **Refusals, not waits.** Closing while a call of the session is still running would cut it short, and closing during a
///   handoff would end the person's wait, so the tool refuses with the reason and closes nothing. A refusal is quick and
///   the agent can call again; a wait on a long call (a `request_human` can last minutes) would hold the agent with no
///   way to know why. While the person has the session open in a window the handler refuses it first, as for every action
///   (`SessionReveals`, after the human lease's brief wait); a pause refuses it too (`PauseClass`).
/// - **What counts as running.** Any other call of the session, as the host counts it: from its arrival to its reply, so
///   a steps call between its steps, a secret fill in progress (fill, `sign_in`, `fill_totp`) and a `request_human` wait
///   all hold it off. The registry checks right before it drops the browser, with nothing waited on in between
///   (`SessionClosing`), so a call that begins after the check finds the session closed and opens a new browser.
/// - **Reply.** One or two lines: how many tabs were released and that the logins are kept, or that the session keeps no
///   saved logins so its cookies went with the pages. No page text, so nothing is in the untrusted block.
public struct CloseTool: ToolRunning {
    private let closer: any SessionClosing
    private let handoffs: HumanHandoffs?

    public init(closer: any SessionClosing, handoffs: HumanHandoffs? = nil) {
        self.closer = closer
        self.handoffs = handoffs
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        if let unknown = call.arguments.keys.sorted().first {
            throw EngineError.invalidRequest("close takes no arguments, not \(unknown)")
        }
        guard let session = call.caller.claudeSessionID else {
            throw EngineError.invalidRequest("close needs a Claude Code session: this helper was started without CLAUDE_CODE_SESSION_ID")
        }
        // The handoff's own `request_human` call holds close off too; this says why in the person's terms.
        if handoffs?.pending(in: session) != nil {
            return .failure("close refused: a handoff to the person is open on this session, so its page is theirs. Nothing was "
                + "closed. Call close again once they hand the page back.")
        }
        switch try await closer.closeSession(for: call.caller) {
        case .refused(let running):
            return .failure("close refused: \(running) other call\(running == 1 ? "" : "s") of this session "
                + "\(running == 1 ? "is" : "are") still running. Nothing was closed. Call close again when they have ended.")
        case .closed(let result):
            return Self.reply(result)
        }
    }

    static func reply(_ result: SessionCloseResult) -> ToolReply {
        guard result.hadBrowser, result.tabs > 0 else {
            return ToolReply(outcome: "closed: this session had no pages open.",
                             details: ["The next navigate opens a fresh session on the same profile."])
        }
        let unloaded = min(result.idleUnloadedTabs, result.tabs)
        let loaded = result.tabs - unloaded
        var outcome: String
        if loaded == 0 {
            outcome = "closed: dropped \(Self.tabs(unloaded)) that idle had already unloaded."
        } else {
            outcome = "closed: released \(Self.tabs(loaded)) and ended \(loaded == 1 ? "its page process" : "their page processes")"
            outcome += unloaded == 0 ? "." : "; \(unloaded) more had already been unloaded by idle."
        }
        let logins = result.keptLogins
            ? "Logins are kept; the next navigate opens a fresh session on the same profile."
            : "This session keeps no saved logins, so its cookies went with its pages; the next navigate starts fresh."
        return ToolReply(outcome: outcome, details: [logins])
    }

    private static func tabs(_ count: Int) -> String { "\(count) tab\(count == 1 ? "" : "s")" }
}
