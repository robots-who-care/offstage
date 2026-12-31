import AppKit
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Without `popups.menu-gate` a hidden session must refuse to open a `<select>` menu (ofs-b29).
/// The gate is stubbed in each test's own engine (`RegistrySwap.ownFeatures()`) the way `OFFSTAGE_SPI_DISABLE` does at
/// launch for the process; the process-wide gate itself stays installed, so a refusal that failed would still be caught.
/// Every test counts the menus that begin tracking and requires zero, and the page's own mousedown
/// counters show whether an action reached it.
/// Its engines are pinned to the SPI route (`InputRouter.spiOnly`, ofs-vhe.10), where the refusal is
/// made; one test also checks that the router's automatic mode never retries it by script.
@MainActor
@Suite("Select menu refusal", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PickerRefusalTests {
    init() { _ = NSApplication.shared }

    private struct Rig {
        let engine: WebKitEngine
        let server: LoopbackServer
        let tab: TabID
        /// The engine's own SPI view: it reads the registry until a test stubs it.
        let features: SPIFeatures
    }

    private func rig(routing: InputRouter = .spiOnly) async throws -> Rig {
        let features = RegistrySwap.ownFeatures()
        let engine = WebKitEngine(spiFeatures: features)
        engine.inputRouter = routing
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let server = try await LoopbackServer.start()
        _ = try await engine.navigate(tab, to: .url(server.url("/select")), timeout: .seconds(15))
        return Rig(engine: engine, server: server, tab: tab, features: features)
    }

    private func center(of id: String, _ rig: Rig) async throws -> ElementTarget {
        let script = "const r = document.getElementById(id).getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2];"
        guard case .array(let values) = try await rig.engine.evaluate(script, arguments: ["id": .string(id)], in: rig.tab, timeout: .seconds(5)),
              case .number(let x) = values[0], case .number(let y) = values[1] else { throw EngineError.scriptFailed("no rect for \(id)") }
        return .point(x: x, y: y)
    }

    private func mousedownCount(_ id: String, _ rig: Rig) async throws -> Int {
        let script = "return document.getElementById(id).dataset.downs"
        guard case .string(let count) = try await rig.engine.evaluate(script, arguments: ["id": .string(id)], in: rig.tab, timeout: .seconds(5))
        else { return -1 }
        return Int(count) ?? -1
    }

    /// The node id WebKit's extraction gives the element with this accessible label.
    private func node(labeled label: String, _ rig: Rig) async throws -> String {
        let view = try rig.engine.webView(of: rig.tab)
        let extraction = try await SPIWebView(view).extractText(ExtractionRequest())
        let line = try #require(extraction.text.split(separator: "\n").first { $0.contains(label) && $0.contains("uid=") })
        let range = try #require(line.range(of: #"uid=([^\s,\]\)"']+)"#, options: .regularExpression))
        return String(line[range].dropFirst("uid=".count))
    }

    /// Stubs the menu gate in the rigs' engines alone for the duration of `body`.
    private func withMenuGateDisabled(in rigs: [Rig], _ body: () async throws -> Void) async throws {
        for rig in rigs { RegistrySwap.stub(disabling: .popupMenuGate, in: rig.features) }
        defer { for rig in rigs { RegistrySwap.restore(rig.features) } }
        #expect(rigs.allSatisfy { !$0.features.isUsable(.popupMenuGate) })
        try await body()
    }

    @Test("with the gate stubbed, a click on a select is a capability error and nothing reaches the page, also with the router's fallthrough on")
    func clickOnSelectIsRefused() async throws {
        let rig = try await rig()
        defer { rig.server.stop() }
        // The router's automatic mode, SPI then script: the menu gate's refusal is an answer, never retried by script.
        let automatic = try await self.rig(routing: .standard)
        defer { automatic.server.stop() }
        let watch = MenuWatch()
        let netBefore = NativePopupSuppression.safetyNetCancellationCount
        let target = try await center(of: "menu", rig)
        let automaticTarget = try await center(of: "menu", automatic)

        try await withMenuGateDisabled(in: [rig, automatic]) {
            for (each, point) in [(rig, target), (automatic, automaticTarget)] {
                let error = await #expect(throws: EngineError.self) {
                    try await each.engine.perform(.click(point), in: each.tab, timeout: .seconds(5))
                }
                guard case .capabilityUnavailable(let detail, let gap)? = error else {
                    Issue.record("not a capability error: \(String(describing: error))"); return
                }
                #expect(detail.contains("popups.menu-gate"))
                #expect(gap == .menuGate, "the SPI route's own refusal, not the script route's: \(gap)")
            }
        }

        #expect(try await mousedownCount("menu", rig) == 0, "the click must not reach the page")
        #expect(try await mousedownCount("menu", automatic) == 0, "no script click after the refusal")
        #expect(watch.trackingStarts == 0)
        #expect(NativePopupSuppression.safetyNetCancellationCount == netBefore)
    }

    @Test("with the gate stubbed, a key press into a focused select is refused too")
    func keyPressIntoSelectIsRefused() async throws {
        let rig = try await rig()
        defer { rig.server.stop() }
        let watch = MenuWatch()
        _ = try await rig.engine.evaluate("document.getElementById('menu').focus()", arguments: [:], in: rig.tab, timeout: .seconds(5))

        try await withMenuGateDisabled(in: [rig]) {
            let error = await #expect(throws: EngineError.self) {
                try await rig.engine.perform(.press(keys: "ArrowDown", target: nil), in: rig.tab, timeout: .seconds(5))
            }
            guard case .capabilityUnavailable(_, .menuGate)? = error else { Issue.record("not the menu gate's refusal: \(String(describing: error))"); return }
        }

        #expect(watch.trackingStarts == 0)
    }

    @Test("with the gate stubbed, a click on an ordinary element still goes through")
    func clickOnBoxPasses() async throws {
        let rig = try await rig()
        defer { rig.server.stop() }
        let target = try await center(of: "box", rig)

        try await withMenuGateDisabled(in: [rig]) {
            _ = try await rig.engine.perform(.click(target), in: rig.tab, timeout: .seconds(5))
        }

        #expect(try await mousedownCount("box", rig) == 1)
    }

    @Test("with the gate in place, a click on a select is not refused")
    func clickOnSelectPassesWithGate() async throws {
        let rig = try await rig()
        defer { rig.server.stop() }
        let watch = MenuWatch()
        let target = try await center(of: "menu", rig)

        _ = try await rig.engine.perform(.click(target), in: rig.tab, timeout: .seconds(5))

        #expect(watch.trackingStarts == 0)
        #expect(NativePopupSuppression.menuRefusalDetail == nil)
        #expect(NativePopupSuppression.menuRefusalDetail(for: try rig.engine.webView(of: rig.tab)) == nil)
    }

    @Test("with the gate stubbed, a click or key press by node id on a select is refused and the marker is removed")
    func nodeTargetOnSelectIsRefused() async throws {
        let rig = try await rig()
        defer { rig.server.stop() }
        let watch = MenuWatch()
        let uid = try await node(labeled: "FxMenu", rig)

        try await withMenuGateDisabled(in: [rig]) {
            for action in [PageAction.click(.node(uid)), .press(keys: "ArrowDown", target: .node(uid))] {
                let error = await #expect(throws: EngineError.self) {
                    try await rig.engine.perform(action, in: rig.tab, timeout: .seconds(5))
                }
                guard case .capabilityUnavailable(let detail, .menuGate)? = error else { Issue.record("not the menu gate's refusal: \(String(describing: error))"); return }
                #expect(detail.contains("popups.menu-gate"))
            }
        }

        #expect(try await mousedownCount("menu", rig) == 0, "the click must not reach the page")
        #expect(watch.trackingStarts == 0)
        let leftover = try await rig.engine.evaluate("return document.querySelectorAll('[data-offstage-ref]').length", arguments: [:], in: rig.tab, timeout: .seconds(5))
        #expect(leftover == .number(0), "the marker attribute must be removed")
    }

    @Test("with the gate stubbed, a click by node id on an ordinary element still goes through")
    func nodeTargetOnBoxPasses() async throws {
        let rig = try await rig()
        defer { rig.server.stop() }
        let uid = try await node(labeled: "FxBox", rig)

        try await withMenuGateDisabled(in: [rig]) {
            _ = try await rig.engine.perform(.click(.node(uid)), in: rig.tab, timeout: .seconds(5))
        }

        #expect(try await mousedownCount("box", rig) == 1)
    }
}
