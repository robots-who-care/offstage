import AppKit
import Foundation
import MCPTools
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The input router (ofs-vhe.10): the order it takes the routes in, the fallthrough table, the outcomes it gives, and the
/// route-agnostic input suite on each forced route.
///
/// Two kinds of test. The table tests drive the router with scripted drivers on a hidden product tab that loads nothing,
/// so each row of the fallthrough table is checked exactly, whatever this Mac's capability record says. The page tests run
/// hidden product tabs (`WebKitEngine`, windowless views from `WebViewFactory` with beep and native popup suppression) on
/// the loopback fixture `script-input.html`, with the router set per engine (`WebKitEngine.inputRouter`): a forced mode, or
/// a driver that fails on purpose, never a swap of the process-wide registry. They run under the suite's `.registryIsolated`
/// trait, because their reads join through the environment's registry, which a stubbing test elsewhere changes (ofs-faf.34), and
/// they end with `ScriptInputTests.Rig.stop`'s checks: no window or panel, never active, no beep, no menu or popover
/// stopped, no file chooser.
@MainActor
@Suite("Input router", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct InputRouterTests {
    init() { _ = NSApplication.shared }

    // MARK: Drivers for the tests

    @MainActor
    final class CallCount {
        var value = 0
    }

    /// A driver that runs `body` when called, inside the router's attempt (so `InputAttempt.willSend` and `routeCannot`
    /// report to it as a real driver's code would).
    struct ScriptedDriver: InputDriver {
        let route: ActionRoute
        var unavailable: String?
        let calls = CallCount()
        let body: @MainActor () async throws(EngineError) -> ActionOutcome

        init(_ route: ActionRoute, unavailable: String? = nil, body: @escaping @MainActor () async throws(EngineError) -> ActionOutcome) {
            self.route = route
            self.unavailable = unavailable
            self.body = body
        }

        func unavailability(for action: PageAction, in context: InputRouteContext) -> String? { unavailable }

        func perform(_ action: PageAction, in tab: WebKitTab, sensitivity: ActionSensitivity,
                     redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome {
            calls.value += 1
            return try await body()
        }
    }

    /// A real driver, counted.
    struct SpyDriver: InputDriver {
        let inner: any InputDriver
        let calls = CallCount()

        var route: ActionRoute { inner.route }

        func unavailability(for action: PageAction, in context: InputRouteContext) -> String? {
            inner.unavailability(for: action, in: context)
        }

        func perform(_ action: PageAction, in tab: WebKitTab, sensitivity: ActionSensitivity,
                     redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome {
            calls.value += 1
            return try await inner.perform(action, in: tab, sensitivity: sensitivity, redact: redact, timeout: timeout)
        }
    }

    /// The SPI driver failing on purpose: before it sends anything, or after the real SPI driver has sent the action.
    struct FailingSPIDriver: InputDriver {
        enum Failure {
            /// WebKit refusing the interaction, reported as the input actor reports it.
            case refusedBeforeSending
            /// A timeout with nothing sent (a page call before the input that never answered).
            case timeoutBeforeSending
            /// The real SPI driver sends the action, then the call times out.
            case timeoutAfterSending
        }

        let failure: Failure
        var route: ActionRoute { .spi }

        func unavailability(for action: PageAction, in context: InputRouteContext) -> String? {
            SPIInputDriver().unavailability(for: action, in: context)
        }

        func perform(_ action: PageAction, in tab: WebKitTab, sensitivity: ActionSensitivity,
                     redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome {
            switch failure {
            case .refusedBeforeSending:
                throw InputAttempt.routeCannot(.refusedByWebKit, .actionFailed("interaction: injected refusal"))
            case .timeoutBeforeSending:
                throw .timedOut(operation: "injected page call")
            case .timeoutAfterSending:
                _ = try await SPIInputDriver().perform(action, in: tab, sensitivity: sensitivity, redact: redact, timeout: timeout)
                throw .timedOut(operation: "interaction")
            }
        }
    }

    // MARK: Table rig

    /// A hidden product tab with nothing loaded: the table tests' drivers never touch it.
    private func blankTab() async throws -> (WebKitEngine, WebKitTab) {
        let engine = WebKitEngine()
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let id = try await engine.openTab(in: session)
        let tab = try #require(try engine.session(session).tab(id))
        return (engine, tab)
    }

    private static let succeeded = ActionOutcome(summary: "done")

    /// The table's redactor: the one secret the rows use becomes `[redacted]`, as the engine's redactor would make it.
    private static let redactSecret: @Sendable (String) -> String = { $0.replacingOccurrences(of: "s3cret", with: "[redacted]") }

    private func run(_ router: InputRouter, on tab: WebKitTab, _ action: PageAction = .click(.ref("1")),
                     sensitivity: ActionSensitivity = .ordinary, timeout: Duration = .seconds(5),
                     redact: @escaping @Sendable (String) -> String = InputRouterTests.redactSecret,
                     attempt: InputAttempt = InputAttempt()) async -> Result<ActionOutcome, EngineError> {
        do throws(EngineError) {
            return .success(try await router.perform(action, in: tab, sensitivity: sensitivity, redact: redact, timeout: timeout,
                                                     attempt: attempt))
        } catch {
            return .failure(error)
        }
    }

    // MARK: Order

    @Test("the order: SPI, NSEvent, script in automatic mode, each left out when it cannot take the action (NSEvent with no window here); one route when forced",
          .runLimit(.minutes(1)))
    func order() {
        let all = InputRouter(isUsable: { _ in true })
        let click = PageAction.click(.ref("1"))
        #expect(all.drivers.map(\.route) == [.spi, .nsevent, .script])
        #expect(all.plan(for: click, textExtractionEnabled: true).routes == [.spi, .script])
        #expect(InputRouter(mode: .only(.spi), isUsable: { _ in true }).plan(for: click, textExtractionEnabled: true).routes == [.spi])
        #expect(InputRouter(mode: .only(.script)).plan(for: click, textExtractionEnabled: true).routes == [.script])
        #expect(InputRouter.withoutInteractionSPI.plan(for: click, textExtractionEnabled: true).routes == [.script])
        #expect(all.plan(for: click, textExtractionEnabled: false).routes == [.script], "no text extraction: no SPI input")
        // A key press: the script route presses no keys, so the SPI route alone, or none.
        let press = PageAction.press(keys: "a", target: .ref("1"))
        #expect(all.plan(for: press, textExtractionEnabled: true).routes == [.spi])
        let pressPlan = InputRouter.withoutInteractionSPI.plan(for: press, textExtractionEnabled: true)
        #expect(pressPlan.routes == [] && pressPlan.ruledOut.map { $0.route } == [.spi, .nsevent, .script])
        // A node id: the script route takes none.
        #expect(all.plan(for: .click(.node("5")), textExtractionEnabled: true).routes == [.spi])
        // NSEvent needs a tab hosted live: with no window, forcing it leaves nothing (NSEventInputTests has the live cases).
        let nsevent = InputRouter(mode: .only(.nsevent)).plan(for: click, textExtractionEnabled: true)
        #expect(nsevent.routes == [] && nsevent.ruledOut.first?.reason == NSEventInput.windowlessDetail)
    }

    @Test("no route: a named error before any driver runs, naming each route's reason", .runLimit(.minutes(1)))
    func noRoute() async throws {
        let (_, tab) = try await blankTab()
        defer { tab.close() }
        let spi = ScriptedDriver(.spi, unavailable: "input.interaction.key-press is unavailable") { Self.succeeded }
        let script = ScriptedDriver(.script, unavailable: "press is not available on the script route") { Self.succeeded }
        let result = await run(InputRouter(drivers: [spi, script]), on: tab, .press(keys: "a", target: nil))
        guard case .failure(.capabilityUnavailable(let detail, .noInputRoute)) = result else { Issue.record("\(result)"); return }
        #expect(detail == "no input route can press keys here, so nothing was sent (spi: input.interaction.key-press is unavailable; "
            + "script: press is not available on the script route)")
        #expect(spi.calls.value == 0 && script.calls.value == 0)
    }

    @Test("no route while a session window is revealed: the gap says so, and the reply says when it ends, never that this macOS lacks it (ofs-i77)",
          .runLimit(.minutes(1)))
    func noRouteWhileRevealed() async throws {
        let (_, tab) = try await blankTab()
        defer { tab.close() }
        let reveal = InjectionScope.Refusal.sessionRevealed(count: 1).description
        let nsevent = ScriptedDriver(.nsevent, unavailable: reveal) { Self.succeeded }
        let pinned = await run(InputRouter(mode: .only(.nsevent), drivers: [nsevent]), on: tab, .click(.ref("5")))
        guard case .failure(let error) = pinned, case .capabilityUnavailable(let detail, .sessionRevealed) = error else {
            Issue.record("\(pinned)")
            return
        }
        #expect(detail == "no input route can click here, so nothing was sent (nsevent: 1 session window is revealed to the person, so no "
            + "NSEvent is injected: making a hidden window key would take the person's key window)")
        let message = EngineToolCall.message(for: error)
        #expect(message == "capability unavailable: \(detail). This lasts only while the person has a session window open: input by NSEvent "
            + "works again once they close it, so try again then. Meanwhile, automatic input routing sends input by the SPI route wherever "
            + "that route can do the action.")
        #expect(!message.contains("This macOS lacks it"))
        #expect(nsevent.calls.value == 0)

        // Automatic routing with no route left, the NSEvent route out for the reveal among the others: the same gap.
        let spi = ScriptedDriver(.spi, unavailable: "input.interaction.key-press is unavailable") { Self.succeeded }
        let script = ScriptedDriver(.script, unavailable: "press is not available on the script route") { Self.succeeded }
        let automatic = await run(InputRouter(drivers: [spi, nsevent, script]), on: tab, .press(keys: "a", target: nil))
        guard case .failure(.capabilityUnavailable(_, .sessionRevealed)) = automatic else { Issue.record("\(automatic)"); return }
        // With the NSEvent route out for another reason, no route is what this Mac lacks, as before.
        let windowless = ScriptedDriver(.nsevent, unavailable: NSEventInput.windowlessDetail) { Self.succeeded }
        let lacking = await run(InputRouter(drivers: [spi, windowless, script]), on: tab, .press(keys: "a", target: nil))
        guard case .failure(.capabilityUnavailable(_, .noInputRoute)) = lacking else { Issue.record("\(lacking)"); return }

        // The route's own refusal when the window is revealed after the plan chose it: the same gap; off the main thread, a
        // route gap as before.
        guard case .capabilityUnavailable(let own, .sessionRevealed) = NSEventInput.refused(.sessionRevealed(count: 2)) else {
            Issue.record("the route's own refusal lost its gap")
            return
        }
        #expect(own == "2 session windows are revealed to the person, so no NSEvent is injected: making a hidden window key would take "
            + "the person's key window")
        #expect(NSEventInput.refused(.offMainThread) == .capabilityUnavailable(InjectionScope.Refusal.offMainThread.description,
                                                                                 gap: .notOnRoute(.nsevent)))
    }

    // MARK: The fallthrough table

    /// One row: what the SPI driver does, and the reason the router must give for trying the script route (nil: the
    /// SPI route's error is the answer, thrown as it is, and the script route is never called).
    private struct Row {
        let name: String
        let spi: @MainActor () async throws(EngineError) -> ActionOutcome
        let fallsThrough: RouteFailure.Reason?
    }

    private static var rows: [Row] {
        let cover = CoveringElement(role: "dialog", name: "Cookie notice", tag: "div#cover")
        let dialog = PageDialog(id: 1, tab: TabID("t"), kind: .confirm, message: "Sure?", defaultText: nil, origin: nil, isMainFrame: true)
        var rows: [Row] = [
            // What this route could not do, before sending anything: the next route is tried.
            Row(name: "the SPI missing at run time", spi: { () throws(EngineError) in
                throw InputAttempt.routeCannot(.unavailable("input.interaction.click"), .capabilityUnavailable("input.interaction.click is unavailable"))
            }, fallsThrough: .unavailable("input.interaction.click")),
            Row(name: "WebKit refused the first interaction", spi: { () throws(EngineError) in
                let before = InputAttempt.willSend()
                throw InputAttempt.routeCannot(.refusedByWebKit, .actionFailed("interaction: refused"), afterSending: before)
            }, fallsThrough: .refusedByWebKit),
            Row(name: "a ref with no WebKit node id for a fill", spi: { () throws(EngineError) in
                throw InputAttempt.routeCannot(.targetUnaddressable, .capabilityUnavailable("needs a node id", gap: .notOnRoute(.spi)))
            }, fallsThrough: .targetUnaddressable),
            Row(name: "a timeout with nothing sent", spi: { () throws(EngineError) in throw .timedOut(operation: "resolve") },
                fallsThrough: .timedOutBeforeSending),
            Row(name: "a reported refusal whose text a redaction changed", spi: { () throws(EngineError) in
                _ = InputAttempt.routeCannot(.refusedByWebKit, .actionFailed("interaction: s3cret"))
                throw .actionFailed("interaction: [redacted]")
            }, fallsThrough: .refusedByWebKit),

            // After something reached the page: never sent again.
            Row(name: "a timeout after the input was handed over", spi: { () throws(EngineError) in
                InputAttempt.willSend()
                throw .timedOut(operation: "interaction")
            }, fallsThrough: nil),
            Row(name: "WebKit refused the second key after the first was typed", spi: { () throws(EngineError) in
                InputAttempt.willSend()
                let before = InputAttempt.willSend()
                throw InputAttempt.routeCannot(.refusedByWebKit, .actionFailed("interaction: refused"), afterSending: before)
            }, fallsThrough: nil),
            Row(name: "the click route missing after a click was sent", spi: { () throws(EngineError) in
                InputAttempt.willSend()
                throw InputAttempt.routeCannot(.unavailable("input.interaction.key-press"), .capabilityUnavailable("missing"))
            }, fallsThrough: nil),

            // A report the error thrown is no longer: the answer thrown after or instead of it wins.
            Row(name: "a refusal thrown after a reported gap", spi: { () throws(EngineError) in
                _ = InputAttempt.routeCannot(.unavailable("input.interaction.click"), .capabilityUnavailable("missing"))
                throw .targetRefused("1", reason: .covered(by: cover))
            }, fallsThrough: nil),
            Row(name: "the menu gate thrown after a reported gap", spi: { () throws(EngineError) in
                _ = InputAttempt.routeCannot(.unavailable("input.interaction.click"), .capabilityUnavailable("missing"))
                throw .capabilityUnavailable("popups.menu-gate is unavailable", gap: .menuGate)
            }, fallsThrough: nil),
            Row(name: "another actionFailed thrown after a reported refusal", spi: { () throws(EngineError) in
                _ = InputAttempt.routeCannot(.refusedByWebKit, .actionFailed("interaction: refused"))
                throw .actionFailed("the select did not take the option")
            }, fallsThrough: nil),
            Row(name: "another capability error of the reported gap", spi: { () throws(EngineError) in
                _ = InputAttempt.routeCannot(.unavailable("input.interaction.click"), .capabilityUnavailable("input.interaction.click is unavailable"))
                throw .capabilityUnavailable("the page-world mark cannot be checked")
            }, fallsThrough: nil),
            Row(name: "a timeout thrown after a reported gap", spi: { () throws(EngineError) in
                _ = InputAttempt.routeCannot(.unavailable("input.interaction.click"), .capabilityUnavailable("missing"))
                throw .timedOut(operation: "interaction")
            }, fallsThrough: nil),

            // Answers: thrown as they are.
            Row(name: "the menu gate's refusal", spi: { () throws(EngineError) in
                throw .capabilityUnavailable("popups.menu-gate is unavailable", gap: .menuGate)
            }, fallsThrough: nil),
            Row(name: "a capability error no driver reported as a route gap", spi: { () throws(EngineError) in
                throw .capabilityUnavailable("the page-world mark cannot be checked")
            }, fallsThrough: nil),
            Row(name: "a route's own limit not reported as a gap", spi: { () throws(EngineError) in
                throw .capabilityUnavailable("press is not available on the script route", gap: .notOnRoute(.script))
            }, fallsThrough: nil),
            Row(name: "invalidRequest", spi: { () throws(EngineError) in throw .invalidRequest("unsupported key") }, fallsThrough: nil),
            Row(name: "actionFailed", spi: { () throws(EngineError) in throw .actionFailed("that option is disabled") }, fallsThrough: nil),
            Row(name: "scriptFailed", spi: { () throws(EngineError) in throw .scriptFailed("no point") }, fallsThrough: nil),
            Row(name: "a held dialog", spi: { () throws(EngineError) in throw .blockedByDialog(dialog) }, fallsThrough: nil),
            Row(name: "the fill lock", spi: { () throws(EngineError) in throw .fillLocked(FillLock(tab: TabID("t"))) }, fallsThrough: nil),
            Row(name: "a closed tab", spi: { () throws(EngineError) in throw .unknownTab(TabID("t")) }, fallsThrough: nil),
        ]
        for reason in StaleRefReason.allCases {
            rows.append(Row(name: "a stale ref (\(reason))", spi: { () throws(EngineError) in throw .staleRef("1", reason: reason) },
                            fallsThrough: nil))
        }
        // Every refusal is an answer, the ones the actionability loop waits out included (ofs-vhe.13): the loop runs the
        // whole router again, SPI first, and never moves the action to the next route.
        let refusals: [TargetRefusal] = [.unreachable, .identityMismatch, .noBox, .outOfView, .frameUnmapped, .covered(by: cover),
                                         .clipped(by: cover), .intercepted(by: cover), .disabled, .notEditable, .hidden,
                                         .unstable(movedBy: 6), .unstable(movedBy: nil)]
        for reason in refusals {
            rows.append(Row(name: "targetRefused \(reason.check)", spi: { () throws(EngineError) in throw .targetRefused("1", reason: reason) },
                            fallsThrough: nil))
            let failure = NotActionable(ref: "1", finding: reason, waited: .seconds(5), attempts: 14)
            rows.append(Row(name: "notActionable \(reason.check)", spi: { () throws(EngineError) in throw .notActionable(failure) },
                            fallsThrough: nil))
        }
        return rows
    }

    @Test("the fallthrough table: only a reported route gap or a timeout, with nothing sent, moves the action to the script route",
          .runLimit(.minutes(1)))
    func fallthroughTable() async throws {
        let (_, tab) = try await blankTab()
        defer { tab.close() }
        for row in Self.rows {
            let spi = ScriptedDriver(.spi, body: row.spi)
            let script = ScriptedDriver(.script) { Self.succeeded }
            let attempt = InputAttempt(firstRoute: .spi)
            let result = await run(InputRouter(drivers: [spi, script]), on: tab, attempt: attempt)
            #expect(spi.calls.value == 1, "\(row.name)")
            if let reason = row.fallsThrough {
                let failure = RouteFailure(route: .spi, reason: reason)
                guard case .success(let outcome) = result else { Issue.record("\(row.name): did not fall through: \(result)"); continue }
                #expect(outcome.route == .script && outcome.failedRoutes == [failure] && script.calls.value == 1, "\(row.name): \(outcome)")
                #expect(attempt.route == .script && attempt.failures == [failure], "a dialog's outcome would name both: \(row.name)")
            } else {
                guard case .failure = result else { Issue.record("\(row.name): went through: \(result)"); continue }
                #expect(script.calls.value == 0, "\(row.name): the script route ran after the answer")
                #expect(attempt.failures.isEmpty && attempt.route == .spi, "\(row.name)")
            }
        }
    }

    @Test("a reported gap counts for its own error only: unchanged, or redacted by the layers it came up through",
          .runLimit(.minutes(1)))
    func reportIdentity() async {
        // Not idempotent, so each layer's pass shows: the input actor's, then the reader bridge's.
        let mark: @Sendable (String) -> String = { $0 + " (redacted)" }
        let reported = EngineError.actionFailed("interaction: refused")
        func reason(after thrown: EngineError, reporting: EngineError = reported) async -> RouteFailure.Reason? {
            let attempt = InputAttempt()
            attempt.begin(.spi)
            _ = await attempt.run { () throws(EngineError) -> ActionOutcome in throw InputAttempt.routeCannot(.refusedByWebKit, reporting) }
            return attempt.fallthroughReason(after: thrown, redact: mark)
        }
        #expect(await reason(after: reported) == .refusedByWebKit)
        #expect(await reason(after: .actionFailed(mark("interaction: refused"))) == .refusedByWebKit, "the input actor's pass")
        #expect(await reason(after: .actionFailed(mark(mark("interaction: refused")))) == .refusedByWebKit, "and the bridge's")
        #expect(await reason(after: .actionFailed(mark(mark(mark("interaction: refused"))))) == nil, "no layer makes a third pass")
        #expect(await reason(after: .actionFailed("the select did not take the option")) == nil, "another error of the same kind")
        #expect(await reason(after: .actionFailed(mark("interaction: other"))) == nil)
        #expect(await reason(after: .scriptFailed("interaction: refused")) == nil, "another kind, same text")
        let gap = EngineError.capabilityUnavailable("needs a node id", gap: .notOnRoute(.spi))
        #expect(await reason(after: .capabilityUnavailable(mark("needs a node id"), gap: .notOnRoute(.spi)), reporting: gap) == .refusedByWebKit)
        #expect(await reason(after: .capabilityUnavailable("needs a node id", gap: .system), reporting: gap) == nil, "another gap")
    }

    @Test("the SPI route's own error is thrown unchanged: an answer, and a gap with no route after it", .runLimit(.minutes(1)))
    func errorsUnchanged() async throws {
        let (_, tab) = try await blankTab()
        defer { tab.close() }
        let covered = EngineError.targetRefused("1", reason: .covered(by: CoveringElement(role: "dialog", name: "Cover", tag: "div")))
        let answer = ScriptedDriver(.spi) { () throws(EngineError) in throw covered }
        #expect(await run(InputRouter(drivers: [answer, ScriptedDriver(.script) { Self.succeeded }]), on: tab) == .failure(covered))
        // Forced to the SPI route alone, a gap is the SPI route's error, as before the router.
        let missing = EngineError.capabilityUnavailable("input.interaction.click is unavailable")
        let gap = ScriptedDriver(.spi) { () throws(EngineError) in throw InputAttempt.routeCannot(.unavailable("input.interaction.click"), missing) }
        let script = ScriptedDriver(.script) { Self.succeeded }
        #expect(await run(InputRouter(mode: .only(.spi), drivers: [gap, script]), on: tab) == .failure(missing))
        #expect(script.calls.value == 0)
        // Both routes failing: the last route's error, the SPI route's failure kept nowhere but in the attempt.
        let scriptError = EngineError.targetRefused("1", reason: .disabled)
        let refusing = ScriptedDriver(.script) { () throws(EngineError) in throw scriptError }
        let attempt = InputAttempt()
        #expect(await run(InputRouter(drivers: [gap, refusing]), on: tab, attempt: attempt) == .failure(scriptError))
        #expect(attempt.failures == [RouteFailure(route: .spi, reason: .unavailable("input.interaction.click"))])
    }

    @Test("a secret-carrying action never falls through: its SPI failure is its answer, and its secret reaches one route",
          .runLimit(.minutes(1)))
    func secretNeverFallsThrough() async throws {
        let (_, tab) = try await blankTab()
        defer { tab.close() }
        let failure = EngineError.actionFailed(SecretActionFailure.unavailable.message)
        let spi = ScriptedDriver(.spi) { () throws(EngineError) in
            _ = InputAttempt.routeCannot(.unavailable("input.interaction.by-node"), .capabilityUnavailable("missing"))
            throw failure
        }
        let script = ScriptedDriver(.script) { Self.succeeded }
        let fill = PageAction.fill(.ref("1"), text: "s3cret", replacing: true)
        #expect(await run(InputRouter(drivers: [spi, script]), on: tab, fill, sensitivity: .carriesSecret) == .failure(failure))
        #expect(script.calls.value == 0)
    }

    @Test("no fallthrough once the call is canceled (a dialog the action raised) or out of time", .runLimit(.minutes(1)))
    func canceledOrLate() async throws {
        let (_, tab) = try await blankTab()
        defer { tab.close() }
        let gap = EngineError.capabilityUnavailable("input.interaction.click is unavailable")
        let slow = ScriptedDriver(.spi) { () throws(EngineError) in
            try? await Task.sleep(for: .milliseconds(600))
            throw InputAttempt.routeCannot(.unavailable("input.interaction.click"), gap)
        }
        let script = ScriptedDriver(.script) { Self.succeeded }
        let router = InputRouter(drivers: [slow, script])
        let call = Task { @MainActor in await run(router, on: tab) }
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        #expect(await call.value == .failure(gap), "the canceled call ends with the SPI route's error")
        #expect(script.calls.value == 0, "no script click after the call was cut short")
        // The timeout spent: the next route would have no time, so the SPI route's error stands.
        #expect(await run(router, on: tab, timeout: .milliseconds(200)) == .failure(gap))
        #expect(script.calls.value == 0)
    }

    // MARK: Page rig

    private func pageRig(_ router: InputRouter) async throws -> ScriptInputTests.Rig {
        AppKitPatches.suppressAlertBeeps()
        let server = try await FixtureServer.start()
        let engine = WebKitEngine()
        engine.inputRouter = router
        engine.actionabilityCap = .zero
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        #expect(NativePopupSuppression.menuRoute != nil, "the product view has the popup suppression")
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url("script-input.html")), timeout: .seconds(30))
        let rig = ScriptInputTests.Rig(engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab),
                                       server: server)
        try await rig.read()
        return rig
    }

    private func exclusive(_ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed(body)
    }

    private func failure(_ rig: ScriptInputTests.Rig, _ action: PageAction, sourceLocation: SourceLocation = #_sourceLocation) async -> EngineError? {
        do {
            try await rig.perform(action)
            Issue.record("\(action) went through", sourceLocation: sourceLocation)
        } catch {
            return error
        }
        return nil
    }

    // MARK: The input suite on each route

    @Test("route-agnostic input on each forced route: click, hover, fill, select, scroll, and press where the route has keys",
          .runLimit(.minutes(2)), arguments: [ActionRoute.spi, .script])
    func inputOnEachRoute(_ route: ActionRoute) async throws {
        try await exclusive {
            if route == .spi { try #require(SPIRegistry.isUsable(.interactionClick) && SPIRegistry.isUsable(.interactionByNode)) }
            let rig = try await pageRig(InputRouter(mode: .only(route)))
            let trusted = route == .spi
            func check(_ outcome: ActionOutcome, _ what: String) {
                #expect(outcome.route == route && outcome.failedRoutes.isEmpty, "\(what): \(outcome)")
                #expect((outcome.summary?.contains("untrusted") == true) == !trusted, "\(what): \(outcome.summary ?? "nil")")
            }

            // Click at a ref: the button gets the click, trusted on the SPI route only.
            try await rig.blur()
            try await rig.clear()
            check(try await rig.perform(.click(.ref(try rig.ref("Press")))), "click")
            var seen = try await rig.events()
            #expect(seen.contains(trusted ? "click@button" : "click@button!"), "\(route): \(seen)")
            #expect(seen.filter { $0.hasPrefix("pointerdown@") || $0.hasPrefix("click@") }.allSatisfy { $0.hasSuffix("!") == !trusted }, "\(seen)")
            // A click activates: the checkbox toggles.
            check(try await rig.perform(.click(.ref(try rig.ref("Accept terms")))), "checkbox")
            #expect(try await rig.values()["check"] as? Bool == true)

            // Hover at a point: over and enter on the element, no press; CSS :hover follows trusted input only.
            try await rig.clear()
            check(try await rig.perform(.hover(try await rig.center("hover"))), "hover")
            seen = try await rig.events()
            #expect(seen.contains(trusted ? "mouseover@hover" : "mouseover@hover!"), "\(route): \(seen)")
            #expect(!seen.contains { $0.hasPrefix("mousedown") || $0.hasPrefix("click") }, "\(seen)")
            #expect(try await rig.values()["hover"] as? Bool == trusted)

            // Fill at a ref: paste-style on both routes (ofs-vhe.11), the script route's through WebKit's editing command, whose
            // input events are trusted and whose outcome carries its own label; verified either way.
            try await rig.clear()
            let filled = try await rig.perform(.fill(.ref(try rig.ref("Text field")), text: "hello", replacing: true))
            #expect(filled.route == (trusted ? .spi : .scriptEditing) && filled.failedRoutes.isEmpty, "fill: \(filled)")
            #expect(filled.route?.driverRoute == route && filled.textEntry?.verified == true, "fill: \(filled)")
            #expect(try await rig.values()["text"] as? String == "hello")
            seen = try await rig.events()
            #expect(seen.contains { $0.hasPrefix("input@text") && !$0.hasSuffix("!") }, "\(route): \(seen)")

            // Select at a ref: the option chosen, never a press on the select (no menu).
            try await rig.clear()
            check(try await rig.perform(.select(.ref(try rig.ref("Choice")), value: "b")), "select")
            #expect(try await rig.values()["select"] as? String == "b")
            seen = try await rig.events()
            #expect(seen.contains { $0.hasPrefix("change@select") } && !seen.contains { $0.hasPrefix("mousedown@select") }, "\(seen)")

            // Press at a ref: keys on the SPI route; the script route has none, so no route can (nothing typed). Before the
            // scroll: the scroller's `scroll` event fires a frame after the scroll returns, so it could land in a cleared log.
            try await rig.clear()
            if trusted {
                check(try await rig.perform(.press(keys: "!", target: .ref(try rig.ref("Text field")))), "press")
                #expect(try await rig.values()["text"] as? String == "hello!")
                #expect(try await rig.events().contains("keydown@text"))
            } else {
                guard case .capabilityUnavailable(let detail, .noInputRoute)? = await failure(rig, .press(keys: "!", target: .ref(try rig.ref("Text field"))))
                else { Issue.record("the script route pressed a key"); await rig.stop(); return }
                #expect(detail.contains("script route"), "\(detail)")
                #expect(try await rig.values()["text"] as? String == "hello")
                let after = try await rig.events()
                #expect(after == [], "nothing was sent: \(after)")
            }

            // Scroll at a ref: the area moves.
            check(try await rig.perform(.scroll(.ref(try rig.ref("Scroller")), direction: .down)), "scroll")
            #expect((try await rig.values()["scrollerTop"] as? Int ?? 0) > 0)
            await rig.stop()
        }
    }

    @Test("automatic mode takes the SPI route when the capability record has it: a trusted click, no failed route",
          .runLimit(.minutes(1)))
    func automaticChoosesSPI() async throws {
        try await exclusive {
            try #require(SPIRegistry.isUsable(.interactionClick))
            let rig = try await pageRig(.standard)
            let press = PageAction.click(.ref(try rig.ref("Press")))
            #expect(try rig.engine.inputRoute(for: press, in: rig.tab) == .spi)
            try await rig.blur()
            try await rig.clear()
            let outcome = try await rig.perform(press)
            #expect(outcome.route == .spi && outcome.failedRoutes.isEmpty, "\(outcome)")
            let seen = try await rig.events()
            #expect(seen.contains("click@button") && !seen.contains { $0.hasSuffix("!") }, "\(seen)")
            await rig.stop()
        }
    }

    // MARK: Fallthrough on a page

    @Test("a forced SPI failure before anything is sent falls through to the script route within one call, and the outcome says so",
          .runLimit(.minutes(1)), arguments: [FailingSPIDriver.Failure.refusedBeforeSending, .timeoutBeforeSending])
    func fallsThrough(_ failure: FailingSPIDriver.Failure) async throws {
        try await exclusive {
            let rig = try await pageRig(InputRouter(drivers: [FailingSPIDriver(failure: failure), ScriptInputDriver()]))
            try await rig.blur()
            try await rig.clear()
            let outcome = try await rig.perform(.click(.ref(try rig.ref("Press"))))
            let reason: RouteFailure.Reason = failure == .refusedBeforeSending ? .refusedByWebKit : .timedOutBeforeSending
            #expect(outcome.route == .script && outcome.failedRoutes == [RouteFailure(route: .spi, reason: reason)], "\(outcome)")
            #expect(outcome.summary?.contains("untrusted") == true)
            let seen = try await rig.events()
            #expect(seen.filter { $0.hasPrefix("click@") } == ["click@button!"], "exactly one click, the script's: \(seen)")
            #expect(seen.allSatisfy { $0.hasSuffix("!") || $0.hasPrefix("focus") || $0.hasPrefix("blur") }, "no trusted input: \(seen)")
            await rig.stop()
        }
    }

    @Test("a confirm the script route's click raises after a fallthrough is held, and its outcome names both routes",
          .runLimit(.minutes(1)))
    func dialogAfterFallthrough() async throws {
        try await exclusive {
            let rig = try await pageRig(InputRouter(drivers: [FailingSPIDriver(failure: .refusedBeforeSending), ScriptInputDriver()]))
            let outcome = try await rig.perform(.click(.ref(try rig.ref("Ask to confirm"))))
            let dialog = try #require(outcome.openedDialog, "the outcome names the held confirm")
            #expect(dialog.kind == .confirm)
            #expect(outcome.route == .script && outcome.failedRoutes == [RouteFailure(route: .spi, reason: .refusedByWebKit)], "\(outcome)")
            _ = try await rig.engine.answerDialog(.accept(promptText: nil), in: rig.tab)
            await rig.stop()
        }
    }

    @Test("a timeout after the SPI route sent the click does not fall through: one trusted click, no script click",
          .runLimit(.minutes(1)))
    func noFallthroughAfterSending() async throws {
        try await exclusive {
            try #require(SPIRegistry.isUsable(.interactionClick))
            let rig = try await pageRig(InputRouter(drivers: [FailingSPIDriver(failure: .timeoutAfterSending), ScriptInputDriver()]))
            try await rig.blur()
            try await rig.clear()
            guard case .timedOut? = await failure(rig, .click(.ref(try rig.ref("Press")))) else { Issue.record("not a timeout"); return }
            let seen = try await rig.events()
            #expect(seen.filter { $0.hasPrefix("click@") } == ["click@button"], "the SPI click only, never a second one: \(seen)")
            #expect(!seen.contains { $0.hasSuffix("!") }, "no script event: \(seen)")
            await rig.stop()
        }
    }

    @Test("answers do not fall through on a page: a covered button, a point fill, a missing or disabled option, a removed element",
          .runLimit(.minutes(1)))
    func answersOnAPage() async throws {
        try await exclusive {
            try #require(SPIRegistry.isUsable(.interactionClick) && SPIRegistry.isUsable(.interactionByNode))
            let script = SpyDriver(inner: ScriptInputDriver())
            let rig = try await pageRig(InputRouter(drivers: [SPIInputDriver(), script]))
            try await rig.clear()
            guard case .covered? = await failure(rig, .click(.ref(try rig.ref("Under cover"))))?.refusal else {
                Issue.record("the covered button was not refused"); return
            }
            guard case .invalidRequest? = await failure(rig, .fill(.point(x: 10, y: 10), text: "x", replacing: true)) else {
                Issue.record("a point was filled"); return
            }
            let choice = try rig.ref("Choice")
            let options = [SelectOption(label: "Alpha", value: "a", isSelected: true), SelectOption(label: "Bravo", value: "b"),
                           SelectOption(label: "Charlie", value: "c", isDisabled: true), SelectOption(label: "Delta", value: "d")]
            #expect(await failure(rig, .select(.ref(choice), value: "Zulu"))
                == .optionMismatch(OptionMismatch(wanted: "Zulu", reason: .noMatch, optionCount: 4, listed: options, pool: .all)))
            #expect(await failure(rig, .select(.ref(choice), value: "c"))
                == .optionMismatch(OptionMismatch(wanted: "c", reason: .disabled(.value), optionCount: 4, listed: options, pool: .all)))
            let noFocus = try rig.ref("No focus")
            _ = try await rig.page("document.getElementById('noFocus').remove(); return true")
            #expect(await failure(rig, .click(.ref(noFocus))) == .staleRef(noFocus, reason: .elementGone))
            #expect(script.calls.value == 0, "the script route never ran after an answer")
            #expect(try await rig.events() == [], "nothing reached the page")
            let values = try await rig.values()
            #expect(values["select"] as? String == "a", "\(values)")
            await rig.stop()
        }
    }

    @Test("a real gap with no injection: select at a widget with no WebKit node id moves to the script route, whose answer comes back; a fill there is refused before routing",
          .runLimit(.minutes(1)))
    func unaddressableTarget() async throws {
        try await exclusive {
            try #require(SPIRegistry.isUsable(.interactionByNode))
            // The details' summary: the reader gives it a script ref, WebKit's extraction no uid (an orphan). Every field
            // tried in a closed shadow root got a uid (input, select, editable, ARIA textbox), so no orphan here takes
            // text, and since ofs-vhe.13 the actionability checks refuse a fill at it before any route runs (it can never
            // take typing). The select shows the fallthrough: the script route's own refusal is the answer, and that it
            // comes back at all shows the move.
            let pinned = try await pageRig(.spiOnly)
            let summary = try #require(pinned.bridge.held?.lines.first { $0.name == "More details" && $0.ref != nil })
            try #require(summary.uid == nil, "the summary is an orphan: uid \(summary.uid ?? "-")")
            guard case .capabilityUnavailable(_, .notOnRoute(.spi))? = await failure(pinned, .select(.ref(summary.ref!), value: "a")) else {
                Issue.record("the SPI route alone did not refuse the select as beyond it"); return
            }
            await pinned.stop()

            let script = SpyDriver(inner: ScriptInputDriver())
            let rig = try await pageRig(InputRouter(drivers: [SPIInputDriver(), script]))
            let ref = try #require(rig.bridge.held?.lines.first { $0.name == "More details" && $0.ref != nil }?.ref)
            try await rig.clear()
            guard case .invalidRequest(let notText)? = await failure(rig, .fill(.ref(ref), text: "x", replacing: true)) else {
                Issue.record("the fill was not refused before routing"); return
            }
            #expect(notText.contains("takes no text") && script.calls.value == 0, "\(notText); the checks answered before any route")
            #expect(await failure(rig, .select(.ref(ref), value: "a")) == .invalidRequest("the element is not a <select>"))
            #expect(script.calls.value == 1, "the script route ran for the select, in the same call")
            #expect(try await rig.events() == [], "nothing reached the page")
            #expect(try await rig.values()["details"] as? Bool == false)
            await rig.stop()
        }
    }

    @Test("no route on a page: a key press with the interaction SPI reported missing, and the NSEvent route forced on a hidden tab, send nothing",
          .runLimit(.minutes(1)))
    func noRouteOnAPage() async throws {
        try await exclusive {
            let rig = try await pageRig(.withoutInteractionSPI)
            try await rig.clear()
            guard case .capabilityUnavailable(let detail, .noInputRoute)? = await failure(rig, .press(keys: "a", target: .ref(try rig.ref("Text field"))))
            else { Issue.record("not the named no-route error"); return }
            #expect(detail.contains("spi: ") && detail.contains("script: "), "\(detail)")
            #expect(try await rig.events() == [])
            #expect(try await rig.values()["text"] as? String == "")
            await rig.stop()

            let nsevent = try await pageRig(InputRouter(mode: .only(.nsevent)))
            try await nsevent.clear()
            guard case .capabilityUnavailable(let forced, .noInputRoute)? = await failure(nsevent, .click(.ref(try nsevent.ref("Press")))) else {
                Issue.record("the NSEvent route was not refused"); return
            }
            #expect(forced.contains("nsevent: " + NSEventInput.windowlessDetail), "\(forced)")
            #expect(try await nsevent.events() == [])
            await nsevent.stop()
        }
    }
}
