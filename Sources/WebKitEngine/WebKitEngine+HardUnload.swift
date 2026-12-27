import Foundation
import os
import SPIGuard
import WebKit

/// Which closed pages' WebContent processes a hard unload ends (ofs-vhe.28). Pure, so the sharing
/// rule is tested without WebKit.
///
/// A process is ended at once only when WebKit lists no web view outside the closing pages in it.
/// WebKit never puts pages of two data stores in one process, and in the app it gave two sessions on
/// the same store two processes, but a page-opened popup shares its opener's process, so a page
/// outside the session could in principle share one. Such a process is left for WebKit, which ends
/// it once its last page is gone.
struct WebContentEnding: Equatable, Sendable {
    /// One closing page: its web view's identity, its process and its provisional process (0 for none).
    struct Page: Equatable, Sendable {
        let view: ObjectIdentifier
        let pid: pid_t
        let provisionalPID: pid_t
    }

    enum Decision: Equatable, Sendable {
        /// End these processes through this page.
        case terminate(pids: [pid_t])
        /// Leave them: a page outside the closing ones uses `sharedPID`.
        case keep(sharedPID: pid_t)
        /// No process yet, or each one is already ended through an earlier closing page.
        case nothingToEnd
    }

    /// One decision per page, in order. `served` is WebKit's list of web views per WebContent pid.
    static func decide(_ pages: [Page], served: [pid_t: [ObjectIdentifier]]) -> [Decision] {
        let closing = Set(pages.map(\.view))
        var ended: Set<pid_t> = []
        return pages.map { page in
            var pids = [page.pid]
            if page.provisionalPID != page.pid { pids.append(page.provisionalPID) }
            pids.removeAll { $0 <= 0 }
            if let shared = pids.first(where: { pid in served[pid, default: []].contains { !closing.contains($0) } }) {
                return .keep(sharedPID: shared)
            }
            let fresh = pids.filter { !ended.contains($0) }
            guard !fresh.isEmpty else { return .nothingToEnd }
            ended.formUnion(fresh)
            return .terminate(pids: fresh)
        }
    }
}

/// What one hard unload did with the closed pages' processes: logged, and kept for tests.
struct WebContentEndingReport: Equatable, Sendable {
    /// The pids WebKit was asked to end.
    var terminated: [pid_t] = []
    /// The pids left running because a page outside the session uses them.
    var keptShared: [pid_t] = []
    /// Why nothing was ended through the SPI, when it was not: the pages are released with their
    /// tabs, and WebKit ends each process once its last page is gone.
    var fallback: String?

    var summary: String {
        if let fallback { return "\(fallback); WebKit ends the processes as the pages are released" }
        let ended = terminated.isEmpty ? "no WebContent process to end" : "ended WebContent pid \(terminated.map(String.init).joined(separator: ", "))"
        let kept = keptShared.isEmpty ? "" : "; kept pid \(keptShared.map(String.init).joined(separator: ", ")) (another page uses it)"
        return ended + kept
    }
}

extension WebKitEngine {
    /// Ends the WebContent processes behind `views`, the web views of tabs a hard unload has just
    /// closed: their dialogs are dismissed and their delegates detached, so WebKit's termination
    /// callback reaches nothing of ours. Each process ends at once (`SPIWebView.terminateWebContentProcess`)
    /// unless another page still uses it (`WebContentEnding`). Without the SPI or the process list, the
    /// public fallback is the release itself: the tabs are gone, and WebKit ends a process once its
    /// last page is.
    func endWebContentProcesses(of views: [WKWebView]) -> WebContentEndingReport {
        guard !views.isEmpty else { return WebContentEndingReport() }
        guard SPIRegistry.isUsable(.hardUnload) else { return WebContentEndingReport(fallback: "process termination unavailable") }
        guard let served = try? SPIProcesses.webViewsByWebContentProcess() else {
            return WebContentEndingReport(fallback: "WebKit's process list unavailable, so sharing cannot be ruled out")
        }
        let pages = views.map { view in
            let page = SPIWebView(view)
            return WebContentEnding.Page(view: ObjectIdentifier(view), pid: (try? page.webContentProcessIdentifier()) ?? 0,
                                         provisionalPID: (try? page.provisionalWebContentProcessIdentifier()) ?? 0)
        }
        var report = WebContentEndingReport()
        for (view, decision) in zip(views, WebContentEnding.decide(pages, served: served.mapValues { $0.map(ObjectIdentifier.init) })) {
            switch decision {
            case .terminate(let pids):
                guard (try? SPIWebView(view).terminateWebContentProcess()) != nil else { continue }
                report.terminated += pids
            case .keep(let pid):
                if !report.keptShared.contains(pid) { report.keptShared.append(pid) }
            case .nothingToEnd:
                break
            }
        }
        return report
    }

    static let unloadLog = Logger(subsystem: Bundle.main.bundleIdentifier ?? "WebKitEngine", category: "unload")
}
