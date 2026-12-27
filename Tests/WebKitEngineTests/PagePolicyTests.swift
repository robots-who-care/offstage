import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// Page policies (ofs-vhe.17) in real, hidden engine tabs on the fixture pages: alerts accepted and
/// reported, confirms and prompts held until answered, calls on a paused page failing at once, the
/// pre-answer of one action, every dismissal path, subframes, popups, beforeunload, location and muting.
///
/// Every test ends by checking that no window of this process is visible, that no panel or modal
/// window exists (no dialog reached AppKit), that the app never became active and that the tab's web
/// view swallowed no beep. No test calls getUserMedia: WebKit asks the system for camera and microphone
/// access before it asks the UI delegate, so a call could raise a TCC prompt (docs/architecture.md,
/// "Page policies"). The delegate's media decision is tested in isolation in `TabDialogsTests`.
@MainActor
@Suite("Page policies in hidden tabs", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct PagePolicyTests {
    init() {
        _ = NSApplication.shared
        AppKitPatches.suppressAlertBeeps()
    }

    // MARK: Rig

    private struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let servers: [FixtureServer]
        var server: FixtureServer { servers[0] }
        var origin: String { "http://127.0.0.1:\(server.port)" }
    }

    private func rig(page: String?, holdLimit: Duration? = nil, pair: Bool = false) async throws -> Rig {
        let engine = WebKitEngine()
        if let holdLimit { engine.dialogHoldLimit = holdLimit }
        let servers: [FixtureServer]
        if pair {
            let (first, second) = try await FixtureServer.startPair()
            servers = [first, second]
        } else {
            servers = [try await FixtureServer.start()]
        }
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        if let page { _ = try await engine.navigate(tab, to: .url(servers[0].url(page)), timeout: .seconds(15)) }
        return Rig(engine: engine, session: session, tab: tab, view: try engine.webView(of: tab), servers: servers)
    }

    /// Nothing reached AppKit: no visible window, no panel, no modal session, no activation, no beep.
    private func finish(_ rig: Rig, views: [WKWebView] = []) {
        for server in rig.servers { server.stop() }
        #expect(NSApp.windows.allSatisfy { !$0.isVisible }, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(NSApp.modalWindow == nil, "a modal window was running")
        #expect(!NSApp.isActive)
        for view in [rig.view] + views {
            #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped")
        }
    }

    /// A page-world value as JSON, or nil when it is undefined or the page does not answer in time
    /// (as while a dialog holds it).
    private func pageJSON(_ view: WKWebView, _ expression: String, timeout: Duration = .seconds(3)) async -> String? {
        try? await awaitCallback("page value", timeout: timeout) { (done: @escaping @Sendable (String?) -> Void) in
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
            last = await pageJSON(view, "__fixture.get('\(key)')", timeout: .seconds(1))
            if last == expected { return last }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return last
    }

    /// Asks the page to open a dialog and does not wait for the script's reply: WebKit can deliver the
    /// reply after the dialog opens, and then only once it is answered.
    private func raise(_ kind: PageDialog.Kind, _ message: String, in view: WKWebView, defaultText: String? = nil) {
        view.callAsyncJavaScript("raise(kind, message, defaultText); return true",
                                 arguments: ["kind": kind.rawValue, "message": message, "defaultText": defaultText.map { $0 as Any } ?? NSNull()],
                                 in: nil, in: .page, completionHandler: nil)
    }

    /// The tab's oldest held dialog, waited for.
    private func heldDialog(in tab: TabID, of engine: WebKitEngine) async throws -> PageDialog {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if let dialog = try await engine.openDialogs(in: tab).first { return dialog }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw EngineError.timedOut(operation: "waiting for a held dialog")
    }

    /// The element's center, read from the page world (with a timeout, like every page read here).
    private func center(of selector: String, in view: WKWebView) async throws -> ElementTarget {
        let json = await pageJSON(view, """
            (() => { const r = document.querySelector('\(selector)').getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()
            """)
        let text = try #require(json, "the page did not answer")
        let point = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Double])
        return .point(x: point[0], y: point[1])
    }

    private func click(_ selector: String, _ rig: Rig, answering preAnswer: DialogPreAnswer? = nil) async throws -> ActionOutcome {
        let target = try await center(of: selector, in: rig.view)
        if let preAnswer {
            return try await rig.engine.perform(.click(target), answering: preAnswer, in: rig.tab, timeout: .seconds(10))
        }
        return try await rig.engine.perform(.click(target), in: rig.tab, timeout: .seconds(10))
    }

    private func dismissals(in notices: PageNotices) -> [(PageDialog, DialogDismissal)] {
        notices.events.compactMap { notice in
            guard case .dialogClosed(let dialog, .dismissed(let reason)) = notice else { return nil }
            return (dialog, reason)
        }
    }

    /// Expects `call` to fail with `blockedByDialog` naming `dialog`, within a second.
    private func expectBlocked<Value>(by dialog: PageDialog, _ label: String,
                                      _ call: () async throws(EngineError) -> Value) async {
        let start = ContinuousClock.now
        do {
            _ = try await call()
            Issue.record("\(label) ran while dialog \(dialog.id) was held")
        } catch {
            #expect(error == .blockedByDialog(dialog), "\(label): \(error)")
        }
        #expect(ContinuousClock.now - start < .seconds(1), "\(label) waited on the paused page")
    }

    // MARK: Alerts

    @Test("an alert is accepted at once and its text reported", .runLimit(.minutes(1)))
    func alertAccepted() async throws {
        let rig = try await rig(page: "dialogs.html")
        defer { finish(rig) }

        let outcome = try await click("#alertBtn", rig)
        #expect(outcome.openedDialog == nil)
        #expect(await waitForState(rig.view, "alert_returned", "true") == "true")
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        #expect(notices.openDialogs.isEmpty)
        guard case .dialogClosed(let dialog, .acceptedAlert)? = notices.events.first else {
            Issue.record("no alert notice: \(notices)")
            return
        }
        #expect(dialog.kind == .alert && dialog.message == "fx-alert" && dialog.tab == rig.tab)
        #expect(dialog.origin == rig.origin && dialog.isMainFrame)
        #expect(try await rig.engine.takePageNotices(in: rig.session).isEmpty, "notices are taken once")
    }

    // MARK: Held dialogs

    @Test("a confirm is held and reported, other calls on the tab fail at once naming it, and the answer reaches the page",
          .runLimit(.minutes(1)))
    func confirmHeld() async throws {
        let rig = try await rig(page: "dialogs.html")
        defer { finish(rig) }

        let start = ContinuousClock.now
        let outcome = try await click("#confirmBtn", rig)
        #expect(ContinuousClock.now - start < .seconds(5), "the click waited on the paused page")
        let dialog = try #require(outcome.openedDialog, "the click did not report the confirm")
        #expect(dialog.kind == .confirm && dialog.message == "fx-confirm" && dialog.origin == rig.origin && dialog.isMainFrame)
        #expect(try await rig.engine.openDialogs(in: rig.tab) == [dialog])
        #expect(try await rig.engine.takePageNotices(in: rig.session).openDialogs == [dialog])

        let engine = rig.engine, tab = rig.tab, address = rig.server.url("nav-target.html")
        await expectBlocked(by: dialog, "read") { () async throws(EngineError) in try await engine.read(tab, as: .text, timeout: .seconds(10)) }
        await expectBlocked(by: dialog, "snapshot") { () async throws(EngineError) in try await engine.read(tab, as: .snapshot, timeout: .seconds(10)) }
        await expectBlocked(by: dialog, "evaluate") { () async throws(EngineError) in
            try await engine.evaluate("return 1", arguments: [:], in: tab, timeout: .seconds(10))
        }
        await expectBlocked(by: dialog, "navigate") { () async throws(EngineError) in try await engine.navigate(tab, to: .url(address), timeout: .seconds(10)) }
        await expectBlocked(by: dialog, "perform") { () async throws(EngineError) in
            try await engine.perform(.click(.point(x: 5, y: 5)), in: tab, timeout: .seconds(10))
        }
        await expectBlocked(by: dialog, "reader bridge") { () async throws(EngineError) in try engine.readerBridge(for: tab) }
        #expect(try await engine.tabs(in: rig.session).count == 1, "listing tabs does not need the page")

        #expect(try await engine.answerDialog(.accept(), in: tab) == dialog)
        #expect(await waitForState(rig.view, "confirm_result", "true") == "true")
        #expect(try await engine.openDialogs(in: tab).isEmpty)
        #expect(try await engine.read(tab, as: .text, timeout: .seconds(10)).body.contains("confirm"))
        do {
            _ = try await engine.answerDialog(.accept(), in: tab)
            Issue.record("answered a dialog that was not held")
        } catch {
            guard case .invalidRequest = error else { Issue.record("unexpected \(error)"); return }
        }
    }

    @Test("a prompt is held with its default text and takes typed text, its default or Cancel", .runLimit(.minutes(1)))
    func promptHeld() async throws {
        let rig = try await rig(page: "dialogs.html")
        defer { finish(rig) }

        let dialog = try #require(try await click("#promptBtn", rig).openedDialog)
        #expect(dialog.kind == .prompt && dialog.message == "fx-prompt" && dialog.defaultText == "default")
        _ = try await rig.engine.answerDialog(.accept(promptText: "fx-typed"), in: rig.tab)
        #expect(await waitForState(rig.view, "prompt_result", "\"fx-typed\"") == "\"fx-typed\"")

        _ = try #require(try await click("#promptBtn", rig).openedDialog)
        _ = try await rig.engine.answerDialog(.accept(), in: rig.tab)
        #expect(await waitForState(rig.view, "prompt_result", "\"default\"") == "\"default\"")

        _ = try #require(try await click("#promptBtn", rig).openedDialog)
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        #expect(await waitForState(rig.view, "prompt_result", "null") == "null")
    }

    // MARK: Pre-answer

    @Test("a confirm covered by click acceptDialogs never pauses (dialog-confirm); a prompt is still held", .runLimit(.minutes(1)))
    func acceptDialogs() async throws {
        let rig = try await rig(page: "dialogs.html")
        defer { finish(rig) }

        let covered = try await click("#confirmBtn", rig, answering: .acceptDialogs)
        #expect(covered.openedDialog == nil)
        #expect(try await rig.engine.openDialogs(in: rig.tab).isEmpty)
        #expect(await waitForState(rig.view, "confirm_result", "true") == "true")
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        guard case .dialogClosed(let dialog, .answeredInAdvance(.accept(nil)))? = notices.events.first else {
            Issue.record("no answered-in-advance notice: \(notices)")
            return
        }
        #expect(dialog.message == "fx-confirm")

        let prompt = try await click("#promptBtn", rig, answering: .acceptDialogs)
        #expect(prompt.openedDialog?.kind == .prompt, "acceptDialogs does not answer prompts")
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)

        let uncovered = try await click("#confirmBtn", rig)
        #expect(uncovered.openedDialog?.kind == .confirm, "the pre-answer ended with its action")
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        #expect(await waitForState(rig.view, "confirm_result", "false") == "false")
    }

    // MARK: Dismissal paths

    @Test("an unanswered dialog is dismissed when its tab closes, and reported", .runLimit(.minutes(1)))
    func dismissedOnClose() async throws {
        let rig = try await rig(page: "page-policies.html")
        defer { finish(rig) }
        raise(.confirm, "fx-close", in: rig.view)
        let dialog = try await heldDialog(in: rig.tab, of: rig.engine)

        try await rig.engine.closeTab(rig.tab)
        let dismissed = dismissals(in: try await rig.engine.takePageNotices(in: rig.session))
        #expect(dismissed.map(\.0) == [dialog] && dismissed.map(\.1) == [.tabClosed])
    }

    @Test("an unanswered dialog is dismissed when the session unloads, and reported", .runLimit(.minutes(1)))
    func dismissedOnUnload() async throws {
        let rig = try await rig(page: "page-policies.html")
        defer { finish(rig) }
        raise(.prompt, "fx-unload", in: rig.view, defaultText: "d")
        let dialog = try await heldDialog(in: rig.tab, of: rig.engine)

        try await rig.engine.unload(rig.session, depth: .releasePages)
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        #expect(notices.openDialogs.isEmpty)
        let dismissed = dismissals(in: notices)
        #expect(dismissed.map(\.0) == [dialog] && dismissed.map(\.1) == [.sessionUnloaded])
    }

    @Test("an unanswered dialog is dismissed after the hold limit: the page sees Cancel, and it is reported", .runLimit(.minutes(1)))
    func dismissedAfterTimeout() async throws {
        let rig = try await rig(page: "page-policies.html", holdLimit: .milliseconds(500))
        defer { finish(rig) }
        raise(.confirm, "fx-timeout", in: rig.view)
        let dialog = try await heldDialog(in: rig.tab, of: rig.engine)

        #expect(await waitForState(rig.view, "result_confirm", "false") == "false")
        #expect(try await rig.engine.openDialogs(in: rig.tab).isEmpty)
        let dismissed = dismissals(in: try await rig.engine.takePageNotices(in: rig.session))
        #expect(dismissed.map(\.0) == [dialog] && dismissed.map(\.1) == [.timedOut])
    }

    @Test("a held dialog is dismissed when the page's process ends, and reported", .runLimit(.minutes(1)))
    func dismissedWhenProcessEnds() async throws {
        let rig = try await rig(page: "page-policies.html")
        defer { finish(rig) }
        raise(.confirm, "fx-crash", in: rig.view)
        let dialog = try await heldDialog(in: rig.tab, of: rig.engine)

        // SIGKILL to this tab's own web content process, as a crash or jetsam would end it. (A hard unload closes the
        // tab before it ends the process, so it reports `sessionUnloaded` instead; HardUnloadTests.)
        let pid: pid_t
        do {
            pid = try SPIWebView(rig.view).webContentProcessIdentifier()
        } catch {
            try await rig.engine.closeTab(rig.tab)
            Issue.record("cannot learn the page's process here: \(error)")
            return
        }
        try #require(pid > 0 && pid != getpid())
        #expect(kill(pid, SIGKILL) == 0)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if try await rig.engine.openDialogs(in: rig.tab).isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let dismissed = dismissals(in: try await rig.engine.takePageNotices(in: rig.session))
        #expect(dismissed.map(\.0) == [dialog] && dismissed.map(\.1) == [.processEnded])
    }

    // MARK: Where dialogs come from

    @Test("a dialog during the load ends the navigation at once, naming the dialog", .runLimit(.minutes(1)))
    func dialogDuringLoad() async throws {
        let rig = try await rig(page: nil)
        defer { finish(rig) }

        let start = ContinuousClock.now
        do {
            _ = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("page-policies.html?onload=confirm")), timeout: .seconds(20))
            Issue.record("the navigation finished while the page was paused")
        } catch {
            guard case .blockedByDialog(let dialog) = error else { Issue.record("unexpected \(error)"); return }
            #expect(dialog.message == "fx-onload-confirm" && dialog.kind == .confirm && dialog.tab == rig.tab)
        }
        #expect(ContinuousClock.now - start < .seconds(10), "the navigation waited for its timeout")
        _ = try await rig.engine.answerDialog(.accept(), in: rig.tab)
        #expect(await waitForState(rig.view, "onload_result", "true") == "true")
    }

    @Test("a cross-origin subframe's dialog belongs to its tab and names the frame's origin", .runLimit(.minutes(1)))
    func subframeDialog() async throws {
        let rig = try await rig(page: "page-policies.html?frame=cross", pair: true)
        defer { finish(rig) }
        #expect(await waitForState(rig.view, "child_loaded", "true") == "true")

        rig.view.callAsyncJavaScript("frames.child.postMessage({ raise: 'confirm', message: 'fx-frame-confirm' }, '*'); return true",
                                     in: nil, in: .page, completionHandler: nil)
        let dialog = try await heldDialog(in: rig.tab, of: rig.engine)
        #expect(dialog.tab == rig.tab && !dialog.isMainFrame && dialog.message == "fx-frame-confirm")
        #expect(dialog.origin == "http://localhost:\(rig.servers[1].port)")

        _ = try await rig.engine.answerDialog(.accept(), in: rig.tab)
        #expect(await waitForState(rig.view, "child_result", "true") == "true")
    }

    @Test("a popup's dialog belongs to the popup tab, pauses its opener's process, and is dismissed when the popup closes",
          .runLimit(.minutes(1)))
    func popupDialog() async throws {
        let rig = try await rig(page: "page-policies.html")
        let events = try await rig.engine.events(for: rig.session)
        _ = try await rig.engine.evaluate("window.open(address); return null",
                                          arguments: ["address": .string(rig.server.url("page-policies.html").absoluteString)],
                                          in: rig.tab, timeout: .seconds(10))
        var popup: TabID?
        for await event in events {
            if case .tabOpened(let opened, let opener) = event, opener == rig.tab { popup = opened; break }
        }
        let popupTab = try #require(popup)
        let popupView = try rig.engine.webView(of: popupTab)
        defer { finish(rig, views: [popupView]) }
        let deadline = ContinuousClock.now + .seconds(10)
        while await pageJSON(popupView, "typeof raise") != "\"function\"", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        raise(.confirm, "fx-popup-confirm", in: popupView)
        let dialog = try await heldDialog(in: popupTab, of: rig.engine)
        #expect(dialog.tab == popupTab && dialog.message == "fx-popup-confirm")
        #expect(try await rig.engine.openDialogs(in: rig.tab).isEmpty, "the opener holds no dialog itself")

        let engine = rig.engine, opener = rig.tab
        let shareProcess = try? SPIWebView(rig.view).webContentProcessIdentifier() == SPIWebView(popupView).webContentProcessIdentifier()
        if shareProcess != false {
            await expectBlocked(by: dialog, "opener read") { () async throws(EngineError) in
                try await engine.read(opener, as: .text, timeout: .seconds(10))
            }
        }

        try await engine.closeTab(popupTab)
        let dismissed = dismissals(in: try await engine.takePageNotices(in: rig.session))
        #expect(dismissed.map(\.0) == [dialog] && dismissed.map(\.1) == [.tabClosed])
        #expect(try await engine.read(opener, as: .text, timeout: .seconds(10)).body.contains("page policies"))
    }

    @Test("a second dialog on another tab while one is held: both are reported, each answered on its own tab",
          .runLimit(.minutes(1)))
    func secondDialogElsewhere() async throws {
        let rig = try await rig(page: "page-policies.html", pair: true)
        defer { finish(rig) }
        let other = try await rig.engine.openTab(in: rig.session)
        _ = try await rig.engine.navigate(other, to: .url(rig.servers[1].url("page-policies.html")), timeout: .seconds(15))
        let otherView = try rig.engine.webView(of: other)

        raise(.confirm, "fx-first", in: rig.view)
        let first = try await heldDialog(in: rig.tab, of: rig.engine)
        let samePID = try? SPIWebView(rig.view).webContentProcessIdentifier() == SPIWebView(otherView).webContentProcessIdentifier()
        try #require(samePID == false, "the two tabs share a web content process; the case needs two")

        raise(.prompt, "fx-second", in: otherView, defaultText: "two")
        let second = try await heldDialog(in: other, of: rig.engine)
        #expect(try await rig.engine.takePageNotices(in: rig.session).openDialogs == [first, second])

        _ = try await rig.engine.answerDialog(.accept(promptText: "fx-other"), in: other)
        #expect(await waitForState(otherView, "result_prompt", "\"fx-other\"") == "\"fx-other\"")
        #expect(try await rig.engine.openDialogs(in: rig.tab) == [first], "answering one tab leaves the other held")
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        #expect(await waitForState(rig.view, "result_confirm", "false") == "false")
    }

    /// Records, from inside an operation, whether it saw itself cancelled.
    private final class Observed: @unchecked Sendable { var cancelled: Bool? }

    /// An operation that sleeps (no page involved) and records whether it was cancelled.
    private func sleeper(_ observed: Observed) -> @MainActor () async throws(EngineError) -> Bool {
        { () async throws(EngineError) -> Bool in
            try? await Task.sleep(for: .seconds(30))
            observed.cancelled = Task.isCancelled
            return Task.isCancelled
        }
    }

    @Test("a call cut short by a dialog cancels its operation, and so does cancelling the caller", .runLimit(.minutes(1)))
    func operationCancelled() async throws {
        let rig = try await rig(page: nil)
        defer { finish(rig) }
        let session = try rig.engine.session(rig.session)
        let tab = try #require(session.tab(rig.tab))

        // The caller is cancelled: the operation sees it, as when it ran in the caller's own task.
        let callerGone = Observed()
        let start = ContinuousClock.now
        let call = Task { @MainActor in try await session.whileUnblocked(tab, sleeper(callerGone)) }
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        #expect(try await call.value, "the operation ran on uncancelled")
        #expect(ContinuousClock.now - start < .seconds(5))

        // A dialog cuts the call short: the call ends at once and the operation is cancelled behind it.
        let cutShort = Observed()
        let cut = Task { @MainActor in try await session.whileUnblocked(tab, sleeper(cutShort)) }
        try await Task.sleep(for: .milliseconds(100))
        var answers: [Bool] = []
        tab.dialogs.receive(.confirm, message: "fx-cut", frame: .init(origin: nil, isMainFrame: true), reply: .confirm { answers.append($0) })
        let held = try #require(tab.dialogs.openDialogs.first)
        do {
            _ = try await cut.value
            Issue.record("the call outlived the dialog")
        } catch {
            #expect(error as? EngineError == .blockedByDialog(held))
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while cutShort.cancelled == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(cutShort.cancelled == true, "the operation ran on behind the dialog")
        _ = try await rig.engine.answerDialog(.dismiss, in: rig.tab)
        #expect(answers == [false])
    }

    // MARK: beforeunload, permissions, silence

    @Test("beforeunload never blocks an agent navigation, and the warning is reported", .runLimit(.minutes(1)))
    func beforeunloadNeverBlocks() async throws {
        let rig = try await rig(page: "beforeunload.html")
        defer { finish(rig) }
        // A trusted click on the page body gives the page the user activation WebKit needs to ask.
        _ = try await rig.engine.perform(.click(.point(x: 640, y: 500)), in: rig.tab, timeout: .seconds(10))

        let start = ContinuousClock.now
        let outcome = try await rig.engine.navigate(rig.tab, to: .url(rig.server.url("nav-target.html")), timeout: .seconds(20))
        // A navigation held by an unanswered warning waits out its 20 s timeout and throws. The bound
        // leaves room for full-suite load: 6.4 s was seen in a full run (ofs-vhe.27 review).
        #expect(ContinuousClock.now - start < .seconds(15))
        #expect(outcome.url?.path == "/nav-target.html" && !outcome.isStillLoading)
        let notices = try await rig.engine.takePageNotices(in: rig.session)
        if SPIRegistry.isUsable(.beforeUnloadPanel) {
            // The page sets returnValue to '', so the message WebKit passes is empty (ofs-5uz.15 reports it when set).
            #expect(notices.events == [.leftDespiteWarning(tab: rig.tab, origin: rig.origin, message: "")], "\(notices.events)")
        } else {
            #expect(notices.isEmpty, "without the panel callback WebKit fires no beforeunload")
        }
    }

    /// Safe to call, from WebKit's source (docs/architecture.md, "Page policies", has the citations):
    /// WebCore asks for permission before it starts any location update (`Geolocation::startRequest`:
    /// "if we don't yet have permission, request for permission before calling startUpdating()"), and
    /// starts none unless permission is granted (`Geolocation::setIsAllowed`). The permission request
    /// waits in the page while the page is not visible (`GeolocationController::requestPermission`
    /// queues it in `m_pendingPermissionRequest`; `activityStateDidChange` sends it once visible). A
    /// visible page's request goes to the UI delegate before anything touches location services
    /// (`UIDelegate::UIClient::decidePolicyForGeolocationPermissionRequest`), and `TabUIDelegate`
    /// denies it (tested in isolation in `TabDialogsTests`; no test hosts a page live).
    ///
    /// The request's own timer does not run while permission is pending, so the wait below outlasts the
    /// fixture's 3 s timeout: an answer of any kind (a timeout, a refusal, a position) fails the test.
    @Test("a hidden page's location request waits in the page: no prompt, no panel, no position", .runLimit(.minutes(1)))
    func geolocationWhileHidden() async throws {
        let rig = try await rig(page: "permissions.html")
        defer { finish(rig) }

        _ = try await click("#geo", rig)
        #expect(await waitForState(rig.view, "geo_requested", "true") == "true")
        try await Task.sleep(for: .milliseconds(3500))
        #expect(await pageJSON(rig.view, "__fixture.get('geo_result')") == nil, "the request was answered while hidden")
        #expect(try await rig.engine.takePageNotices(in: rig.session).isEmpty)
    }

    /// Reading the properties asks for nothing. The factory pins WebKit's `MediaDevicesEnabled` off
    /// (`permissions.media-devices-off`), and without the SPI WebKit's default is off outside Safari, so
    /// pages in Offstage cannot ask for the camera or microphone at all; this fails, and flags the
    /// system-prompt risk, if a WebKit update or a preference ever exposes them.
    @Test("pages have no camera or microphone API (read without calling anything)", .runLimit(.minutes(1)))
    func noCaptureAPI() async throws {
        let rig = try await rig(page: "page-policies.html")
        defer { finish(rig) }
        #expect(SPIRegistry.isUsable(.mediaDevicesOff), "the pin is unavailable: only WebKit's default keeps getUserMedia away")
        #expect(SPIConfiguration.isMediaDevicesEnabled(in: rig.view.configuration.preferences) == false)

        let exposure = await pageJSON(rig.view, """
            ({ secure: window.isSecureContext, mediaDevices: typeof navigator.mediaDevices,
               legacy: typeof navigator.getUserMedia, webkitLegacy: typeof navigator.webkitGetUserMedia })
            """)
        let json = try #require(exposure)
        let fields = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(fields["secure"] as? Bool == true, "the fixture origin is a secure context, so the API would show if enabled")
        #expect(fields["mediaDevices"] as? String == "undefined")
        #expect(fields["legacy"] as? String == "undefined")
        #expect(fields["webkitLegacy"] as? String == "undefined")
    }

    @Test("tabs and page-opened popups start muted, with no camera or microphone API", .runLimit(.minutes(1)))
    func muted() async throws {
        let rig = try await rig(page: "page-policies.html")
        let events = try await rig.engine.events(for: rig.session)
        _ = try await rig.engine.evaluate("window.open(address); return null",
                                          arguments: ["address": .string(rig.server.url("nav-target.html").absoluteString)],
                                          in: rig.tab, timeout: .seconds(10))
        var popup: TabID?
        for await event in events {
            if case .tabOpened(let opened, _) = event { popup = opened; break }
        }
        let popupView = try rig.engine.webView(of: try #require(popup))
        defer { finish(rig, views: [popupView]) }

        #expect(try await rig.engine.isAudioMuted(of: rig.session))
        for view in [rig.view, popupView] {
            // The popup's configuration is the one WebKit handed over; the factory pins it too.
            #expect(SPIConfiguration.isMediaDevicesEnabled(in: view.configuration.preferences) == false)
            switch PageAudioMuting.method {
            case .pageMute: #expect(try SPIWebView(view).isPageAudioMuted())
            case .playbackSuspension: #expect(view.configuration.mediaTypesRequiringUserActionForPlayback == .all)
            }
        }
    }
}
