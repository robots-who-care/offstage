import WebKit

/// The WebContent process behind `webView`, as WebKit itself reports it (SPI):
/// whether it is foreground, background or suspended, and how long it has
/// spent suspended. Used to confirm a dwell really let WebKit suspend the page.
@MainActor
func webContentProcessState(for webView: WKWebView) -> [String: Any] {
    guard WKProcessPool.responds(to: NSSelectorFromString("_webContentProcessInfo")),
          webView.responds(to: NSSelectorFromString("_webProcessIdentifier")) else {
        return ["error": "process info SPI missing"]
    }
    let pid = webView._webProcessIdentifier
    let infos = WKProcessPool._webContentProcessInfo().compactMap { $0 as? _WKWebContentProcessInfo }
    guard let info = infos.first(where: { $0.pid == pid }) else {
        return ["pid": pid, "error": "process not listed"]
    }
    let stateNames = ["foreground", "background", "suspended"]
    return [
        "pid": pid,
        "state": stateNames.indices.contains(info.state) ? stateNames[info.state] : "unknown \(info.state)",
        "suspendedSeconds": info.totalSuspendedTime,
        "footprintMB": Double(info.physicalFootprint) / 1_048_576,
    ]
}
