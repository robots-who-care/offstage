import AppKit
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The two `@_spi(Check)` hooks the in-app input gate drives the product through (ofs-vhe.21): the file choosers a tab
/// refused, and one engine's own "treat these symbols as missing" list for the gate's red proof, which must leave the
/// process-wide registry alone (ofs-faf.34) and so needs no registry stub. Sessions are unloaded with `.releasePages`,
/// as the gate does: these tests end no process. (A hard unload ends the network process every engine in the test
/// process shares when no engine has a page loaded, which fails other suites' loads; see `HardUnloadTests`.)
@MainActor
@Suite("Gate product hooks", .registryIsolated, .timeLimit(.hangBackstop))
struct GateProductHookTests {
    init() { _ = NSApplication.shared }

    @Test("refusedFileChoosers(in:) counts the choosers the tab's delegate canceled; an unknown tab is an error",
          .runLimit(.minutes(1)))
    func refusedFileChoosersCount() async throws {
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        #expect(try engine.refusedFileChoosers(in: tab) == 0)
        let delegate = try #require(try engine.webView(of: tab).uiDelegate as? TabUIDelegate)
        var answers: [[URL]?] = []
        delegate.fileChoosers.receive(FileChooserRequest(), frame: nil, reply: TabFileChoosers.Reply { answers.append($0) })
        delegate.fileChoosers.dismissAll(because: .tabClosed)
        #expect(answers.count == 1 && answers.first == .some(nil))
        #expect(try engine.refusedFileChoosers(in: tab) == 1)
        #expect(throws: EngineError.self) { try engine.refusedFileChoosers(in: TabID("no-such-tab")) }
        try await engine.unload(session, depth: .releasePages)
    }

    @Test("treatAsMissing rules the SPI route out in that engine only: a pinned click is the named no-route error and reaches nothing, while another engine and the registry are unchanged",
          .runLimit(.minutes(1)))
    func treatAsMissingIsPerEngine() async throws {
        let usableBefore = SPIRegistry.isUsable(.interactionClick)
        try #require(usableBefore, "the environment's registry has the interaction SPI")
        let server = try await LoopbackServer.start()
        defer { server.stop() }

        let red = WebKitEngine()
        red.pinInputRoute(.spi)
        red.treatAsMissing(SPIDisableList(entries: ["_performInteraction:"]))
        let green = WebKitEngine()
        green.pinInputRoute(.spi)
        green.treatAsMissing(SPIDisableList(entries: [])) // an empty list changes nothing

        for (engine, expectsRoute) in [(red, false), (green, true)] {
            let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
            let tab = try await engine.openTab(in: session)
            _ = try await engine.navigate(tab, to: .url(server.url("/select")), timeout: .seconds(15))
            let content = try await engine.read(tab, as: .snapshot, timeout: .seconds(10))
            let ref = try #require(content.snapshot?.lines.first { $0.name == "FxBox" }?.ref)
            let result: Result<ActionOutcome, EngineError>
            do {
                result = .success(try await engine.perform(.click(.ref(ref)), in: tab, timeout: .seconds(10)))
            } catch {
                result = .failure(error)
            }
            let downs = try await engine.evaluate("return document.getElementById('box').dataset.downs", arguments: [:], in: tab, timeout: .seconds(5))
            if expectsRoute {
                guard case .success(let outcome) = result else { Issue.record("the green engine's click failed: \(result)"); continue }
                #expect(outcome.route == .spi && outcome.failedRoutes.isEmpty)
                #expect(downs == .string("1"))
            } else {
                guard case .failure(.capabilityUnavailable(let detail, .noInputRoute)) = result else {
                    Issue.record("not the named no-route error: \(result)"); continue
                }
                #expect(detail.contains("input.interaction.click"), "\(detail)")
                #expect(downs == .string("0"), "nothing reached the page")
            }
            try await engine.unload(session, depth: .releasePages)
        }
        #expect(SPIRegistry.isUsable(.interactionClick) == usableBefore)
    }
}
