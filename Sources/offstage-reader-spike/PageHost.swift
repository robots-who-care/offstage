import Foundation
import OffstageEngine
import SPIGuard
import WebKit
@_spi(Check) import WebKitEngine

/// One hidden tab from `WebKitEngine`: the engine's default hosting (no window, `.suspend`), so
/// the web view is the one `WebViewFactory` builds for every product tab.
@MainActor
final class PageHost {
    let engine: WebKitEngine
    let sessionID: SessionID
    let tabID: TabID
    let webView: WKWebView

    private init(engine: WebKitEngine, sessionID: SessionID, tabID: TabID, webView: WKWebView) {
        self.engine = engine
        self.sessionID = sessionID
        self.tabID = tabID
        self.webView = webView
    }

    /// A new ephemeral session with one hidden tab.
    static func open() async throws -> PageHost {
        let engine = WebKitEngine()
        let sessionID = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tabID = try await engine.openTab(in: sessionID)
        let webView = try engine.webView(of: tabID)
        return PageHost(engine: engine, sessionID: sessionID, tabID: tabID, webView: webView)
    }

    /// Opens a page, runs `body` with it and closes it, also when `body` throws.
    static func with<T>(_ body: (PageHost) async throws -> T) async throws -> T {
        let page = try await open()
        do {
            let value = try await body(page)
            await page.close()
            return value
        } catch {
            await page.close()
            throw error
        }
    }

    var scripts: ScriptRunner { ScriptRunner(webView: webView) }

    /// Loads `url` through the engine and returns the outcome with the time it took.
    func load(_ url: URL, timeout: Duration = .seconds(60)) async throws -> [String: Any] {
        let (outcome, ms) = try await Measure.timed {
            try await engine.navigate(tabID, to: .url(url), timeout: timeout)
        }
        return ["ms": ms, "statusCode": outcome.statusCode as Any, "stillLoading": outcome.isStillLoading,
                "finalURL": outcome.url?.absoluteString as Any]
    }

    /// The page's WebContent process state as WebKit reports it. Reading it never touches the
    /// page, so it cannot wake a suspended process.
    func processState() -> String {
        guard let pid = try? SPIWebView(webView).webContentProcessIdentifier(), pid > 0,
              let snapshot = (try? SPIProcesses.webContentProcesses())?.first(where: { $0.pid == pid }) else {
            return "none"
        }
        switch snapshot.state {
        case .foreground: return "foreground"
        case .background: return "background"
        case .suspended: return "suspended"
        case .unknown(let raw): return "unknown(\(raw))"
        }
    }

    /// Polls every 100 ms until the process reads suspended; returns the seconds it took, or nil
    /// at the timeout.
    func waitUntilSuspended(timeout: Duration = .seconds(45)) async -> Double? {
        let started = ContinuousClock.now
        while started.duration(to: .now) < timeout {
            if processState() == "suspended" {
                return (started.duration(to: .now).milliseconds / 1000).rounded(toPlaces: 2)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    /// Ends the session; the engine releases the view and its page.
    func close() async {
        try? await engine.unload(sessionID, depth: .releasePages)
    }
}
