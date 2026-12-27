import Foundation
import SPIGuard
import WebKit

/// The page's WebContent process as WebKit reports it. Reading it never touches the page, so
/// it cannot wake a suspended process.
@MainActor
enum PageProcess {
    static func snapshot(of webView: WKWebView) -> WebKitProcessSnapshot? {
        guard let pid = try? SPIWebView(webView).webContentProcessIdentifier(), pid > 0 else { return nil }
        return (try? SPIProcesses.webContentProcesses())?.first { $0.pid == pid }
    }

    /// pid, state, seconds spent suspended, and footprint.
    static func describe(_ webView: WKWebView) -> [String: Any] {
        guard let snapshot = snapshot(of: webView) else { return ["state": "none"] }
        return [
            "pid": Int(snapshot.pid), "state": name(of: snapshot.state),
            "suspendedSeconds": snapshot.suspendedSeconds.map { $0.rounded(toPlaces: 1) } as Any,
            "footprintMB": (Double(snapshot.physicalFootprintBytes) / 1_048_576).rounded(toPlaces: 1),
        ]
    }

    /// How many WebContent and networking processes WebKit runs for this probe, and the
    /// networking pids (spike 7 watches whether a network process outlives the probe).
    static func counts() -> [String: Any] {
        let networking = try? SPIProcesses.networkingProcesses()
        return [
            "webContent": (try? SPIProcesses.webContentProcesses().count) as Any,
            "networking": networking?.count as Any,
            "networkingPIDs": networking.map { $0.map { Int($0.pid) }.sorted() } as Any,
        ]
    }

    /// Polls every 100 ms until the page's process reads `suspended`. Returns the seconds it
    /// took, or nil at the timeout.
    static func waitUntilSuspended(_ webView: WKWebView, timeout: Duration) async -> Double? {
        let started = ContinuousClock.now
        while started.duration(to: .now) < timeout {
            if snapshot(of: webView)?.state == .suspended {
                return (started.duration(to: .now).milliseconds / 1000).rounded(toPlaces: 2)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    static func name(of state: WebKitProcessSnapshot.State) -> String {
        switch state {
        case .foreground: "foreground"
        case .background: "background"
        case .suspended: "suspended"
        case .unknown(let raw): "unknown(\(raw))"
        }
    }
}
