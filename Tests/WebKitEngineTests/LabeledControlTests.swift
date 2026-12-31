import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Controls whose own label covers them (ofs-vhe.37), clicked by ref through the engine on both input routes, in hidden
/// product tabs (`WebKitEngine`, windowless views from `WebViewFactory` with beep and native popup suppression) on the
/// loopback fixture `labeled-controls.html`. A styled checkbox, radio or switch whose real input sits under its own
/// `<label>` (opacity 0, clipped, or under a drawn track) is clicked where a person would click it: the hit lands in
/// the label, which hands the click on to the control, so it toggles once, its `change` fires once, and nothing is
/// refused as covered. Covers that are not the control's own label (a banner, another control's label, a link inside the
/// label) are still refused, naming the cover, with nothing sent. The page records every pointer, click, input, change
/// and focus event with its target and `isTrusted`. Each test ends with the no-window, no-panel, not-active, no-beep and
/// no-menu checks. No select, date, color or datalist control is on the page.
@MainActor
@Suite("Controls under their own labels", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct LabeledControlTests {
    init() { _ = NSApplication.shared }

    enum Route: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case spi, script
        var testDescription: String { rawValue }
        @MainActor var router: InputRouter { self == .spi ? .spiOnly : .withoutInteractionSPI }
        var actionRoute: ActionRoute { self == .spi ? .spi : .script }
    }

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let popovers = NativePopupSuppression.suppressedPopoverCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount

        func read() async throws {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
        }

        /// The ref of the read's line with this role and name.
        func ref(_ role: String, _ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.role == role && $0.name == name && $0.ref != nil }?.ref,
                                "no \(role) \"\(name)\" with a ref in \(held.lines.compactMap { $0.ref == nil ? nil : "\($0.role) \($0.name)" })",
                                sourceLocation: sourceLocation)
        }

        func click(_ ref: String) async throws(EngineError) -> ActionOutcome {
            try await engine.perform(.click(.ref(ref)), sensitivity: .ordinary, in: tab, timeout: .seconds(15))
        }

        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func json(_ body: String) async throws -> Any {
            let text = try await page("return JSON.stringify(\(body))") as? String ?? "null"
            return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        }

        func reset() async throws { _ = try await page("return window.__lc.reset()") }

        /// Every control's checked state.
        func checked() async throws -> [String: Bool] {
            let state = try await json("window.__lc.state()") as? [String: Any] ?? [:]
            return state["checked"] as? [String: Bool] ?? [:]
        }

        func focused() async throws -> String? {
            (try await json("window.__lc.state()") as? [String: Any])?["focused"] as? String
        }

        /// The `type` events recorded on `id`: how many, and whether every one was trusted.
        func count(_ type: String, on id: String) async throws -> (count: Int, trusted: Bool) {
            let object = try await json("window.__lc.count('\(type)', '\(id)')") as? [String: Any] ?? [:]
            return ((object["count"] as? NSNumber)?.intValue ?? -1, object["trusted"] as? Bool ?? false)
        }

        /// Everything the page recorded since the last reset: `type@id`, `!` for untrusted.
        func events() async throws -> [String] {
            (try await json("window.__lc.log") as? [[String: Any]] ?? []).map { entry in
                "\(entry["type"] as? String ?? "?")@\(entry["id"] as? String ?? "?")" + (entry["trusted"] as? Bool == true ? "" : "!")
            }
        }

        func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
            for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
            server.stop()
            #expect(ReaderPage.noWindowVisible, "a window of the test process was visible", sourceLocation: sourceLocation)
            #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created", sourceLocation: sourceLocation)
            #expect(NSApp.modalWindow == nil, sourceLocation: sourceLocation)
            #expect(!NSApp.isActive, sourceLocation: sourceLocation)
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped", sourceLocation: sourceLocation)
            #expect(menus.trackingStarts == 0, "a menu began to track", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.safetyNetCancellationCount == safetyNet, sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedPopoverCount == popovers, "a popover had to be swallowed", sourceLocation: sourceLocation)
            #expect(NativePopupSuppression.suppressedMenuCount == suppressedMenus, "a menu had to be swallowed", sourceLocation: sourceLocation)
        }
    }

    /// A short cap: the refusals here are asked which cover they name, not how long they wait. Only for tests that
    /// expect a refusal: a click that should succeed on its first pass needs the product's cap, because the stable check
    /// gets only `max(what is left of the cap, StableCheck.leastTime + stableHeadroom)`, and under load the 200 ms of
    /// headroom is spent before the page samples (the check then times out unsampled: ofs-sxx).
    static let shortCap: Duration = .milliseconds(400)

    private func rig(_ route: Route, cap: Duration = shortCap) async throws -> Rig {
        AppKitPatches.suppressAlertBeeps()
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.inputRouter = route.router
        engine.actionabilityCap = cap
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        #expect(NativePopupSuppression.menuRoute != nil, "the product view has the popup suppression")
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url("labeled-controls.html")), timeout: .seconds(30))
        let rig = Rig(engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), server: server)
        try await rig.read()
        return rig
    }

    private func exclusive(_ route: Route, _ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed {
            if route == .spi { try #require(SPIRegistry.isUsable(.interactionClick)) }
            try await body()
        }
    }

    /// A control drawn by its label, the input underneath: its role and name in the read, its id, its label's id (where
    /// the press lands), and whether a second click toggles it back (a radio stays checked).
    private struct Control: Sendable, CustomStringConvertible {
        let role: String
        let name: String
        let id: String
        let label: String
        let togglesBack: Bool
        var description: String { "\(role) \"\(name)\"" }
    }

    private static let underLabels: [Control] = [
        Control(role: "checkbox", name: "Email me offers", id: "offers", label: "offersLabel", togglesBack: true),
        Control(role: "checkbox", name: "Remember this device", id: "remember", label: "rememberLabel", togglesBack: true),
        Control(role: "radio", name: "Medium", id: "sizeM", label: "sizeMLabel", togglesBack: false),
        Control(role: "switch", name: "Dark mode", id: "dark", label: "darkLabel", togglesBack: true),
        Control(role: "checkbox", name: "Weekly newsletter", id: "newsletter", label: "newsletterLabel", togglesBack: true),
    ]

    @Test("a checkbox, radio or switch under its own label is clicked through the label: it toggles once, change fires once per click, nothing is refused",
          arguments: Route.allCases)
    func throughOwnLabel(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route, cap: ActionabilityLoop.defaultCap)
            for control in Self.underLabels {
                let ref = try rig.ref(control.role, control.name)
                try await rig.reset()
                let before = try await rig.checked()[control.id]
                let outcome: ActionOutcome
                do throws(EngineError) {
                    outcome = try await rig.click(ref)
                } catch {
                    Issue.record("\(control): \(error)")
                    continue
                }
                #expect(outcome.route == route.actionRoute, "\(control): \(String(describing: outcome.route))")
                let report = outcome.actionability
                #expect(report?.attempts == 1 && report?.waited == nil, "\(control): it waited: \(String(describing: report))")
                #expect(try await rig.checked()[control.id] == (before == true ? false : true), "\(control) did not toggle")
                let change = try await rig.count("change", on: control.id)
                #expect(change.count == 1 && change.trusted, "\(control): change \(change)")
                // The press landed in the label (where a person clicks), which handed the click on to the control.
                let press = try await rig.count("pointerdown", on: control.label)
                #expect(press.count == 1 && press.trusted == (route == .spi), "\(control): pointerdown on the label \(press)")
                let forwarded = try await rig.count("click", on: control.id)
                #expect(forwarded.count == 1, "\(control): the control's click \(forwarded)")
                if route == .spi { #expect(forwarded.trusted, "\(control): the label's click on the control was not trusted") }
                print("LABELED-CONTROL \(route) \(control): \(try await rig.events())")
                guard control.togglesBack else { continue }
                _ = try await rig.click(ref)
                #expect(try await rig.checked()[control.id] == before, "\(control) did not toggle back")
                #expect(try await rig.count("change", on: control.id).count == 2, "\(control): one change per click")
            }
            await rig.stop()
        }
    }

    @Test("a text field under its floating label: the click through the label focuses it", arguments: Route.allCases)
    func floatingLabel(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route, cap: ActionabilityLoop.defaultCap)
            try await rig.reset()
            let outcome = try await rig.click(try rig.ref("textbox", "Home city"))
            #expect(outcome.actionability?.attempts == 1, "\(String(describing: outcome.actionability))")
            let events = try await rig.events()
            #expect(try await rig.focused() == "city", "the field is not focused: \(events)")
            #expect(try await rig.count("pointerdown", on: "cityLabel").count == 1)
            await rig.stop()
        }
    }

    @Test("covers that are not the control's own label are refused naming the cover: a banner, another control's label, a link inside its label",
          arguments: Route.allCases)
    func otherCovers(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route)
            let before = try await rig.checked()
            let cases: [(role: String, name: String, coverRole: String, coverName: String?, coverTag: String)] = [
                ("checkbox", "Behind banner", "dialog", "Cookie choices", "div#banner"),
                ("checkbox", "Under another label", "", nil, "label#otherLabel"),
                ("checkbox", "I accept the Terms of use", "link", "Terms of use", "a#termsLink"),
            ]
            for item in cases {
                let ref = try rig.ref(item.role, item.name)
                try await rig.reset()
                do throws(EngineError) {
                    _ = try await rig.click(ref)
                    Issue.record("\(item.name): the click went through")
                } catch {
                    guard case .notActionable(let failure) = error, case .covered(let cover) = failure.finding else {
                        Issue.record("\(item.name): not refused as covered: \(error)")
                        continue
                    }
                    #expect(failure.check == .receivesEvents && cover.tag == item.coverTag && !cover.containsTarget, "\(item.name): \(cover)")
                    if !item.coverRole.isEmpty { #expect(cover.role == item.coverRole, "\(item.name): \(cover)") }
                    if let name = item.coverName { #expect(cover.name == name, "\(item.name): \(cover)") }
                }
                #expect(try await rig.events() == [], "\(item.name): something reached the page")
            }
            #expect(try await rig.checked() == before, "a control changed")
            #expect((try await rig.json("window.__lc.state()") as? [String: Any])?["hash"] as? String == "", "the link was followed")
            await rig.stop()
        }
    }
}
