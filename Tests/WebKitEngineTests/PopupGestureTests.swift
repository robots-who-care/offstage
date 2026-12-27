import AppKit
import Foundation
import OffstageEngine
import Testing
@_spi(Check) @testable import WebKitEngine

/// `javaScriptCanOpenWindowsAutomatically` is off (ofs-deg): a page may open a window only from a
/// user gesture. A trusted click from the input actor is one; a script that runs on its own is not.
@MainActor
@Suite("Popups need a user gesture", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PopupGestureTests {
    init() { _ = NSApplication.shared }

    private static let target = "popup-gesture-target.html"
    private static let onLoad = "popup-gesture-onload.html"
    private static let onClick = "popup-gesture-onclick.html"
    private static let afterShortAwait = "popup-gesture-await-300.html"
    private static let afterLongAwait = "popup-gesture-await-1500.html"

    /// Each page records what `window.open` returned in its title, so a test can wait for the call.
    private func registerPages() {
        let record = "document.title = 'result:' + (w ? 'window' : 'null');"
        FixtureServer.inlinePages.withLock {
            $0[Self.target] = "<!doctype html><title>target</title><p>opened</p>"
            $0[Self.onLoad] = "<!doctype html><title>pending</title><script>const w = window.open('/\(Self.target)'); \(record)</script>"
            $0[Self.onClick] = """
                <!doctype html><title>pending</title>
                <button id="go" style="position:fixed;left:0;top:0;width:200px;height:100px"
                  onclick="const w = window.open('/\(Self.target)'); \(record)">go</button>
                """
            $0[Self.afterShortAwait] = awaitingPage(delayMilliseconds: 300, record: record)
            $0[Self.afterLongAwait] = awaitingPage(delayMilliseconds: 1500, record: record)
        }
    }

    /// A click handler that awaits a fetch of `delayMilliseconds` before it calls `window.open`.
    private func awaitingPage(delayMilliseconds: Int, record: String) -> String {
        """
        <!doctype html><title>pending</title>
        <button id="go" style="position:fixed;left:0;top:0;width:200px;height:100px"
          onclick="(async () => { await fetch('/delay/\(delayMilliseconds)'); const w = window.open('/\(Self.target)'); \(record) })()">go</button>
        """
    }

    private func rig(page: String) async throws -> (WebKitEngine, FixtureServer, SessionID, TabID) {
        registerPages()
        let engine = WebKitEngine()
        let server = try await FixtureServer.start()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        _ = try await engine.navigate(tab, to: .url(server.url(page)), timeout: .seconds(15))
        return (engine, server, session, tab)
    }

    private func title(of tab: TabID, in engine: WebKitEngine) async throws -> String {
        guard case .string(let value) = try await engine.evaluate("return document.title", arguments: [:], in: tab, timeout: .seconds(5)) else {
            return ""
        }
        return value
    }

    @Test("window.open on load opens no tab and returns null", .runLimit(.minutes(1)))
    func onLoadIsBlocked() async throws {
        let (engine, server, session, tab) = try await rig(page: Self.onLoad)
        defer { server.stop() }

        #expect(try await title(of: tab, in: engine) == "result:null")
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await engine.tabs(in: session).map(\.tab) == [tab])
    }

    @Test("window.open from a trusted click opens a hidden tab", .runLimit(.minutes(1)))
    func clickOpensHiddenTab() async throws {
        let (engine, server, session, tab) = try await rig(page: Self.onClick)
        defer { server.stop() }
        let events = try await engine.events(for: session)
        #expect(try await title(of: tab, in: engine) == "pending")

        _ = try await engine.perform(.click(.point(x: 50, y: 50)), in: tab, timeout: .seconds(10))
        var popup: TabID?
        for await event in events {
            if case .tabOpened(let opened, let opener) = event, opener == tab { popup = opened; break }
        }

        #expect(popup != nil)
        #expect(try await title(of: tab, in: engine) == "result:window")
        #expect(try await engine.tabs(in: session).count == 2)
        #expect(try engine.webView(of: try #require(popup)).window == nil)
        #expect(NSApp.windows.allSatisfy { !$0.isVisible })
    }

    /// Clicks the page's button, waits `settle` for the awaited step and returns the final title and
    /// whether a popup tab appeared.
    private func clickAndObserve(page: String, settle: Duration) async throws -> (title: String, tabCount: Int) {
        let (engine, server, session, tab) = try await rig(page: page)
        defer { server.stop() }
        _ = try await engine.perform(.click(.point(x: 50, y: 50)), in: tab, timeout: .seconds(10))
        try await Task.sleep(for: settle)
        return (try await title(of: tab, in: engine), try await engine.tabs(in: session).count)
    }

    @Test("window.open after a 300 ms awaited fetch in a trusted click handler", .runLimit(.minutes(1)))
    func shortAwaitKeepsActivation() async throws {
        let outcome = try await clickAndObserve(page: Self.afterShortAwait, settle: .seconds(2))
        print("POPUP-RECORD short await (300 ms): title=\(outcome.title) tabs=\(outcome.tabCount)")
        #expect(outcome.title == "result:window")
        #expect(outcome.tabCount == 2)
    }

    /// A record, not a rule: whether the activation outlives a 1.5 s await is WebKit's to decide, so either answer passes.
    /// What it asserts is that the handler ran to its `window.open` and recorded the answer. It polls the title up to
    /// a 20 s deadline instead of sleeping a fixed 4 s (ofs-faf.33: under full-suite load the fetch and the handler's
    /// continuation came after the sleep once), so load only makes it take longer. A handler that never reaches
    /// `window.open` (a click that never lands, a fetch that never answers) still fails: the title stays "pending" to
    /// the deadline.
    @Test("window.open after a 1.5 s awaited fetch in a trusted click handler", .runLimit(.minutes(1)))
    func longAwaitRecorded() async throws {
        let (engine, server, session, tab) = try await rig(page: Self.afterLongAwait)
        defer { server.stop() }
        let clicked = ContinuousClock.now
        _ = try await engine.perform(.click(.point(x: 50, y: 50)), in: tab, timeout: .seconds(10))
        let deadline = clicked + .seconds(20)
        var recorded = try await title(of: tab, in: engine)
        while recorded == "pending", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
            recorded = try await title(of: tab, in: engine)
        }
        let tabCount = try await engine.tabs(in: session).count
        print("POPUP-RECORD long await (1500 ms): title=\(recorded) tabs=\(tabCount) after \(clicked.duration(to: .now))")
        #expect(recorded == "result:window" || recorded == "result:null", "the handler did not record window.open's answer: \(recorded)")
    }
}
