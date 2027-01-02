import AppKit
import Foundation
import ObjectiveC
import OffstageEngine
@testable import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// DOM paste requests (ofs-vhe.34): a page's `navigator.clipboard.readText()` and `read()` with transient activation must
/// never open WebKit's native Paste menu. Part of `ClipboardTests`, so it runs serialized behind both of that suite's nets:
/// `ClipboardSafetyNet` with the gate's backstop (and the recorded change counts of the real general and Find
/// pasteboards), and `MenuSafetyNet`, which went in before the product's DOM paste gate and refuses (never shows) every
/// menu that gets past it. `Untouched` checks both in every test. The page (`dom-paste.html`) records only each call's outcome and error name, never what a read returned,
/// and every read here lands on the clipboard gate's private pasteboard, never the real one.
extension ClipboardTests {
    /// One read call as `dom-paste.html` recorded it.
    struct PasteOutcome: Decodable, Equatable, CustomStringConvertible {
        let call: String
        let source: String
        let outcome: String
        let name: String?

        static func rejected(_ call: String, from source: String) -> PasteOutcome {
            PasteOutcome(call: call, source: source, outcome: "rejected", name: "NotAllowedError")
        }

        var description: String { "\(call) from \(source): \(outcome)\(name.map { " (\($0))" } ?? "")" }
    }

    // MARK: Layers

    @Test("every web view, tab or popup (and the launch probe's configuration), gets DOM paste requests switched off behind the context-menu backstop; the menu net went in first",
          .runLimit(.minutes(1)))
    func domPasteLayers() async throws {
        #expect(MenuSafetyNet.wentInFirst, "the menu net went in after the product's DOM paste backstop")
        let status = DOMPasteRefusal.ensureInstalled()
        print("DOM-PASTE-RECORD gate: \(status)")
        #expect(status.isProtecting)
        #expect(status.layers == [.requestsOff, .menuBackstop], "\(status)")
        #expect(SPIRegistry.isUsable(.domPasteRequestsOff))
        #expect(CapabilityReport.current(forcedProbeFailures: [], didRunProbe: false).domPasteGate == status)

        let rig = try await Rig.make(page: "dom-paste.html")
        #expect(DOMPasteGate.areRequestsEnabled(in: rig.view.configuration.preferences) == false)
        // WebKit's default for mac is on: a configuration the factory has not seen still has them.
        let fresh = WKWebViewConfiguration()
        fresh.websiteDataStore = .nonPersistent()
        #expect(DOMPasteGate.areRequestsEnabled(in: fresh.preferences) == true)
        // A popup is built from the configuration WebKit hands over, through the factory like any tab.
        let popup = try WebViewFactory.makePopupWebView(configuration: fresh, startsMuted: true)
        #expect(DOMPasteGate.areRequestsEnabled(in: popup.configuration.preferences) == false)
        #expect(popup.window == nil)
        // The launch probe's web view is the one product web view the factory does not make: its configuration gets the
        // switch too (checked without making the view).
        #expect(DOMPasteGate.areRequestsEnabled(in: LaunchProbe.webViewConfiguration().preferences) == false)
        await rig.finish()
    }

    // MARK: Requests off

    @Test("readText and read from a click handler after an SPI click reject with NotAllowedError, and no menu is built",
          .runLimit(.minutes(1)))
    func domPasteAfterClick() async throws {
        let rig = try await Rig.make(page: "dom-paste.html")
        try await rig.read()
        let outcome = try await rig.perform(.click(.ref(try rig.ref("Read the clipboard"))))
        let log = try await rig.pasteLog(count: 2)
        print("DOM-PASTE-RECORD SPI click: route \(outcome.route?.rawValue ?? "nil"), page log \(log)")
        #expect(outcome.route == .spi)
        #expect(log.count == 2)
        #expect(log.contains(.rejected("readText", from: "trustedClick")), "\(log)")
        #expect(log.contains(.rejected("read", from: "trustedClick")), "\(log)")
        await rig.finish()
    }

