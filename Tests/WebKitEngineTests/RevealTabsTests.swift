import AppKit
import Foundation
import OffstageEngine
import Testing
@_spi(Check) @testable import WebKitEngine

/// What the engine tells the person's session window about a session's tabs (ofs-0rs): the tabs in the engine's order with
/// a popup's opener and each tab's view, and the address of each tab's document, never one a navigation has not committed.
/// A real, hidden WKWebView and a loopback server; no window is ever created.
@MainActor
@Suite("Reveal tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct RevealTabsTests {
    init() { _ = NSApplication.shared }

    private func rig() async throws -> (WebKitEngine, LoopbackServer, SessionID, TabID) {
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        return (engine, try await LoopbackServer.start(), session, tab)
    }

    @Test("the tabs in the engine's order, a popup with its opener, each with its view; none for an unknown session", .runLimit(.minutes(1)))
    func tabsAndOpeners() async throws {
        let (engine, server, session, tab) = try await rig()
        defer { server.stop() }
        let events = try await engine.events(for: session)
        _ = try await engine.navigate(tab, to: .url(server.url("/opener")), timeout: .seconds(15))
        _ = try await engine.evaluate("window.open(address); return null", arguments: ["address": .string(server.url("/popup-stay").absoluteString)],
                                      in: tab, timeout: .seconds(10))
        var opened: TabID?
        for await event in events {
            if case .tabOpened(let popup, _) = event {
                opened = popup
                break
            }
        }
        let popup = try #require(opened)

        let facts = engine.revealTabs(in: session)
        #expect(facts.map(\.tab) == [tab, popup])
        #expect(facts.map(\.openedBy) == [nil, tab])
        #expect(facts.map(\.view) == [ObjectIdentifier(try engine.webView(of: tab)), ObjectIdentifier(try engine.webView(of: popup))])
        #expect(facts.first?.url == server.url("/opener") && facts.first?.title == "Opener")
        #expect(engine.revealTabs(in: SessionID("no-such-session")).isEmpty)
    }

    @Test("a page sent to a server that never answers keeps its document's address until a load commits", .runLimit(.minutes(1)))
    func uncommittedNavigation() async throws {
        let (engine, server, session, tab) = try await rig()
        defer { server.stop() }
        #expect(engine.revealTabs(in: session).first?.url == nil, "nothing committed yet")
        _ = try await engine.navigate(tab, to: .url(server.url("/final")), timeout: .seconds(15))
        #expect(engine.revealTabs(in: session).first?.url == server.url("/final"))

        // The page itself navigates, as a hostile page would, to an address whose server takes the request and never answers.
        _ = try await engine.evaluate("location.href = address; return null", arguments: ["address": .string(server.url("/hang").absoluteString)],
                                      in: tab, timeout: .seconds(10))
        let view = try engine.webView(of: tab)
        let deadline = ContinuousClock.now + .seconds(10)
        while view.url != server.url("/hang"), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(view.url == server.url("/hang"), "the view's own address is the one being loaded")
        let facts = try #require(engine.revealTabs(in: session).first)
        #expect(facts.url == server.url("/final") && facts.title == "Final", "the document on screen: \(String(describing: facts.url))")

        // A load that commits moves it.
        _ = try await engine.navigate(tab, to: .url(server.url("/second")), timeout: .seconds(15))
        #expect(engine.revealTabs(in: session).first?.url == server.url("/second"))
    }

    @Test("the session window's stage reports a view added or removed as a change of its subviews", .runLimit(.minutes(1)))
    func stageReportsSubviews() {
        final class Count: @unchecked Sendable { var value = 0 }
        let stage = SessionWindow.Stage(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let count = Count()
        let observation = stage.observe(\.subviews) { _, _ in count.value += 1 }
        defer { observation.invalidate() }
        let page = NSView(frame: stage.bounds)
        stage.addSubview(page)
        #expect(count.value >= 1, "addSubview")
        let before = count.value
        page.removeFromSuperview()
        #expect(count.value > before, "removeFromSuperview")
    }
}
