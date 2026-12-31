import OffstageEngine

/// The line a read or a timed-out wait adds when the tab is hidden and the page waits on rendering a hidden tab never does
/// (ofs-od0, `RenderingWait`): Offstage's own words and counts, never page text. The tab is not made live for it; the
/// line says why the page may lack what the agent looks for, so the agent does not take it as missing.
public enum RenderingWaitReply {
    public static func line(for wait: RenderingWait) -> String {
        var parts: [String] = []
        if wait.framesAsked > 0 {
            parts.append("asked for \(count(wait.framesAsked, "animation frame"))")
        }
        if wait.heldAnimations > 0 {
            parts.append("has \(count(wait.heldAnimations, "animation")) waiting to end")
        }
        return "rendering: this tab is hidden, and a hidden tab runs no animation frames and holds animations at their start; "
            + "the page \(parts.joined(separator: " and ")), so what it shows after them is not on the page yet, "
            + "and waiting will not bring it"
    }

    private static func count(_ value: Int, _ noun: String) -> String {
        "\(value) \(noun)\(value == 1 ? "" : "s")"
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
