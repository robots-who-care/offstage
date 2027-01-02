import OffstageEngine

/// The line a read, a timed-out wait, an action whose target was missing or a settle adds when the tab is hidden and the
/// page waits on rendering a hidden tab never does (ofs-od0, `RenderingWait`): Offstage's own words and counts, never page
/// text. Two forms:
///
/// - A read, which never takes the tab live (ofs-24d), when something else would (`RenderingWait.goesLiveOnDemand`): what
///   the page draws after those frames may be missing, and what takes the tab live in place when it matters (an action on
///   something missing or not ready, a wait for it, and a screenshot when `RenderingWait.screenshotGoesLive`).
/// - Otherwise: what the page shows after them is not on the page yet and waiting will not bring it, ending with why the
///   engine could not make the tab live (`RenderingWait.stayedHiddenBecause`): a wait, an action or a settle tried, or a
///   read found the person has the session's window open, when nothing takes the tab live.
public enum RenderingWaitReply {
    public static func line(for wait: RenderingWait) -> String {
        if wait.goesLiveOnDemand, wait.stayedHiddenBecause == nil {
            let takesLive = wait.screenshotGoesLive
                ? "an action on something missing or not ready, a wait for it or a screenshot takes the tab live in place"
                : "an action on something missing or not ready, or a wait for it, takes the tab live in place"
            return "rendering: this tab is hidden, and its page \(wait.waitedOn), which a hidden tab never runs, so content "
                + "drawn after them may be missing; " + takesLive
        }
        let stayed = wait.stayedHiddenBecause.map { "; Offstage could not make the tab live for it: \($0)" } ?? ""
        return "rendering: this tab is hidden, and a hidden tab runs no animation frames and holds animations at their start; "
            + "the page \(wait.waitedOn), so what it shows after them is not on the page yet, "
            + "and waiting will not bring it" + stayed
    }
}

extension ToolReply {
    /// The reply with the rendering line last among its details, when there is a wait to report.
    func withRenderingWait(_ wait: RenderingWait?) -> ToolReply {
        guard let wait else { return self }
        var reply = self
        reply.details.append(RenderingWaitReply.line(for: wait))
        return reply
    }
}
