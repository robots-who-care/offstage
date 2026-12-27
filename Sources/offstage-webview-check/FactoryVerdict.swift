/// The acceptance assertions for `FactoryReport`, kept apart from the driving code.
enum FactoryVerdict {
    static func failures(in report: FactoryReport) -> [String] {
        var failures: [String] = []
        for (label, identity, state) in [("hidden", report.hidden, "hidden"), ("live", report.live, "visible"),
                                         ("hidden again", report.hiddenAgain, "hidden")] {
            guard let identity else { failures.append("\(label): no identity"); continue }
            if !identity.userAgent.hasSuffix(report.expectedApplicationName) {
                failures.append("\(label): user agent \(identity.userAgent) does not end with \(report.expectedApplicationName)")
            }
            if identity.webdriver { failures.append("\(label): navigator.webdriver is true") }
            if identity.visibilityState != state { failures.append("\(label): visibilityState \(identity.visibilityState), wanted \(state)") }
        }
        failures += report.corpus.filter { !$0.passed }.map { "corpus page \($0.path) was not readable" }
        if report.corpus.count != corpusPaths.count { failures.append("corpus not fully read") }
        for (label, audit) in [("hidden", report.windowsHidden), ("live", report.windowsLive)] where audit?.onDisplay != 0 {
            failures.append("\(label): \(audit?.onDisplay ?? -1) window(s) on a display")
        }
        if report.windowsHidden?.markedOnScreen != 0 { failures.append("hidden mode has a window marked on screen") }
        if report.windowsLive?.markedOnScreen != 1 { failures.append("live mode should have exactly one window marked on screen") }
        failures += strayWindowFailures(in: report.windowsLive)
        return failures
    }
}

extension FactoryVerdict {
    /// The ofs-iz7 audit: in live mode the only AppKit window that may be visible is the host
    /// window, and every other one must carry the host window policy (transient, ignores cycle,
    /// sharing none) and be absent from the server's on-screen list.
    static func strayWindowFailures(in audit: WindowAuditResult?) -> [String] {
        guard let audit else { return ["live: no window audit"] }
        let others = audit.appKitWindows.filter { !$0.contains("class HostWindow ") }
        var failures = others.filter { !$0.contains("visible false") }.map { "live: stray window is visible: \($0)" }
        failures += others.filter { !$0.contains("collection 72 sharing 0") }.map { "live: stray window lacks the policy: \($0)" }
        return failures
    }
}
