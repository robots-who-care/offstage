import OffstageEngine

/// The line a read, a timed-out wait, an action whose target was missing or a settle adds when the tab is hidden and the
/// page waits on rendering a hidden tab never does (ofs-od0, `RenderingWait`): Offstage's own words and counts, never page
/// text. With going live on demand (ofs-57v.15) the engine makes such a tab live instead and the reply carries no such
/// line (the session's notices say the tab went live); the line comes only when the tab stayed hidden, and then says why.
public enum RenderingWaitReply {
    public static func line(for wait: RenderingWait) -> String {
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
