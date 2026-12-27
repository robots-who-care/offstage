import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The dialog tool's engine call (ofs-vhe.27), `answerDialog(_:in:thenWaiting:)`, in real hidden tabs on
/// `dialog-tool.html`: the page sees the answer, a load the answer starts is followed to its end, a
/// second dialog ends the wait at once, and an answer that starts nothing returns after the start window.
///
/// Each page opens its dialog from its load handler, so the navigate that loads it fails at once with
/// `blockedByDialog`, as the agent sees it. Every test ends with the page-policy checks: no visible
/// window, no panel or modal window, the app never active, no beep.
@MainActor
@Suite("Dialog answers in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct DialogAnswerTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    /// Wider than the tool's half second: these tests run beside others at low priority.
    private let wait = DialogLoadWait(startWindow: .seconds(2), timeout: .seconds(15))

    private struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let server: FixtureServer
    }

    private func rig() async throws -> Rig {
        let engine = WebKitEngine()
        let server = try await FixtureServer.start()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        return Rig(engine: engine, session: session, tab: tab, view: try engine.webView(of: tab), server: server)
    }

    private func finish(_ rig: Rig) {
        rig.server.stop()
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: rig.view) == 0, "the page beeped")
    }

    /// Loads `dialog-tool.html?<query>` and returns the dialog its load handler holds.
    private func open(_ query: String, in rig: Rig) async throws -> PageDialog {
        do {
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("dialog-tool.html?\(query)")), timeout: .seconds(20))
        } catch .blockedByDialog(let dialog) {
            return dialog
        }
        throw EngineError.invalidRequest("the page loaded without holding a dialog")
    }

    /// A page-world value as JSON, or nil when it is undefined or the page does not answer in time.
    private func pageJSON(_ view: WKWebView, _ expression: String) async -> String? {
        try? await awaitCallback("page value", timeout: .seconds(2)) { (done: @escaping @Sendable (String?) -> Void) in
            view.callAsyncJavaScript("return JSON.stringify(\(expression))", arguments: [:], in: nil, in: .page) { result in
                done((try? result.get()) as? String)
            }
        }
    }

    /// The fixture state `key` as JSON, waited for until it equals `expected` or 5 s pass.
    private func waitForState(_ view: WKWebView, _ key: String, _ expected: String) async -> String? {
        let deadline = ContinuousClock.now + .seconds(5)
        var last: String?
        while ContinuousClock.now < deadline {
            last = await pageJSON(view, "__fixture.get('\(key)')")
            if last == expected { return last }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return last
    }

    @Test("accept and dismiss a held confirm: the page sees true, then false; no load, so the call ends after the start window",
          .runLimit(.minutes(1)))
    func confirm() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        let held = try await open("ask=confirm", in: rig)
        #expect(held.kind == .confirm && held.message == "fx-confirm" && held.tab == rig.tab)
        let started = ContinuousClock.now
        let accepted = try await rig.engine.answerDialog(.accept(), in: rig.tab, thenWaiting: wait)
        let elapsed = ContinuousClock.now - started
        #expect(accepted == DialogAnswerOutcome(answered: held, next: .noLoad))
        #expect(elapsed >= wait.startWindow && elapsed < wait.startWindow + .seconds(3), "waited \(elapsed)")
        #expect(await waitForState(rig.view, "confirm_result", "true") == "true")
        #expect(try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10)).body.contains("confirm returned true"))

        let again = try await open("ask=confirm&message=fx-again", in: rig)
        #expect(try await rig.engine.answerDialog(.dismiss, in: rig.tab, thenWaiting: wait).next == .noLoad)
        #expect(again.message == "fx-again")
        #expect(await waitForState(rig.view, "confirm_result", "false") == "false")
        #expect(try await rig.engine.openDialogs(in: rig.tab).isEmpty)
    }

    @Test("a prompt gets the typed text, its default when none is given, null on dismiss", .runLimit(.minutes(1)))
    func prompt() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        let held = try await open("ask=prompt&default=fx-default", in: rig)
        #expect(held.kind == .prompt && held.message == "fx-prompt" && held.defaultText == "fx-default")
        _ = try await rig.engine.answerDialog(.accept(promptText: "fx-typed"), in: rig.tab, thenWaiting: wait)
        #expect(await waitForState(rig.view, "prompt_result", "\"fx-typed\"") == "\"fx-typed\"")
        #expect(try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10)).body.contains("prompt returned \"fx-typed\""))

        _ = try await open("ask=prompt&default=fx-default", in: rig)
        _ = try await rig.engine.answerDialog(.accept(), in: rig.tab, thenWaiting: wait)
        #expect(await waitForState(rig.view, "prompt_result", "\"fx-default\"") == "\"fx-default\"")

        _ = try await open("ask=prompt", in: rig)
        _ = try await rig.engine.answerDialog(.accept(), in: rig.tab, thenWaiting: wait)
        #expect(await waitForState(rig.view, "prompt_result", "\"\"") == "\"\"", "no default: OK sends an empty string")

        _ = try await open("ask=prompt&default=fx-default", in: rig)
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab, thenWaiting: wait)
        #expect(await waitForState(rig.view, "prompt_result", "null") == "null")
    }

    @Test("an answer that submits a form: the load it starts is followed to its end and reported with its URL and title",
          .runLimit(.minutes(1)))
    func submitLoads() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        let held = try await open("ask=submit", in: rig)
        let outcome = try await rig.engine.answerDialog(.accept(), in: rig.tab, thenWaiting: wait)
        #expect(outcome.answered == held)
        guard case .loaded(let navigation) = outcome.next else {
            Issue.record("no load reported: \(outcome.next)")
            return
        }
        #expect(navigation.url == rig.server.url("nav-target.html?from=dialog"))
        #expect(navigation.title == "Fixture nav target")
        #expect(navigation.statusCode == 200 && !navigation.isStillLoading)
        #expect(try await rig.engine.tabs(in: rig.session).first?.url == rig.server.url("nav-target.html?from=dialog"))

        _ = try await open("ask=submit", in: rig)
        #expect(try await rig.engine.answerDialog(.dismiss, in: rig.tab, thenWaiting: wait).next == .noLoad, "Cancel submits nothing")
        #expect(await waitForState(rig.view, "confirm_result", "false") == "false")
    }

    @Test("an answer whose load fails reports the failure; the answer stands", .runLimit(.minutes(1)))
    func submitFails() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        _ = try await open("ask=submit&to=/no-such-page.html", in: rig)
        let outcome = try await rig.engine.answerDialog(.accept(), in: rig.tab, thenWaiting: wait)
        guard case .loadFailed(.httpStatus(404, _, _)) = outcome.next else {
            Issue.record("expected a 404 load failure: \(outcome.next)")
            return
        }
        #expect(try await rig.engine.openDialogs(in: rig.tab).isEmpty)
    }

    /// Closing a tab detaches its navigation delegate, so WebKit's report of the cancelled load never
    /// arrives: the close itself ends the wait, which would otherwise run to its timeout.
    @Test("a tab closed while the wait follows a load ends the wait at once, not at its timeout", .runLimit(.minutes(1)))
    func tabClosedDuringLoad() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        _ = try await open("ask=submit&to=/delay/8000", in: rig)
        let engine = rig.engine, tab = rig.tab, wait = wait
        let answering = Task { @MainActor in try await engine.answerDialog(.accept(), in: tab, thenWaiting: wait) }
        // The form's load is under way once the web view names the slow address (the server holds it 8 s).
        let deadline = ContinuousClock.now + .seconds(5)
        while rig.view.url?.path != "/delay/8000", ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(rig.view.url?.path == "/delay/8000", "the answer started no load")
        try await Task.sleep(for: .milliseconds(100))
        let closed = ContinuousClock.now
        try await engine.closeTab(tab)
        let outcome = try await answering.value
        #expect(ContinuousClock.now - closed < .seconds(2), "the wait outlived its tab by \(ContinuousClock.now - closed)")
        guard case .loadFailed(.navigationFailed(let message)) = outcome.next else {
            Issue.record("expected the closed tab to fail the load: \(outcome.next)")
            return
        }
        #expect(message == "the tab closed before the page finished loading")
        #expect(try await engine.tabs(in: rig.session).isEmpty)
    }

    @Test("a second dialog the page opens after the answer ends the wait at once and is reported held", .runLimit(.minutes(1)))
    func secondDialog() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        let first = try await open("ask=twice", in: rig)
        let started = ContinuousClock.now
        let outcome = try await rig.engine.answerDialog(.accept(), in: rig.tab, thenWaiting: wait)
        #expect(ContinuousClock.now - started < wait.startWindow, "the wait did not end when the second dialog opened")
        #expect(outcome.answered == first && first.message == "fx-first")
        guard case .heldDialog(let second) = outcome.next else {
            Issue.record("the second dialog was not reported: \(outcome.next)")
            return
        }
        #expect(second.kind == .prompt && second.message == "fx-second" && second.tab == rig.tab && second.id > first.id)
        #expect(try await rig.engine.openDialogs(in: rig.tab) == [second])
        #expect(try await rig.engine.takePageNotices(in: rig.session).openDialogs == [second])

        #expect(try await rig.engine.answerDialog(.accept(promptText: "fx-name"), in: rig.tab, thenWaiting: wait)
                == DialogAnswerOutcome(answered: second, next: .noLoad))
        #expect(await waitForState(rig.view, "twice_result", "[true,\"fx-name\"]") == "[true,\"fx-name\"]")
    }

    @Test("nothing held: invalidRequest, and the page is untouched", .runLimit(.minutes(1)))
    func nothingHeld() async throws {
        let rig = try await rig()
        defer { finish(rig) }

        _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("dialog-tool.html")), timeout: .seconds(20))
        do {
            _ = try await rig.engine.answerDialog(.accept(), in: rig.tab, thenWaiting: wait)
            Issue.record("answered a dialog that was not held")
        } catch {
            #expect(error == .invalidRequest("no confirm or prompt is open on tab \(rig.tab)"))
        }
        #expect(try await rig.engine.read(rig.tab, as: .text, timeout: .seconds(10)).body.contains("no answer yet"))
    }
}
