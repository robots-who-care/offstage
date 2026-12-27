import AppKit
import Foundation
import OffstageEngine
import Testing
@_spi(Check) @testable import WebKitEngine

/// Popups against a real, hidden WKWebView: `window.open` makes a hidden tab of the same session,
/// an OAuth-style popup posts to its opener and closes itself. No window is ever created.
@MainActor
@Suite("Popups become hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PopupTabTests {
    init() { _ = NSApplication.shared }

    private func rig() async throws -> (WebKitEngine, LoopbackServer, SessionID, TabID, AsyncStream<EngineEvent>) {
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let events = try await engine.events(for: session)
        return (engine, try await LoopbackServer.start(), session, tab, events)
    }

    private func openPopup(_ path: String, from tab: TabID, in engine: WebKitEngine, server: LoopbackServer) async throws {
        _ = try await engine.navigate(tab, to: .url(server.url("/opener")), timeout: .seconds(15))
        _ = try await engine.evaluate("window.open(address); return null", arguments: ["address": .string(server.url(path).absoluteString)],
                                      in: tab, timeout: .seconds(10))
    }

    private func firstPopup(in events: AsyncStream<EngineEvent>) async -> (TabID, openedBy: TabID?)? {
        for await event in events {
            if case .tabOpened(let popup, let opener) = event { return (popup, opener) }
        }
        return nil
    }

    @Test("window.open creates a hidden tab of the same session, protected like any tab", .runLimit(.minutes(1)))
    func windowOpenMakesHiddenTab() async throws {
        let (engine, server, session, tab, events) = try await rig()
        defer { server.stop() }

        try await openPopup("/popup-stay", from: tab, in: engine, server: server)
        let (popup, opener) = try #require(await firstPopup(in: events))

        #expect(opener == tab)
        #expect(try await engine.tabs(in: session).map(\.tab) == [tab, popup])
        let popupView = try engine.webView(of: popup)
        let openerView = try engine.webView(of: tab)
        #expect(popupView.window == nil)
        #expect(popupView.configuration.websiteDataStore === openerView.configuration.websiteDataStore)
        #expect(try await engine.isAudioMuted(of: session))
        #expect(popupView.uiDelegate != nil && popupView.navigationDelegate != nil)
        #expect(popupView.frame.size == WebViewFactory.viewportSize)
    }

    @Test("an OAuth-style popup posts to its opener, closes itself and leaves one tab", .runLimit(.minutes(1)))
    func oauthPopupPostsAndCloses() async throws {
        let (engine, server, session, tab, events) = try await rig()
        defer { server.stop() }

        try await openPopup("/popup", from: tab, in: engine, server: server)
        var sawOpen = false
        for await event in events {
            if case .tabOpened = event { sawOpen = true }
            if case .tabClosed = event, sawOpen { break }
        }

        #expect(sawOpen)
        #expect(try await engine.tabs(in: session).map(\.tab) == [tab])
        let title = try await engine.evaluate("return document.title", arguments: [:], in: tab, timeout: .seconds(5))
        #expect(title == .string("got:oauth-done"))
    }

    /// WebKit reports this popup's loads with a nil WKNavigation, which crashed NavigationTracker when it
    /// force-unwrapped the navigation.
    @Test("an about:blank popup its opener writes into becomes a tab", .runLimit(.minutes(1)))
    func blankPopupWrittenByOpener() async throws {
        let (engine, server, session, tab, events) = try await rig()
        defer { server.stop() }
        _ = try await engine.navigate(tab, to: .url(server.url("/opener")), timeout: .seconds(15))

        _ = try await engine.evaluate("""
            const w = window.open('', 'blank-popup');
            w.document.open(); w.document.write('<!doctype html><title>written</title><p>written</p>'); w.document.close();
            return null
            """, arguments: [:], in: tab, timeout: .seconds(10))
        let (popup, opener) = try #require(await firstPopup(in: events))

        #expect(opener == tab)
        let popupView = try engine.webView(of: popup)
        let deadline = ContinuousClock.now + .seconds(10)
        while popupView.title != "written", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(popupView.title == "written")
        #expect(try await engine.tabs(in: session).map(\.tab) == [tab, popup])
        #expect(popupView.window == nil)
    }

    @Test("a page that keeps opening windows is refused past the tab limit", .runLimit(.minutes(2)))
    func popupLimit() async throws {
        let (engine, server, session, tab, _) = try await rig()
        defer { server.stop() }
        _ = try await engine.navigate(tab, to: .url(server.url("/opener")), timeout: .seconds(15))

        let script = "let opened = 0; for (let i = 0; i < 40; i++) { if (window.open(address)) opened++; } return opened"
        _ = try await engine.evaluate(script, arguments: ["address": .string(server.url("/popup-stay").absoluteString)],
                                      in: tab, timeout: .seconds(20))

        #expect(try await engine.tabs(in: session).count == WebKitSession.maximumTabs)
    }
}
