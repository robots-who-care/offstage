import Foundation
import RelayWire

extension StatusRenderer {
    /// Idle tier 2 across the app (ofs-3jg.8, ofs-3jg.11): the loaded-session cap, the sessions loaded and unloaded, and the
    /// restore times over the app's run.
    static func idleUnloadLines(of unload: IdleUnloadStatus) -> [String] {
        var line = "Idle unload: \(unload.loadedSessions) session(s) loaded of a cap of \(unload.loadedSessionCap)"
            + (unload.capSource == "dev" ? " (dev)" : "") + ", \(unload.unloadedSessions) unloaded"
        if let restores = unload.restores {
            line += "; restores \(restores.count), p50 \(milliseconds(restores.p50Milliseconds)), p95 "
                + "\(milliseconds(restores.p95Milliseconds)), last \(milliseconds(restores.lastMilliseconds))"
        }
        var lines = [line]
        if let cap = unload.lastCapRelease { lines.append("  last cap choice: \(cap.reason)") }
        if let problem = unload.recordsProblem { lines.append("  session records: \(problem)") }
        return lines
    }

    /// The session's last idle tier 2 and its last restore.
    static func idleTierTwoLines(of idle: SessionIdleStatus) -> [String] {
        let timestamp = { (date: Date) in ISO8601DateFormatter().string(from: date) }
        var lines: [String] = []
        if idle.unloaded == true { lines.append("  unloaded by idle tier 2: the next call restores its tabs") }
        if let last = idle.lastTier2 {
            let cause = last.cause == "loaded_session_cap" ? "for the loaded-session cap" : "after \(String(format: "%.1f s", last.idleSeconds)) idle"
            lines.append("  last idle tier 2: \(timestamp(last.at)) \(cause), \(last.released.count) tab(s) recorded and released in "
                + "\(milliseconds(last.elapsedMilliseconds)), \(last.kept.count) kept" + (last.problem.map { "; did not run: \($0)" } ?? ""))
            for kept in last.kept { lines.append("    tab \(kept.tab) kept: \(kept.reason)") }
        }
        if let restore = idle.lastRestore {
            let failed = restore.tabs.filter { $0.outcome == "failed" }.count
            lines.append("  last restore: \(timestamp(restore.at)), \(restore.tabs.count - failed) of \(restore.tabs.count) tab(s) in "
                + "\(milliseconds(restore.elapsedMilliseconds))" + (restore.problem.map { "; \($0)" } ?? ""))
            for tab in restore.tabs where tab.outcome != "history" || tab.problem != nil {
                lines.append("    tab \(tab.tab) \(tab.outcome)" + (tab.problem.map { ": \($0)" } ?? ""))
            }
        }
        return lines
    }

    private static func milliseconds(_ value: Double) -> String { String(format: "%.0f ms", value) }
}