    @Test("readText and read from evaluate, in the page world and the isolated world, reject with NotAllowedError, and no menu is built",
          .runLimit(.minutes(1)))
    func domPasteFromEvaluate() async throws {
        let rig = try await Rig.make(page: "dom-paste.html")
        guard case .string(let json) = try await rig.page("return JSON.stringify(await readBoth('evaluate'))") else {
            Issue.record("readBoth returned no JSON")
            await rig.finish()
            return
        }
        let pageWorld = try JSONDecoder().decode([PasteOutcome].self, from: Data(json.utf8))
        let isolated = try await rig.page("""
            const outcome = promise => promise.then(() => 'resolved', error => error.name);
            const results = await Promise.all([outcome(navigator.clipboard.readText()), outcome(navigator.clipboard.read())]);
            return results.join(',');
            """, world: .isolated)
        print("DOM-PASTE-RECORD evaluate: page world \(pageWorld), isolated world \(isolated)")
        #expect(pageWorld == [.rejected("readText", from: "evaluate"), .rejected("read", from: "evaluate")])
        #expect(isolated == .string("NotAllowedError,NotAllowedError"))
        await rig.finish()
    }

    // MARK: The backstop

    @Test("with the request switch left on (a test-only configuration), the backstop refuses WebKit's Paste menu as dismissed, after an SPI click and from evaluate, and the reads reject",
          .runLimit(.minutes(1)))
    func domPasteBackstopAlone() async throws {
        let untouched = Untouched()
        let installed = DOMPasteRefusal.ensureInstalled()
        try #require(installed.has(.menuBackstop), "\(installed)")
        let engine = WebKitEngine()
        engine.domPasteGate = {
            DOMPasteGate.Status(state: .protecting, layers: [.menuBackstop], detail: "test configuration: the request switch left on")
        }
        let rig = try await Rig.make(engine: engine, untouched: untouched, page: "dom-paste.html")
        try #require(DOMPasteGate.areRequestsEnabled(in: rig.view.configuration.preferences) == true,
                     "the request switch is off, so the backstop would not be exercised")
        // WebKit pops the menu for no view, so it is tied to its tab by timing (ofs-5uz.15): other suites' tabs run in this
        // process too, so only this test's tab is considered.
        let ownView = rig.view
        SurfaceReports.timingScope = { $0 === ownView }
        defer { SurfaceReports.timingScope = nil }
        try await rig.read()
        _ = try await rig.engine.takePageNotices(in: rig.session)
        let refusedBefore = DOMPasteGate.refusedMenuCount
        let outcome = try await rig.perform(.click(.ref(try rig.ref("Read the clipboard"))))
        let log = try await rig.pasteLog(count: 2)
        let refused = DOMPasteGate.refusedMenuCount - refusedBefore
        print("DOM-PASTE-RECORD backstop alone, SPI click: route \(outcome.route?.rawValue ?? "nil"), page log \(log), "
            + "backstop refused \(refused) (\(DOMPasteGate.recentRefusals)), menu net \(MenuSafetyNet.total - untouched.menus)")
        #expect(outcome.route == .spi)
        #expect(log.contains(.rejected("readText", from: "trustedClick")), "\(log)")
        #expect(log.contains(.rejected("read", from: "trustedClick")), "\(log)")
        // One request per gesture: WebKit remembers the denial on the gesture, so read() after readText() asks nothing.
        #expect(refused == 1)
        #expect(DOMPasteGate.recentRefusals.last?.hasSuffix("for no view") == true, "\(DOMPasteGate.recentRefusals)")
        // Reported as the page's context menu, to the one tab that was acting (ofs-5uz.15).
        let menuNotices = try await rig.engine.takePageNotices(in: rig.session).events.filter {
            if case .surfaceRefused(let refusal) = $0 { refusal.surface == .contextMenu } else { false }
        }
        print("DOM-PASTE-RECORD backstop alone, SPI click: notices \(menuNotices)")
        #expect(menuNotices == [.surfaceRefused(SurfaceRefusal(tab: rig.tab, surface: .contextMenu, attribution: .byTiming))], "\(menuNotices)")

