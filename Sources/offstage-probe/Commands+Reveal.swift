import AppKit
import Foundation

extension Probe {
    /// `reveal --to windowless|offscreen|visible [--live]`: moves the page without touching it
    /// and reports the move's wall time, the navigation count and the windows on a display.
    /// `visible` needs `serve --allow-reveal`: it is the only command that shows a window.
    /// `--live` parks a new window with occlusion detection off, so the parked page renders.
    func reveal(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let target = try Placement(argument: try arguments.required("to"))
        if target == .visible, !options.allowsReveal {
            throw ProbeError.refused("reveal --to visible puts a window on the user's display; start the probe with --allow-reveal while the user is present")
        }
        let from = session.placement
        let started = ContinuousClock.now
        try session.move(to: target, occlusionDetection: !arguments.flag("live"))
        let moveMs = started.duration(to: .now).milliseconds
        if from == .visible, target != .visible {
            watchdog.allowTransition(seconds: 1.5)
            handFocusBack()
        }
        return ["from": from.rawValue, "to": target.rawValue, "moveMs": moveMs,
                "navigation": session.counters.json, "process": PageProcess.describe(try session.webView),
                "focus": focus.json]
    }

    /// After a hide, gives focus back to the app the user came from if the user's click had
    /// made the probe active. The probe never activates itself. `serve --nsevent` once skipped
    /// this, because its app-wide active-app override made `isActive` read yes; no override is
    /// installed since ofs-5uz.27, so `isActive` is real on every route.
    private func handFocusBack() {
        guard NSApp.isActive else { return }
        NSApp.deactivate()
    }
}
