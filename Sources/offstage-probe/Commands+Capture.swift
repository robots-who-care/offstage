import Foundation
import WebKit

extension Probe {
    /// `screenshot [--path P] [--after-updates false] [--wait-suspended] [--timeout S]`:
    /// `takeSnapshot` to a PNG, with the page process's state before and after, so a snapshot
    /// of a suspended view is recorded as such.
    func screenshot(_ arguments: ProbeArguments) async throws -> [String: Any] {
        let session = try session(arguments)
        let webView = try session.webView
        var reply: [String: Any] = ["placement": session.placement.rawValue]
        if arguments.flag("wait-suspended") {
            reply["secondsUntilSuspended"] = await PageProcess.waitUntilSuspended(webView, timeout: .seconds(60)) as Any
        }
        let afterScreenUpdates = arguments.string("after-updates").map { !["false", "0", "no"].contains($0.lowercased()) } ?? true
        reply["afterScreenUpdates"] = afterScreenUpdates
        reply["processBefore"] = PageProcess.describe(webView)
        let started = ContinuousClock.now
        let capture = await SnapshotCapture.take(webView, afterScreenUpdates: afterScreenUpdates,
                                                 timeout: try arguments.seconds("timeout", default: 10, maximum: 120))
        reply["snapshotMs"] = started.duration(to: .now).milliseconds
        reply["processAfter"] = PageProcess.describe(webView)
        reply["completed"] = capture.completed
        reply["error"] = capture.error as Any
        guard let png = capture.png else { return reply }
        let file = arguments.string("path").map(ProbePaths.resolve) ?? output.file("shot", session: session.name, extension: "png")
        try output.write(png, to: file)
        reply["path"] = file.path
        reply["pixels"] = ["width": capture.width, "height": capture.height]
        reply["distinctSampleColors"] = capture.distinctSampleColors
        reply["blank"] = capture.distinctSampleColors <= 1
        return reply
    }
}