        // The agent's evaluate call gives its own gesture, so the same reads make one more request.
        guard case .string(let json) = try await rig.page("return JSON.stringify(await readBoth('evaluate'))") else {
            Issue.record("readBoth returned no JSON")
            await rig.finish(backstopRefusals: 1)
            return
        }
        let evaluated = try JSONDecoder().decode([PasteOutcome].self, from: Data(json.utf8))
        let refusedInAll = DOMPasteGate.refusedMenuCount - refusedBefore
        print("DOM-PASTE-RECORD backstop alone, evaluate: \(evaluated), backstop refused \(refusedInAll) in all, "
            + "menu net \(MenuSafetyNet.total - untouched.menus)")
        #expect(evaluated == [.rejected("readText", from: "evaluate"), .rejected("read", from: "evaluate")])
        #expect(refusedInAll == 2)
        await rig.finish(backstopRefusals: 2)
    }

    @Test("the backstop refuses a context menu for a hidden web view, a view inside one, its window's content view and no view, telling the delegate it closed; a menu for any other view goes on to AppKit (here the menu net)",
          .runLimit(.minutes(1)))
    func domPasteBackstopPredicate() async throws {
        let untouched = Untouched()
        let installed = DOMPasteRefusal.ensureInstalled()
        try #require(installed.has(.menuBackstop), "\(installed)")
        let hidden = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        let inside = NSView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        hidden.addSubview(inside)
        // A window that is never ordered in, holding the hidden view: WebKit pops its Paste menu against the content view.
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        window.contentView = content
        let windowed = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        content.addSubview(windowed)
        let elsewhere = NSView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        let delegate = ClosingDelegate()

        // The test pops these menus itself: no tab of any suite in this process may be told of them (ofs-5uz.15).
        SurfaceReports.timingScope = { _ in false }
        defer { SurfaceReports.timingScope = nil }
        let unattributedBefore = SurfaceReports.unattributedCount
        let refusedBefore = DOMPasteGate.refusedMenuCount
        for view in [hidden, inside, content, nil] as [NSView?] { Self.popUpContextMenu(for: view, delegate: delegate) }
        #expect(SurfaceReports.unattributedCount == unattributedBefore + 4, "the views are in no tab, and no tab was acting for the viewless one")
        let refused = DOMPasteGate.refusedMenuCount - refusedBefore
        print("DOM-PASTE-RECORD predicate: refused \(refused) of 4 claimed views, delegate told \(delegate.closed), "
            + "recent \(DOMPasteGate.recentRefusals.suffix(4)), menu net \(MenuSafetyNet.total - untouched.menus)")
        #expect(refused == 4)
        #expect(delegate.closed == 4)
        #expect(MenuSafetyNet.total == untouched.menus, "the menu net caught \(MenuSafetyNet.recent)")

        // The one menu in this suite the net is meant to catch: the product rightly lets it through, and the net refuses it.
        Self.popUpContextMenu(for: elsewhere, delegate: delegate)
        print("DOM-PASTE-RECORD predicate: a view outside hidden sessions: backstop refused \(DOMPasteGate.refusedMenuCount - refusedBefore - 4), "
            + "menu net \(MenuSafetyNet.total - untouched.menus), intended by the test (\(MenuSafetyNet.recent.suffix(1)))")
        #expect(DOMPasteGate.refusedMenuCount == refusedBefore + 4, "the backstop refused a menu outside hidden sessions")
        #expect(MenuSafetyNet.recent.last?.hasSuffix("for NSView") == true, "\(MenuSafetyNet.recent)")

        windowed.removeFromSuperview()
        window.contentView = nil
        untouched.check(backstopRefusals: 4, netMenus: 1)
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
    }

    // MARK: Fail closed

    @Test("with neither layer the factory makes no web view, tab or popup; with the switch unavailable the backstop stands alone",
          .runLimit(.minutes(1)), .stubsRegistry)
    func domPasteFailClosed() async throws {
        let untouched = Untouched()
        let failed = DOMPasteGate.Status(state: .failed, layers: [], detail: "simulated by the test")
        do {
            _ = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true, domPasteGate: { failed })
            Issue.record("a web view was made without the DOM paste gate")
        } catch .capabilityUnavailable(let detail, _) {
            print("DOM-PASTE-RECORD fail closed: \(detail)")
            #expect(detail.contains("DOM paste gate is not in place (simulated by the test)"), "\(detail)")
        }
        let handed = WKWebViewConfiguration()
        handed.websiteDataStore = .nonPersistent()
        do {
            _ = try WebViewFactory.makePopupWebView(configuration: handed, startsMuted: true, domPasteGate: { failed })
            Issue.record("a popup was made without the DOM paste gate")
        } catch .capabilityUnavailable(let detail, _) {
            #expect(detail.contains("DOM paste gate"), "\(detail)")
        }
        let engine = WebKitEngine()
        engine.domPasteGate = { failed }
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        do {
            _ = try await engine.openTab(in: session)
            Issue.record("a tab opened without the DOM paste gate")
        } catch .capabilityUnavailable(let detail, _) {
            #expect(detail.contains("DOM paste gate"), "\(detail)")
        }
        #expect(try await engine.tabs(in: session).isEmpty)

        // The switch unavailable (its SPI stubbed, as OFFSTAGE_SPI_DISABLE would): the gate reports the backstop alone and
        // web views are still made, with the switch unread. A status that claims the switch with no backstop behind it,
        // when the switch cannot be applied, refuses.
        RegistrySwap.stub(disabling: .domPasteRequestsOff)
        defer { RegistrySwap.restore() }
        let degraded = DOMPasteRefusal.ensureInstalled()
        print("DOM-PASTE-RECORD switch unavailable: \(degraded)")
        #expect(degraded.isProtecting && degraded.layers == [.menuBackstop], "\(degraded)")
        let backstopOnly = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true)
        #expect(DOMPasteGate.areRequestsEnabled(in: backstopOnly.configuration.preferences) == nil)
        let claimed = DOMPasteGate.Status(state: .protecting, layers: [.requestsOff], detail: "test: the switch claimed, no backstop")
        do {
            _ = try WebViewFactory.makeWebView(dataStore: .nonPersistent(), startsMuted: true, domPasteGate: { claimed })
            Issue.record("a web view was made with neither layer applied")
        } catch .capabilityUnavailable(let detail, _) {
            print("DOM-PASTE-RECORD switch claimed but unavailable, no backstop: \(detail)")
            #expect(detail.contains(SPIFeature.domPasteRequestsOff.rawValue), "\(detail)")
        }
        RegistrySwap.restore()
        #expect(DOMPasteRefusal.ensureInstalled().layers == [.requestsOff, .menuBackstop])
        untouched.check()
    }

    // MARK: Helpers

    /// Pops `menu` up through `+[NSMenu popUpContextMenu:withEvent:forView:]` as WebKit does, with a synthetic right
    /// mouse up like WebKit's, and `view` possibly nil, which the Swift overlay does not allow. Whatever the product lets
    /// through goes on to the menu net, which refuses it.
    static func popUpContextMenu(for view: NSView?, delegate: ClosingDelegate) {
        let menu = NSMenu(title: "fx-dom-paste-probe")
        menu.addItem(withTitle: "Paste", action: nil, keyEquivalent: "")
        menu.delegate = delegate
        let event = NSEvent.mouseEvent(with: .rightMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                       context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
        typealias PopUp = @convention(c) (AnyObject, Selector, NSMenu, NSEvent?, NSView?) -> Void
        let selector = NSSelectorFromString("popUpContextMenu:withEvent:forView:")
        guard let method = class_getClassMethod(NSMenu.self, selector) else {
            Issue.record("NSMenu has no popUpContextMenu:withEvent:forView:")
            return
        }
        unsafeBitCast(method_getImplementation(method), to: PopUp.self)(NSMenu.self, selector, menu, event, view)
    }

    /// Counts the menus it was told closed.
    final class ClosingDelegate: NSObject, NSMenuDelegate {
        private(set) var closed = 0
        func menuDidClose(_ menu: NSMenu) { closed += 1 }
    }
}

extension ClipboardTests.Rig {
    /// What `dom-paste.html` recorded, once it holds `count` entries or `limit` passes.
    func pasteLog(count: Int, waitingUpTo limit: Duration = .seconds(5)) async throws -> [ClipboardTests.PasteOutcome] {
        let deadline = ContinuousClock.now + limit
        while true {
            guard case .string(let json) = try await page("return JSON.stringify(window.__paste.log)") else { return [] }
            let log = try JSONDecoder().decode([ClipboardTests.PasteOutcome].self, from: Data(json.utf8))
            if log.count >= count || ContinuousClock.now >= deadline { return log }
            try await Task.sleep(for: .milliseconds(100))
        }
    }
}
