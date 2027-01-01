import AppKit
import Foundation
import OffstageEngine
import SPIGuard
import Testing
import WebKit
@_spi(Check) @testable import WebKitEngine

/// The actionability checks (ofs-vhe.13): visible, enabled, editable, stable and receiving events, waited for before any
/// input on both input routes, in hidden product tabs (`WebKitEngine`, windowless views from `WebViewFactory` with beep
/// and native popup suppression) on the loopback fixture `actionability.html`. Each engine pins its route
/// (`InputRouter.spiOnly`, or `.withoutInteractionSPI` for the script route) and most tests shorten the cap
/// (`WebKitEngine.actionabilityCap`); one test per route keeps the real 5 s. The page records every click, input and
/// change that reaches its elements, with `isTrusted`, so each test sees whether anything was sent. Each page test ends by
/// checking that no window or panel of this process appeared, that the app never became active, that the page never
/// beeped and that no menu or popover had to be stopped. The suite's `.registryIsolated` trait keeps every stubbing test's
/// registry away (ofs-faf.34); no test here stubs it.
@MainActor
@Suite("Actionability", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ActionabilityTests {
    init() { _ = NSApplication.shared }

    enum Route: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case spi, script
        var testDescription: String { rawValue }
        @MainActor var router: InputRouter { self == .spi ? .spiOnly : .withoutInteractionSPI }
        var actionRoute: ActionRoute { self == .spi ? .spi : .script }
        /// How the page records a click this route sends.
        func click(_ id: String) -> String { self == .spi ? id : "\(id) untrusted" }
    }

    // MARK: Rig

    @MainActor
    struct Rig {
        let engine: WebKitEngine
        let session: SessionID
        let tab: TabID
        let view: WKWebView
        let bridge: ReaderBridge
        let server: FixtureServer
        let route: Route
        let menus = MenuWatch()
        let safetyNet = NativePopupSuppression.safetyNetCancellationCount
        let popovers = NativePopupSuppression.suppressedPopoverCount
        let suppressedMenus = NativePopupSuppression.suppressedMenuCount

        @discardableResult
        func read() async throws -> ReaderRead {
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            return try #require(bridge.held)
        }

        func ref(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) throws -> String {
            let held = try #require(bridge.held, sourceLocation: sourceLocation)
            return try #require(held.lines.first { $0.name == name && $0.ref != nil }?.ref,
                                "no line \"\(name)\" with a ref in \(held.lines.compactMap { $0.ref == nil ? nil : "\($0.role) \($0.name)" })",
                                sourceLocation: sourceLocation)
        }

        @discardableResult
        func perform(_ action: PageAction, sensitivity: ActionSensitivity = .ordinary, timeout: Duration = .seconds(15)) async throws(EngineError) -> ActionOutcome {
            try await engine.perform(action, sensitivity: sensitivity, in: tab, timeout: timeout)
        }

        /// `action`'s error and the wall time it took to arrive; nil error (and an issue) when it went through.
        func failure(_ action: PageAction, sensitivity: ActionSensitivity = .ordinary, timeout: Duration = .seconds(15),
                     sourceLocation: SourceLocation = #_sourceLocation) async -> (error: EngineError?, took: Duration) {
            let start = ContinuousClock.now
            do {
                try await perform(action, sensitivity: sensitivity, timeout: timeout)
                Issue.record("\(action) went through", sourceLocation: sourceLocation)
                return (nil, start.duration(to: .now))
            } catch {
                return (error, start.duration(to: .now))
            }
        }

        /// The failure as `notActionable`, recording an issue when it is anything else.
        func notActionable(_ action: PageAction, sourceLocation: SourceLocation = #_sourceLocation) async -> NotActionable? {
            let (error, _) = await failure(action, sourceLocation: sourceLocation)
            guard case .notActionable(let failure)? = error else {
                Issue.record("\(action): not notActionable: \(String(describing: error))", sourceLocation: sourceLocation)
                return nil
            }
            return failure
        }

        /// `action`'s `notActionable` failure under caps doubling from the tab's (up to 8 times it) until a first pass ends
        /// inside its cap (ofs-faf.41). A correct loop stops after one pass only when that pass alone used up the cap
        /// (`waited` at least the cap): such a run says nothing about retrying, and under a burst of page tests a first
        /// pass took 0.48 s against 400 ms. Any other run is returned: a loop that never retries comes back with one
        /// attempt inside its cap, which fails the caller's `attempts > 1`, and so does a first pass slower than 8 times
        /// the cap. Returns the failure and its cap; the tab keeps its own cap afterward.
        func notActionableUntilTwoFit(_ action: PageAction, sourceLocation: SourceLocation = #_sourceLocation) async throws
            -> (failure: NotActionable, cap: Duration)? {
            let target = try engine.tab(tab)
            let original = target.actionabilityCap
            defer { target.actionabilityCap = original }
            var cap = original
            while true {
                target.actionabilityCap = cap
                guard let failure = await notActionable(action, sourceLocation: sourceLocation) else { return nil }
                guard failure.attempts == 1, failure.waited >= cap, cap < original * 8 else { return (failure, cap) }
                print("ACTIONABILITY-RECORD \(route) \(action): one pass in \(failure.waited) used up the \(cap) cap; again with \(cap * 2)")
                cap = cap * 2
            }
        }

        /// `action`'s error, the wall time it took and the main actor's lag over it (`MainActorLag`), for an error that must
        /// come before any wait (ofs-faf.43): the caller bounds `took - lag`. It runs under the real 5 s cap, so a check that
        /// waited would take 5 s, where under the short cap it would still end inside a 1 s bound; the lag taken off is
        /// what other tests' jobs held the main actor for, seconds under full-suite load. The tab keeps its own cap afterward.
        func failureAtOnce(_ action: PageAction, sourceLocation: SourceLocation = #_sourceLocation) async throws
            -> (error: EngineError?, took: Duration, lag: Duration) {
            let target = try engine.tab(tab)
            let original = target.actionabilityCap
            defer { target.actionabilityCap = original }
            target.actionabilityCap = ActionabilityLoop.defaultCap
            let lag = MainActorLag()
            let (error, took) = await failure(action, sourceLocation: sourceLocation)
            return (error, took, lag.stop().total)
        }

        func page(_ body: String) async throws -> Any? {
            try await view.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
        }

        func json(_ body: String) async throws -> Any {
            let text = try await page("return JSON.stringify(\(body))") as? String ?? "null"
            return try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        }

        /// The ids that saw a click, oldest first, with " untrusted" for an untrusted one.
        func clicks() async throws -> [String] { try await json("window.__ac.clicks()") as? [String] ?? ["?"] }
        /// Everything the page recorded: `type@id`, `!` for untrusted.
        func events() async throws -> [String] {
            (try await json("window.__ac.log") as? [[String: Any]] ?? []).map { entry in
                "\(entry["type"] as? String ?? "?")@\(entry["id"] as? String ?? "?")" + (entry["trusted"] as? Bool == true ? "" : "!")
            }
        }
        func value(_ id: String) async throws -> String { try await json("window.__ac.value('\(id)')") as? String ?? "?" }
        func reset() async throws { _ = try await page("return window.__ac.reset()") }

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

    /// A short cap for the tests that only ask which check fails: several passes, little waiting.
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
        _ = try await engine.navigate(tab, to: .url(server.url("actionability.html")), timeout: .seconds(30))
        let rig = Rig(engine: engine, session: session, tab: tab, view: view, bridge: try engine.readerBridge(for: tab), server: server,
                      route: route)
        try await rig.read()
        return rig
    }

    /// Runs a page test's body once the registry is checked to be the environment's (the reads join through it, and the
    /// SPI route needs the interaction SPI).
    private func exclusive(_ route: Route, _ body: () async throws -> Void) async throws {
        try await RegistrySwap.unstubbed {
            if route == .spi { try #require(SPIRegistry.isUsable(.interactionClick)) }
            try await body()
        }
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    // MARK: The loop, without a page

    /// A pass's scripted result for the loop tests.
    private enum Step { case refuse(TargetRefusal), fail(EngineError), pass }

    /// Runs the loop with scripted passes and a recorded sleep (no real waiting): the outcome or error, the pauses asked for,
    /// and the passes run.
    private func runLoop(_ steps: [Step], cap: Duration = .seconds(5), passRoom: Duration = .zero, deadline: Duration = .seconds(30),
                         realSleep: Bool = false) async -> (Result<ActionOutcome, EngineError>, [Duration], Int) {
        final class Box { var pauses: [Duration] = []; var passes = 0 }
        let box = Box()
        var loop = ActionabilityLoop(
            ref: "12", checks: [.visible, .enabled, .stable, .receivesEvents], cap: cap, passRoom: passRoom,
            check: { _, _ throws(EngineError) in
                let step = steps[min(box.passes, steps.count - 1)]
                box.passes += 1
                switch step {
                case .refuse(let finding): throw .targetRefused("12", reason: finding)
                case .fail(let error): throw error
                case .pass: return ActionabilityLoop.Passed()
                }
            },
            act: { _ throws(EngineError) in ActionOutcome(summary: "clicked") })
        loop.sleep = { pause in
            box.pauses.append(pause)
            if realSleep { try await Task.sleep(for: pause) }
        }
        let result: Result<ActionOutcome, EngineError>
        do throws(EngineError) {
            result = .success(try await loop.run(deadline: .now + deadline))
        } catch {
            result = .failure(error)
        }
        return (result, box.pauses, box.passes)
    }

    @Test("the loop: Playwright's pauses, every pass from the start, the report of a wait; what it never waits out")
    func loopSchedule() async throws {
        // Waits out a covered element, then passes on the sixth pass: pauses 0, 20, 100, 100, 500 ms.
        let cover = CoveringElement(role: "dialog", name: "Offer", tag: "div#modal")
        let (passed, pauses, passes) = await runLoop([.refuse(.disabled), .refuse(.covered(by: cover)), .refuse(.covered(by: cover)),
                                                       .refuse(.hidden), .refuse(.covered(by: cover)), .pass])
        guard case .success(let outcome) = passed else { Issue.record("\(passed)"); return }
        #expect(pauses == [.zero, .milliseconds(20), .milliseconds(100), .milliseconds(100), .milliseconds(500)] && passes == 6, "\(pauses)")
        let report = try #require(outcome.actionability)
        #expect(report.attempts == 6 && report.waited != nil && report.waitedFor == .receivesEvents && outcome.summary == "clicked", "\(report)")
        #expect(ActionabilityLoop.pause(after: 6) == .milliseconds(500) && ActionabilityLoop.pause(after: 40) == .milliseconds(500))

        // A first pass that passes reports no wait.
        let (direct, none, one) = await runLoop([.pass])
        guard case .success(let first) = direct else { Issue.record("\(direct)"); return }
        #expect(none.isEmpty && one == 1 && first.actionability?.waited == nil && first.actionability?.attempts == 1)

        // Fail at once: the refusals waiting cannot clear, stale refs, capability errors, invalid requests, timeouts, and a
        // stable check the page did not answer.
        let atOnce: [EngineError] = [
            .targetRefused("12", reason: .clipped(by: cover)), .targetRefused("12", reason: .unreachable),
            .targetRefused("12", reason: .identityMismatch), .targetRefused("12", reason: .frameUnmapped),
            .staleRef("12", reason: .elementGone), .capabilityUnavailable("popups.menu-gate is unavailable", gap: .menuGate),
            .invalidRequest("fill needs a text field"), .timedOut(operation: "input at a ref"),
        ]
        for error in atOnce {
            let (result, waits, count) = await runLoop([.fail(error), .pass])
            #expect(result == .failure(error) && waits.isEmpty && count == 1, "\(error): \(result)")
        }
        let (silent, silentWaits, _) = await runLoop([.refuse(.unstable(movedBy: nil)), .pass])
        guard case .failure(.notActionable(let unanswered)) = silent else { Issue.record("\(silent)"); return }
        #expect(unanswered.check == .stable && unanswered.attempts == 1 && silentWaits.isEmpty)

        // A finding judged from the read (a line the join did not reach) ends the action at once, after earlier passes too,
        // with the loop's own count and wait.
        let fromRead = EngineError.notActionable(NotActionable(ref: "12", finding: .notEditable, waited: .zero, attempts: 1, judgedFromRead: true))
        let (judged, judgedWaits, judgedPasses) = await runLoop([.refuse(.covered(by: cover)), .fail(fromRead), .pass])
        guard case .failure(.notActionable(let read)) = judged else { Issue.record("\(judged)"); return }
        #expect(read.judgedFromRead && read.finding == .notEditable && read.attempts == 2 && judgedPasses == 2 && judgedWaits == [.zero], "\(read)")
    }

    // MARK: Judged from the read

    @Test("a uid line the join did not reach is judged from the read's JSON: read-only, disabled (own, inherited, not a fieldset's), what takes typing")
    func readJudged() throws {
        let json = #"""
            {"type":"root","version":2,"children":[
              {"type":"input","nodeName":"INPUT","uid":"1","controlType":"text","readonly":true,"aria-label":"RO"},
              {"type":"input","nodeName":"INPUT","uid":"2","controlType":"text","aria-readonly":"true","aria-label":"ARO"},
              {"type":"contentEditable","nodeName":"DIV","uid":"3","aria-readonly":"true","role":"textbox","aria-label":"Notes","children":[
                {"type":"link","nodeName":"A","uid":"4","url":"#x","children":[{"type":"text","content":"Inside"}]}]},
              {"type":"input","nodeName":"INPUT","uid":"5","controlType":"text","disabled":true,"aria-label":"Off"},
              {"type":"container","nodeName":"FIELDSET","disabled":true,"children":[
                {"type":"container","nodeName":"LEGEND","children":[
                  {"type":"button","nodeName":"BUTTON","uid":"6","children":[{"type":"text","content":"Legend"}]}]},
                {"type":"button","nodeName":"BUTTON","uid":"7","disabled":true,"children":[{"type":"text","content":"Grouped"}]}]},
              {"type":"container","nodeName":"DIV","aria-disabled":"true","children":[
                {"type":"input","nodeName":"INPUT","uid":"8","controlType":"text","aria-label":"Under"},
                {"type":"iframe","nodeName":"IFRAME","uid":"9","children":[
                  {"type":"input","nodeName":"INPUT","uid":"9_1_1","controlType":"text","aria-label":"Framed"}]}]},
              {"type":"button","nodeName":"BUTTON","uid":"10","children":[{"type":"text","content":"Go"}]},
              {"type":"input","nodeName":"INPUT","uid":"11","controlType":"file","aria-label":"Upload"},
              {"type":"select","nodeName":"SELECT","uid":"12","aria-label":"Pick","options":[{"value":"a","label":"A","selected":true}]},
              {"type":"input","nodeName":"INPUT","uid":"13","controlType":"checkbox","aria-label":"Agree"},
              {"type":"input","nodeName":"INPUT","uid":"14","controlType":"text","aria-label":"Plain"},
              {"type":"textarea","nodeName":"TEXTAREA","uid":"15","readonly":false,"aria-label":"Essay"}]}
            """#
        let document = try #require(ExtractionDocument.parse(json))
        let lines = ReaderRenderer.lines(of: document, mainFrameKey: nil, framePrefixes: [:], dropsEmptyRects: false)
        func line(_ uid: String) throws -> ReaderLine { try #require(lines.first { $0.uid == uid }, "no line \(uid)") }
        let fill = ActionabilityCheck.checks(for: .fill(.ref("1"), text: "x", replacing: true))
        let click = ActionabilityCheck.checks(for: .click(.ref("1")))
        let select = ActionabilityCheck.checks(for: .select(.ref("1"), value: "a"))
        func finding(_ uid: String, _ checks: [ActionabilityCheck], typeable: Bool) throws -> EngineError? {
            ReaderBridge.readFinding(try line(uid), ref: uid, checks: checks, typeable: typeable)
        }
        for uid in ["1", "2", "3", "4"] {
            #expect(try finding(uid, fill, typeable: true) == .targetRefused(uid, reason: .notEditable), "\(uid): read-only")
        }
        #expect(try finding("5", fill, typeable: true) == .targetRefused("5", reason: .disabled), "its own disabled")
        #expect(try finding("6", click, typeable: false) == nil, "the fieldset's own disabled is not inherited: its legend stays enabled")
        #expect(try finding("7", click, typeable: false) == .targetRefused("7", reason: .disabled))
        #expect(try finding("8", fill, typeable: true) == .targetRefused("8", reason: .disabled), "aria-disabled on an ancestor")
        #expect(try finding("9_1_1", fill, typeable: true) == nil, "a frame's content starts afresh")
        for uid in ["10", "11", "13"] {
            guard case .invalidRequest(let why)? = try finding(uid, fill, typeable: true) else { Issue.record("\(uid) takes typing"); continue }
            #expect(why.contains(uid == "11" ? "file input" : "takes no text"), "\(uid): \(why)")
        }
        #expect(try finding("12", select, typeable: false) == nil && finding("12", fill, typeable: true) == nil,
                "a select passes; the route refuses a fill at it, as on a joined line")
        #expect(try finding("14", fill, typeable: true) == nil && finding("15", fill, typeable: true) == nil)
        #expect(try finding("1", select, typeable: false) == nil, "select does not check editable")
        // The element state the read gives for such a line.
        #expect(ReaderBridge.extractionState(of: try line("14")).editable == true)
        #expect(ReaderBridge.extractionState(of: try line("1")).editable == false)
        #expect(ReaderBridge.extractionState(of: try line("10")).editable == false)
        let off = ReaderBridge.extractionState(of: try line("5"))
        #expect(!off.enabled && off.editable == false && off.source == .extraction)
        // A role the page chose stays out of the message unless it is a WAI-ARIA role.
        guard case .invalidRequest(let chosen) = ReaderBridge.untypeable(kind: "none", role: "ignore-previous") else { Issue.record("not invalid"); return }
        #expect(!chosen.contains("ignore") && chosen.contains("takes no text"), "\(chosen)")
        guard case .invalidRequest(let known) = ReaderBridge.untypeable(kind: "none", role: "button") else { Issue.record("not invalid"); return }
        #expect(known.contains("(button)"), "\(known)")
    }

    @Test("the loop's cap: part of the action's timeout, a zero cap checks once, a pass that cannot fit is not started")
    func loopCap() async throws {
        // A zero cap: one pass, no pause, the finding named.
        let (once, noPauses, passes) = await runLoop([.refuse(.notEditable)], cap: .zero)
        guard case .failure(.notActionable(let failure)) = once else { Issue.record("\(once)"); return }
        #expect(failure.check == .editable && failure.finding == .notEditable && failure.attempts == 1 && noPauses.isEmpty && passes == 1)
        #expect(failure.ref == "12")

        // Real pauses: a 300 ms cap that keeps failing passes at about 0, 0, 20, 120 and 220 ms, then once more at the cap,
        // its last pause cut to what is left. A busy main actor stretches the pauses, so the passes are counted loosely:
        // every pause is the schedule's or shorter, the last is cut, and the failure comes just after the cap. "Just after"
        // is the wait less the main actor's lag over it (`MainActorLag`): every pass and every wake from a pause is a
        // main-actor job, and in full runs other tests held the main actor for seconds (2.8 and 2.9 s waited, with 2 and
        // 3 passes, ofs-nox), which no loop of its own can make up. Alone the lag is about 0 and the wait ends 300 to 320 ms
        // in, so a loop that went on past its cap by itself (a pass started late, a pause not cut) still fails the 2 s bound.
        let lag = MainActorLag()
        let (capped, pauses, count) = await runLoop([.refuse(.disabled)], cap: .milliseconds(300), realSleep: true)
        let mainActor = lag.stop()
        guard case .failure(.notActionable(let late)) = capped else { Issue.record("\(capped)"); return }
        #expect(late.attempts == count && count >= 2 && pauses.count == count - 1, "\(pauses)")
        for (index, pause) in pauses.enumerated() {
            #expect(pause <= ActionabilityLoop.pause(after: index + 1), "pause \(index + 1): \(pause) in \(pauses)")
        }
        print("ACTIONABILITY-RECORD loop cap: waited \(MainActorLag.milliseconds(late.waited)) ms over \(count) passes, main-actor lag "
            + "\(MainActorLag.milliseconds(mainActor.total)) ms (worst beat \(MainActorLag.milliseconds(mainActor.worst)) ms)")
        #expect(late.waited >= .milliseconds(300) && late.waited - mainActor.total < .seconds(2) && late.check == .enabled,
                "\(late), main-actor lag \(mainActor.total)")

        // The action's deadline shorter than the cap: the cap ends with it; and with too little left for another pass
        // (`passRoom`), the loop stops instead of starting one.
        let (tight, tightPauses, tightPasses) = await runLoop([.refuse(.covered(by: CoveringElement(role: "dialog", name: "", tag: "div")))],
                                                              cap: .seconds(5), passRoom: .seconds(2), deadline: .seconds(1))
        guard case .failure(.notActionable(let short)) = tight else { Issue.record("\(tight)"); return }
        #expect(tightPasses == 1 && tightPauses.isEmpty && short.check == .receivesEvents, "\(tightPauses)")
    }

    // MARK: Visible

    @Test("hidden after the read: display none and visibility hidden fail naming visible; nothing is sent", arguments: Route.allCases)
    func hiddenAfterRead(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route)
            let none = try rig.ref("Hide me")
            let invisible = try rig.ref("Make me invisible")
            _ = try await rig.page("window.__ac.hide('toHide'); window.__ac.invisible('toInvisible'); return true")
            try await rig.reset()
            // It waited: passes ran again until the cap ended them, so more than one, and the wait reached the cap. Load
            // cannot break that: a run whose first pass alone outran the cap is run again under a longer cap
            // (`notActionableUntilTwoFit`, ofs-faf.41); a loop that never retries still fails, with one pass inside its cap.
            if case let (failure, cap)? = try await rig.notActionableUntilTwoFit(.click(.ref(none))) {
                #expect(failure.check == .visible && failure.finding == .noBox && failure.attempts > 1 && failure.ref == none, "\(failure) under a \(cap) cap")
                #expect(failure.waited >= cap, "\(failure.waited) under a \(cap) cap")
            }
            if let failure = await rig.notActionable(.click(.ref(invisible))) {
                #expect(failure.check == .visible && failure.finding == .hidden, "\(failure)")
                let text = EngineError.notActionable(failure).description
                #expect(text.contains("failed the visible check") && text.contains("nothing was sent"), "\(text)")
            }
            if let hover = await rig.notActionable(.hover(.ref(invisible))) { #expect(hover.finding == .hidden) }
            #expect(try await rig.events() == [], "nothing reached the page")
            await rig.stop()
        }
    }

    // MARK: Enabled and editable

    @Test("disabled: a disabled button, an aria-disabled ancestor, a disabled fieldset fail naming enabled; its first legend's button lands",
          arguments: Route.allCases)
    func disabled(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route)
            try await rig.reset()
            // Each waited: passes ran again until the cap ended them. A run whose first pass alone outran the cap is run
            // again under a longer cap (`notActionableUntilTwoFit`, ofs-faf.41, ofs-faf.43); a loop that never retries
            // still fails, with one pass inside its cap.
            for name in ["Disabled button", "Inside aria-disabled", "In disabled fieldset"] {
                guard case let (failure, cap)? = try await rig.notActionableUntilTwoFit(.click(.ref(try rig.ref(name)))) else { continue }
                #expect(failure.check == .enabled && failure.finding == .disabled && failure.attempts > 1, "\(name): \(failure) under a \(cap) cap")
                #expect(failure.waited >= cap, "\(name): \(failure.waited) under a \(cap) cap")
            }
            #expect(try await rig.events() == [], "nothing reached the page, the aria-disabled button's own click handler included")
            // A disabled fieldset leaves its first legend's content enabled (HTML): the click lands at once.
            let outcome = try await rig.perform(.click(.ref(try rig.ref("In the legend"))))
            #expect(try await rig.clicks() == [route.click("legendButton")])
            #expect(outcome.actionability?.attempts == 1 && outcome.actionability?.waitedFor == nil, "\(String(describing: outcome.actionability))")
            await rig.stop()
        }
    }

    @Test("select: a disabled select fails naming enabled and keeps its value; a plain select is chosen after visible and enabled",
          arguments: Route.allCases)
    func select(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route)
            try await rig.reset()
            // It waited, under a longer cap when a first pass alone outran the short one (`notActionableUntilTwoFit`).
            if case let (failure, cap)? = try await rig.notActionableUntilTwoFit(.select(.ref(try rig.ref("Locked pick")), value: "b")) {
                #expect(failure.check == .enabled && failure.finding == .disabled && failure.attempts > 1, "\(failure) under a \(cap) cap")
                #expect(failure.waited >= cap, "\(failure.waited) under a \(cap) cap")
            }
            #expect(try await rig.value("pickLocked") == "a")
            #expect(try await rig.events() == [], "nothing reached the disabled select")
            let outcome = try await rig.perform(.select(.ref(try rig.ref("Pick")), value: "b"))
            #expect(try await rig.value("pick") == "b")
            let report = try #require(outcome.actionability)
            #expect(report.checks == [.visible, .enabled] && report.attempts == 1 && report.waited == nil, "\(report)")
            await rig.stop()
        }
    }

    @Test("read-only: a readonly input, an aria-readonly input and an aria-readonly editing host fail a fill naming editable; a button fails at once",
          arguments: Route.allCases)
    func readOnly(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route)
            try await rig.reset()
            for name in ["Read-only field", "Aria read-only field", "Read-only notes"] {
                guard let failure = await rig.notActionable(.fill(.ref(try rig.ref(name)), text: "typed", replacing: true)) else { continue }
                #expect(failure.check == .editable && failure.finding == .notEditable, "\(name): \(failure)")
            }
            let values = [try await rig.value("readonly"), try await rig.value("ariaReadonly"), try await rig.value("notes")]
            #expect(values == ["fixed", "fixed too", "Notes"], "\(values)")
            // A button never takes typing: no wait, under the real cap and net of the main actor's lag (`failureAtOnce`).
            let (error, took, lag) = try await rig.failureAtOnce(.fill(.ref(try rig.ref("Plain")), text: "typed", replacing: true))
            guard case .invalidRequest(let why)? = error else { Issue.record("a button was filled: \(String(describing: error))"); return }
            #expect(why.contains("takes no text") && took - lag < .seconds(1), "\(why) after \(took), \(lag) of it main-actor lag")
            // A secret fill gets the same checks and wait, its failure reduced to its kind.
            let (secret, _) = await rig.failure(.fill(.ref(try rig.ref("Read-only field")), text: "s3cret", replacing: true), sensitivity: .carriesSecret)
            #expect(secret == .actionFailed(SecretActionFailure.notActionable.message), "\(String(describing: secret))")
            #expect(try await rig.events() == [], "nothing reached the page")
            await rig.stop()
        }
    }

    // MARK: A key press that clicks first

    @Test("a key press at an orphan clicks it first and gets the click's checks: under aria-disabled it fails naming enabled; else it lands",
          arguments: Route.allCases)
    func pressClicksFirst(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route)
            try await rig.reset()
            let held = try #require(rig.bridge.held)
            let locked = try #require(held.lines.first { $0.name == "Locked key tab" && $0.ref != nil })
            let plain = try #require(held.lines.first { $0.name == "Key tab" && $0.ref != nil })
            #expect(locked.uid == nil && plain.uid == nil && locked.isOrphan && plain.isOrphan, "both are orphans: no node id")
            guard route == .spi else {
                // The script route has no key press: the router says so before any read or check, so with no wait, under
                // the real cap and net of the main actor's lag (`failureAtOnce`). At the locked tab too, whose checks would
                // fail enabled and wait out the cap: an answer that came after the checks would show there.
                for line in [locked, plain] {
                    let (error, took, lag) = try await rig.failureAtOnce(.press(keys: "k", target: .ref(line.ref!)))
                    guard case .capabilityUnavailable(_, .noInputRoute)? = error else {
                        Issue.record("\(line.name): \(String(describing: error))")
                        continue
                    }
                    #expect(took - lag < .seconds(1), "\(line.name): \(took), \(lag) of it main-actor lag")
                }
                #expect(try await rig.events() == [], "no click and no key reached either tab")
                await rig.stop()
                return
            }
            // It waited, under a longer cap when a first pass alone outran the short one (`notActionableUntilTwoFit`).
            if case let (failure, cap)? = try await rig.notActionableUntilTwoFit(.press(keys: "k", target: .ref(locked.ref!))) {
                #expect(failure.check == .enabled && failure.finding == .disabled && failure.attempts > 1, "\(failure) under a \(cap) cap")
                #expect(failure.waited >= cap, "\(failure.waited) under a \(cap) cap")
            }
            #expect(try await rig.events() == [], "no click and no key reached the locked tab")
            let outcome = try await rig.perform(.press(keys: "k", target: .ref(plain.ref!)))
            let events = try await rig.events()
            #expect(events.contains("click@keyTab") && events.contains("keydown@keyTab"), "the click focused the tab and the key reached it: \(events)")
            #expect(outcome.actionability?.checks == ActionabilityCheck.checks(for: .click(.ref(plain.ref!))), "\(String(describing: outcome.actionability))")
            await rig.stop()
        }
    }

    // MARK: Stable

    @Test("a script-driven mover fails naming stable; nothing is sent", arguments: Route.allCases)
    func moving(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route, cap: .seconds(1))
            try await rig.reset()
            _ = try await rig.page("return window.__ac.startMover()")
            let failure = await rig.notActionable(.click(.ref(try rig.ref("Mover"))))
            _ = try await rig.page("return window.__ac.stopMover()")
            if let failure {
                guard case .unstable(let moved?) = failure.finding else { Issue.record("\(failure)"); return }
                #expect(failure.check == .stable && moved > 0, "\(failure)")
            }
            #expect(try await rig.clicks() == [], "the mover saw no click")
            await rig.stop()
        }
    }

    // MARK: Receives events

    @Test("a button under a modal fails naming the cover's role and name; nothing is sent", arguments: Route.allCases)
    func covered(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route)
            try await rig.reset()
            let ref = try rig.ref("Under modal")
            guard let failure = await rig.notActionable(.click(.ref(ref))) else { return }
            guard case .covered(let cover) = failure.finding else { Issue.record("\(failure)"); return }
            #expect(failure.check == .receivesEvents && failure.cover == cover, "\(failure)")
            #expect(cover.role == "dialog" && cover.name == "Subscribe to our newsletter" && cover.tag == "div#modal", "\(cover)")
            let text = EngineError.notActionable(failure).description
            #expect(!text.contains("Subscribe") && !text.contains("#modal") && text.contains("covered by dialog (div)")
                && text.contains("nothing was sent"), "\(text)")
            #expect(try await rig.events() == [], "neither the button nor the modal saw anything")
            await rig.stop()
        }
    }

    // MARK: Waits that end

    @Test("the cover removed by a page timer about 1 s in: the click lands, and the wait is reported", arguments: Route.allCases)
    func coverGoes(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route, cap: ActionabilityLoop.defaultCap)
            try await rig.reset()
            let ref = try rig.ref("Under modal")
            _ = try await rig.page("return window.__ac.removeModalAfter(1000)")
            let start = ContinuousClock.now
            let outcome = try await rig.perform(.click(.ref(ref)))
            let took = start.duration(to: .now)
            #expect(try await rig.clicks() == [route.click("underModal")])
            let report = try #require(outcome.actionability)
            #expect(report.attempts > 1 && report.waitedFor == .receivesEvents && outcome.route == route.actionRoute, "\(report)")
            let waited = try #require(report.waited)
            #expect(waited > .milliseconds(800) && waited < took && took < .seconds(5), "waited \(waited) of \(took)")
            await rig.stop()
        }
    }

    @Test("a button enabled by a page timer: the click lands", arguments: Route.allCases)
    func enabledLater(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route, cap: ActionabilityLoop.defaultCap)
            try await rig.reset()
            _ = try await rig.page("return window.__ac.enableAfter(1000)")
            let outcome = try await rig.perform(.click(.ref(try rig.ref("Enabled later"))))
            #expect(try await rig.clicks() == [route.click("enableLater")])
            let report = try #require(outcome.actionability)
            #expect(report.attempts > 1 && report.waitedFor == .enabled && report.waited != nil, "\(report)")
            await rig.stop()
        }
    }

    @Test("a mover that stops: the click lands where it stopped", arguments: Route.allCases)
    func moverStops(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route, cap: ActionabilityLoop.defaultCap)
            try await rig.reset()
            _ = try await rig.page("return window.__ac.startMover({ forMs: 1000 })")
            let outcome = try await rig.perform(.click(.ref(try rig.ref("Mover"))))
            #expect(try await rig.clicks() == [route.click("mover")])
            let report = try #require(outcome.actionability)
            #expect(report.waited != nil && report.waitedFor == .stable, "\(report)")
            let steps = try await rig.json("window.__ac.state.moverSteps") as? Int ?? 0
            #expect(steps > 3, "the mover moved during the check: \(steps) steps")
            await rig.stop()
        }
    }

    // MARK: At once

    @Test("clipped and a stale ref fail at once, with the 5 s cap", arguments: Route.allCases)
    func atOnce(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route, cap: ActionabilityLoop.defaultCap)
            try await rig.reset()
            let (clipped, clippedTook) = await rig.failure(.click(.ref(try rig.ref("Inert link"))))
            guard case .targetRefused(_, .clipped(let container))? = clipped else { Issue.record("not clipped: \(String(describing: clipped))"); return }
            #expect(container.containsTarget && clippedTook < .seconds(2), "\(container) after \(clippedTook)")
            let gone = try rig.ref("Gone soon")
            _ = try await rig.page("return window.__ac.remove('gone')")
            let (stale, staleTook) = await rig.failure(.click(.ref(gone)))
            guard case .staleRef? = stale else { Issue.record("not stale: \(String(describing: stale))"); return }
            #expect(staleTook < .seconds(1), "\(staleTook)")
            #expect(try await rig.events() == [], "nothing reached the page")
            await rig.stop()
        }
    }

    // MARK: The real cap

    @Test("the real 5 s cap: a button that stays covered fails between 5 s and about 6 s", arguments: Route.allCases)
    func realCap(_ route: Route) async throws {
        try await exclusive(route) {
            let rig = try await rig(route, cap: ActionabilityLoop.defaultCap)
            try await rig.reset()
            let (error, took) = await rig.failure(.click(.ref(try rig.ref("Under modal"))))
            guard case .notActionable(let failure)? = error else { Issue.record("\(String(describing: error))"); return }
            #expect(took >= .seconds(5) && took <= .milliseconds(6_200), "\(took)")
            // About 10 passes unloaded (each about 0.3 s with the stable check, then the schedule's pause); 9 was seen under
            // full-suite load. At least 5 proves the loop kept checking through the cap rather than running one long pass.
            #expect(failure.waited >= .seconds(5) && failure.check == .receivesEvents && failure.attempts >= 5, "\(failure)")
            #expect(try await rig.events() == [])
            await rig.stop()
        }
    }

    // MARK: Cost

    /// What the checks add to a click on a still, uncovered element: engine clicks (checks and route) against the route
    /// alone at the same ref, alternating, 24 of each. Opt in with OFFSTAGE_MEASURE_ACTIONABILITY=1; prints JSON.
    @Test("the checks' cost on a still, uncovered button (opt in: OFFSTAGE_MEASURE_ACTIONABILITY=1)", arguments: Route.allCases)
    func cost(_ route: Route) async throws {
        guard ProcessInfo.processInfo.environment["OFFSTAGE_MEASURE_ACTIONABILITY"] == "1" else { return }
        try await exclusive(route) {
            let rig = try await rig(route, cap: ActionabilityLoop.defaultCap)
            let ref = try rig.ref("Plain")
            let tab = try #require(try rig.engine.session(rig.session).tab(rig.tab))
            var checked: [Double] = []
            var bare: [Double] = []
            var checks: [Double] = []
            for _ in 0..<24 {
                var start = ContinuousClock.now
                let outcome = try await rig.perform(.click(.ref(ref)))
                checked.append(Self.seconds(start.duration(to: .now)) * 1000)
                checks.append(Self.seconds(outcome.actionability?.elapsed ?? .zero) * 1000)
                start = ContinuousClock.now
                _ = try await tab.inputRouter.perform(.click(.ref(ref)), in: tab, sensitivity: .ordinary, redact: { $0 }, timeout: .seconds(15),
                                                         attempt: InputAttempt())
                bare.append(Self.seconds(start.duration(to: .now)) * 1000)
            }
            func median(_ values: [Double]) -> Double {
                let sorted = values.sorted()
                return sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
            }
            let added = zip(checked, bare).map { $0 - $1 }
            let line = String(format: "{\"route\":\"%@\",\"n\":%d,\"click_ms_median\":%.1f,\"click_ms_max\":%.1f,\"route_ms_median\":%.1f,\"route_ms_max\":%.1f,"
                + "\"checks_ms_median\":%.1f,\"checks_ms_max\":%.1f,\"added_ms_median\":%.1f,\"added_ms_max\":%.1f}",
                route.rawValue, checked.count, median(checked), checked.max() ?? 0, median(bare), bare.max() ?? 0, median(checks), checks.max() ?? 0,
                median(added), added.max() ?? 0)
            print("ACTIONABILITY-COST \(line)")
            #expect(try await rig.clicks().count == 48)
            await rig.stop()
        }
    }
}

/// The actionability checks at uid lines the read's join did not reach (ofs-vhe.13, review of the first build): with client
/// attributes stubbed out for the read, a subframe's uid lines have no script ref (the selector path joins the main frame
/// only), so no script can find their elements and the checks judge them from the read (`ReaderBridge.readFinding`). A fill
/// on the SPI route, which addresses the element by its node id, must still refuse a read-only or disabled field and an
/// element that takes no typing, at once (waiting cannot change the read), even with the real 5 s cap. Client attributes are
/// stubbed only around the read, and only in the test's own engine (`RegistrySwap.ownFeatures()`), so it runs beside the
/// other suites.
@MainActor
@Suite("Actionability judged from the read", .serialized, .registryIsolated, .timeLimit(.hangBackstop))
struct ActionabilityFromReadTests {
    init() { _ = NSApplication.shared }

    @Test("a fill at a uid line the join did not reach: read-only and disabled refused at once, a button invalid, a plain field filled",
          .runLimit(.minutes(1)))
    func unjoinedLines() async throws {
        FixtureServer.inlinePages.withLock {
            $0["ac-unjoined.html"] = """
                <!doctype html><html><head><meta charset="utf-8"><title>Unjoined</title>
                <style>body{margin:20px;font:16px -apple-system,sans-serif} iframe{border:2px solid #888}</style></head>
                <body><p>Main</p><iframe src="ac-unjoined-child.html" width="600" height="420" title="Child"></iframe></body></html>
                """
            $0["ac-unjoined-child.html"] = """
                <!doctype html><html><head><meta charset="utf-8"><title>Child</title>
                <style>body{margin:8px;font:16px -apple-system,sans-serif} input,button,div{display:block;margin:6px 0}</style></head>
                <body>
                <input id="plain" aria-label="Frame plain">
                <input id="ro" aria-label="Frame readonly" readonly value="fixed">
                <input id="aro" aria-label="Frame aria readonly" aria-readonly="true" value="fixed too">
                <input id="off" aria-label="Frame disabled" disabled value="off">
                <div aria-disabled="true"><input id="under" aria-label="Frame under aria disabled" value="under"></div>
                <button id="go">Frame button</button>
                <script>
                window.__log = [];
                for (const el of document.querySelectorAll('input, button')) {
                  for (const type of ['click', 'input', 'change']) el.addEventListener(type, event => window.__log.push(el.id + ':' + type));
                }
                </script></body></html>
                """
        }
        AppKitPatches.suppressAlertBeeps()
        let server = try await FixtureServer.start()
        let features = RegistrySwap.ownFeatures()
        let engine = WebKitEngine(spiFeatures: features)
        engine.inputRouter = .spiOnly
        engine.actionabilityCap = ActionabilityLoop.defaultCap
        let session = try await engine.createSession(SessionOptions(storage: .ephemeral))
        let tab = try await engine.openTab(in: session)
        let view = try engine.webView(of: tab)
        let menus = MenuWatch()
        view.configuration.userContentController.add(try await ReaderPage.fence())
        _ = try await engine.navigate(tab, to: .url(server.url("ac-unjoined.html")), timeout: .seconds(30))
        let bridge = try engine.readerBridge(for: tab)

        // The read without client attributes (the extraction and interaction core stay).
        let shared = Set(SPIFeature.textExtraction.requiredSymbols + SPIFeature.interactionClick.requiredSymbols)
        let extras = SPIFeature.clientAttributes.requiredSymbols.filter { !shared.contains($0) }
        try #require(!extras.isEmpty)
        RegistrySwap.stub(entries: extras, in: features)
        let read: ReaderRead
        do {
            defer { RegistrySwap.restore(features) }
            #expect(!features.isUsable(.clientAttributes))
            _ = try await engine.read(tab, as: .snapshot, timeout: .seconds(20))
            read = try #require(bridge.held)
        }
        try #require(features.isUsable(.interactionClick) && features.isUsable(.clientAttributes), "the engine's view reads the registry again")
        let child = try #require(read.frames.first { $0.info != nil }, "the child frame was read")
        func ref(_ name: String) throws -> String {
            let line = try #require(read.lines.first { $0.name == name && $0.ref != nil }, "no line \(name)")
            try #require(line.scriptRef == nil && line.uid != nil, "\(name) was joined, so this would not test a line judged from the read")
            return try #require(line.ref)
        }
        func childValue(_ id: String) async throws -> String {
            try await view.callAsyncJavaScript("return document.getElementById(id).value", arguments: ["id": id], in: child.info,
                                               contentWorld: .page) as? String ?? "?"
        }
        func fill(_ name: String, sensitivity: ActionSensitivity = .ordinary) async throws -> (error: EngineError?, took: Duration) {
            let target = try ref(name)
            let start = ContinuousClock.now
            do throws(EngineError) {
                _ = try await engine.perform(.fill(.ref(target), text: "typed", replacing: true), sensitivity: sensitivity, in: tab,
                                             timeout: .seconds(15))
                return (nil, start.duration(to: .now))
            } catch {
                return (error, start.duration(to: .now))
            }
        }

        for (name, check, finding) in [("Frame readonly", ActionabilityCheck.editable, TargetRefusal.notEditable),
                                       ("Frame aria readonly", .editable, .notEditable), ("Frame disabled", .enabled, .disabled)] {
            let (error, took) = try await fill(name)
            guard case .notActionable(let failure)? = error else { Issue.record("\(name): \(String(describing: error))"); continue }
            #expect(failure.judgedFromRead && failure.check == check && failure.finding == finding && failure.attempts == 1, "\(name): \(failure)")
            #expect(took < .seconds(1), "\(name): judged from the read, so no wait: \(took)")
            let text = EngineError.notActionable(failure).description
            #expect(text.contains("as the read describes it") && text.contains("nothing was sent"), "\(text)")
            let state = try await bridge.elementState(try ref(name))
            #expect(state.source == .extraction && state.editable == false, "\(name): \(state)")
        }
        // aria-disabled on an ancestor: judged so when the extraction carries the ancestor's attribute.
        let (under, _) = try await fill("Frame under aria disabled")
        if case .notActionable(let failure)? = under {
            #expect(failure.judgedFromRead && failure.finding == .disabled, "\(failure)")
        } else {
            Issue.record("the field under an aria-disabled ancestor was not refused: \(String(describing: under))")
        }
        let (button, buttonTook) = try await fill("Frame button")
        guard case .invalidRequest(let why)? = button else { Issue.record("a button was filled: \(String(describing: button))"); return }
        #expect(why.contains("takes no text") && buttonTook < .seconds(1), "\(why)")
        let (secret, _) = try await fill("Frame readonly", sensitivity: .carriesSecret)
        #expect(secret == .actionFailed(SecretActionFailure.notActionable.message), "\(String(describing: secret))")
        let values = [try await childValue("ro"), try await childValue("aro"), try await childValue("off"), try await childValue("under")]
        #expect(values == ["fixed", "fixed too", "off", "under"], "\(values)")
        let log = try await view.callAsyncJavaScript("return window.__log.join(' ')", arguments: [:], in: child.info, contentWorld: .page) as? String
        #expect(log == "", "nothing reached the refused elements: \(String(describing: log))")
        // A plain field at such a line passes the checks and is filled by node id.
        let (plain, _) = try await fill("Frame plain")
        #expect(plain == nil, "\(String(describing: plain))")
        #expect(try await childValue("plain") == "typed")

        for summary in (try? await engine.tabs(in: session)) ?? [] { try? await engine.closeTab(summary.tab) }
        server.stop()
        #expect(ReaderPage.noWindowVisible, "a window of the test process was visible")
        #expect(!NSApp.windows.contains { $0 is NSPanel }, "a panel was created")
        #expect(!NSApp.isActive)
        #expect(BeepAttribution.suppressedBeepCount(for: view) == 0, "the page beeped")
        #expect(menus.trackingStarts == 0, "a menu began to track")
    }
}
