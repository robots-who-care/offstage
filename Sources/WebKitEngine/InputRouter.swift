import AppKit
import OffstageEngine
import SPIGuard

// MARK: Drivers

/// One input route, as the router drives it (ofs-vhe.10; docs/architecture.md, "Input router"). Three exist, in the
/// automatic order: the SPI driver (`InputActor`, and `ReaderBridge.perform` for refs, with the point route), the NSEvent
/// driver (`NSEventInputDriver`, ofs-5uz.3: a tab hosted live only) and the script driver (`ReaderBridge.performByScript`).
///
/// What a driver owes the router:
/// - `unavailability(for:in:)`: whether it can take the action at all, from the capability record and the action's kind
///   and target alone, before anything is sent (no page call). A route ruled out here is never tried.
/// - `InputAttempt.willSend()` at the moment it hands input to the page (or to WebKit for the page), so an action the page
///   may have seen part of is never sent again by another route. Page calls that carry no input do not count: a resolve,
///   an identity check, a hit test, or the point route scrolling the element into view (the page sees its own `scroll`
///   events, no pointer, key or input event), so a route that falls through may leave the page scrolled.
/// - `InputAttempt.routeCannot(_:_:)` at the place it finds that it cannot do the action (a `RouteFailure.Reason`), before
///   anything is sent. That is the only way a driver moves an action to the next route: every other error it throws,
///   whatever its kind, is the action's answer.
@MainActor
protocol InputDriver {
    var route: ActionRoute { get }

    /// Why this route cannot take `action` here, or nil when it can try it.
    func unavailability(for action: PageAction, in context: InputRouteContext) -> String?

    /// Sends `action` to `tab`'s page. The outcome need not name the route: the router does.
    func perform(_ action: PageAction, in tab: WebKitTab, sensitivity: ActionSensitivity,
                 redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome
}

/// What a driver may consult before anything is sent.
struct InputRouteContext {
    /// The web view has WebKit's text extraction setting on (the SPI route's input runs through it). The setting, not
    /// the extraction call: with only the extraction's `WKWebView` selector missing the setting stays on and the SPI route
    /// stays open (ofs-xqd.23; `SPIConfiguration.isTextExtractionSettingOn`).
    var textExtractionEnabled: Bool
    /// The capability record: `SPIRegistry` in the product, one engine's own in tests, each with the tab's web view's SPI
    /// view (`SPIFeatures`).
    var isUsable: @MainActor (SPIFeature) -> Bool
    /// The window the tab's web view is in: the live host window, or nil for a tab hosted hidden (the NSEvent route needs
    /// the former, ofs-5uz.3).
    var hostWindow: NSWindow? = nil
}

/// Trusted input through WebKit's interaction SPI: at a ref, the reader bridge (the point route for clicks and hovers,
/// the node id for the rest, ofs-vhe.8); at a node or a point, the input actor (ofs-vhe.7).
struct SPIInputDriver: InputDriver {
    var route: ActionRoute { .spi }

    func unavailability(for action: PageAction, in context: InputRouteContext) -> String? {
        guard context.textExtractionEnabled else { return "text extraction is not enabled on this web view" }
        if case .press(let keys, _) = action, let detail = Self.keyDetail(keys) { return detail }
        let missing = action.interactionFeatures.filter { !context.isUsable($0) }.map(\.rawValue)
        guard !missing.isEmpty else { return nil }
        return missing.joined(separator: " and ") + (missing.count == 1 ? " is unavailable" : " are unavailable")
    }

    /// WebKit's key press takes a key and no modifier flags (ofs-5uz.3).
    static let chordDetail = "WebKit's key press takes no modifier keys, so a chord needs the NSEvent route"

    /// Why WebKit's key press cannot send `keys`, or nil when it may: a chord, or a named key it has no spelling for
    /// (`KeyPress.liveOnlyKeys`, measured, ofs-pn5: it would type the name's letters). Either is ruled out before anything is
    /// sent, so the automatic order goes on to the NSEvent route on a live tab, and a session pinned to this route gets the
    /// no-route error naming this reason.
    static func keyDetail(_ keys: String) -> String? {
        if KeyChord.parse(keys) != nil { return chordDetail }
        guard let named = KeyPress.namedKey(keys), KeyPress.keyPressSpelling(for: named) == nil else { return nil }
        return Keystrokes.keyPressCannotSend(named)
    }

    func perform(_ action: PageAction, in tab: WebKitTab, sensitivity: ActionSensitivity,
                 redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        if action.targetsRef {
            return try await tab.reader.perform(action, sensitivity: sensitivity, redact: redact, timeout: timeout)
        }
        // WebKit's key press with no node id reaches only the main frame's document: follow a focus inside a frame (ofs-285.1).
        if case .press(let keys, nil) = action {
            return try await tab.reader.pressAtFocus(keys, sensitivity: sensitivity, redact: redact, timeout: timeout)
        }
        return try await tab.input.perform(action, sensitivity: sensitivity, redact: redact, timeout: timeout)
    }
}

/// Untrusted script events from Offstage's private world (ofs-vhe.9): the floor. It presses no keys, types nothing per key
/// and takes no WebKit node id, so those actions are ruled out before anything is sent. Its paste-style fill is WebKit's
/// editing command, labeled `ActionRoute.scriptEditing` (ofs-vhe.11).
struct ScriptInputDriver: InputDriver {
    var route: ActionRoute { .script }

    func unavailability(for action: PageAction, in context: InputRouteContext) -> String? {
        if case .press = action { return ReaderBridge.pressDetail }
        if case .fill(_, _, _, .perKey) = action { return ReaderBridge.perKeyDetail }
        if case .node(let node)? = action.target { return ReaderBridge.nodeDetail(node) }
        return nil
    }

    func perform(_ action: PageAction, in tab: WebKitTab, sensitivity: ActionSensitivity,
                 redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        try await tab.reader.performByScript(action, sensitivity: sensitivity, redact: redact, timeout: timeout)
    }
}

// MARK: The router

/// Chooses the input route for each action and moves it to the next route when one cannot do it (ofs-vhe.10).
///
/// **Order.** `automatic` (the product) tries the drivers in `drivers` order, SPI, NSEvent, script, leaving out each route
/// that rules itself out for the action (`InputDriver.unavailability`): a Mac without the interaction SPI goes to the
/// NSEvent route when the tab is hosted live and to the script route when it is hidden (no window for NSEvents). `only(route)` tries that route alone, with no fallthrough: tests, and
/// `harness/refs.zsh --route spi` (`WebKitEngine.pinInputRoute`). With no route left the action fails at once, before
/// anything is sent, with `capabilityUnavailable(gap: .noInputRoute)` naming each route's reason.
///
/// **Fallthrough.** When a route fails, the next is tried within the same call, with what is left of the timeout, only
/// when all of these hold (`InputAttempt.fallthroughReason(after:redact:)`):
/// - its driver reported a `RouteFailure.Reason` (the SPI missing at run time, WebKit refusing the interaction, a target
///   the route cannot address) and the error it threw is that very report's error (redacted at most, never another
///   error of the same kind), or it timed out, and either way it had sent the page nothing;
/// - the action carries no secret (a secret action's failure is its answer, and its secret goes to one route only);
/// - the call was not canceled (a dialog the action raised ends it) and time is left.
/// Everything else is the action's answer and is thrown as it is: `targetRefused` for any reason (a script click after it
/// would click through the cover; the actionability loop above the router, ofs-vhe.13, runs the whole router again, SPI
/// first, for the refusals waiting can clear, and its `notActionable` never reaches a driver), the menu gate's refusal, `invalidRequest`, `actionFailed`, `staleRef`, a dialog, the
/// fill lock, a timeout after something was sent (no double clicks, no double typing). The last route's error is thrown
/// as it is too: with `only(.spi)` an action fails exactly as the SPI route fails.
///
/// **Outcomes.** The outcome names the route that ran (`ActionOutcome.route`) and the routes that failed before it, with
/// why (`ActionOutcome.failedRoutes`).
///
/// Tests set one per engine (`WebKitEngine.inputRouter`): a forced mode, a capability record of their own
/// (`withoutInteractionSPI`) or a driver that fails on purpose, never by swapping the process-wide `SPIRegistry`, which
/// other suites read while they run (ofs-396, ofs-faf.34).
@MainActor
struct InputRouter {
    enum Mode: Sendable, Equatable {
        case automatic
        case only(ActionRoute)
    }

    var mode: Mode = .automatic
    var isUsable: @MainActor (SPIFeature) -> Bool = { SPIRegistry.isUsable($0) }
    /// The drivers, in the automatic order.
    var drivers: [any InputDriver] = [SPIInputDriver(), NSEventInputDriver(), ScriptInputDriver()]
    /// Dev faults a session's pin injects (ofs-57v.10, `InputFault`), handed to every attempt; none outside such a pin.
    var faults: Set<InputFault> = []

    static var standard: InputRouter { InputRouter() }
    static var spiOnly: InputRouter { InputRouter(mode: .only(.spi)) }
    static var scriptOnly: InputRouter { InputRouter(mode: .only(.script)) }
    static var nseventOnly: InputRouter { InputRouter(mode: .only(.nsevent)) }

    /// The capability record with every interaction feature unavailable, as on a Mac without the SPI; nothing else changes.
    static var withoutInteractionSPI: InputRouter {
        InputRouter(isUsable: { feature in !SPIFeature.interactionFeatures.contains(feature) && SPIRegistry.isUsable(feature) })
    }

    /// The routes the router would try for `action`, in order, and the routes it leaves out, with why.
    @MainActor
    struct Plan {
        let drivers: [any InputDriver]
        let ruledOut: [(route: ActionRoute, reason: String)]

        var routes: [ActionRoute] { drivers.map { $0.route } }
    }

    /// `features` is the tab's web view's SPI view (`SPIFeatures.of`): a feature counts as usable when the router's record
    /// and that view both say so, so an engine whose view lacks one rules its route out as a process without it would.
    func plan(for action: PageAction, textExtractionEnabled: Bool, hostWindow: NSWindow? = nil,
              features: SPIFeatures = .processWide) -> Plan {
        let isUsable = isUsable
        let context = InputRouteContext(textExtractionEnabled: textExtractionEnabled,
                                        isUsable: { isUsable($0) && features.isUsable($0) }, hostWindow: hostWindow)
        let candidates: [ActionRoute] = switch mode {
        case .automatic: drivers.map { $0.route }
        case .only(let route): [route]
        }
        var chosen: [any InputDriver] = []
        var ruledOut: [(route: ActionRoute, reason: String)] = []
        for route in candidates {
            guard let driver = drivers.first(where: { $0.route == route }) else {
                ruledOut.append((route, "this engine has no \(route.rawValue) input route"))
                continue
            }
            if let reason = driver.unavailability(for: action, in: context) { ruledOut.append((route, reason)) } else { chosen.append(driver) }
        }
        return Plan(drivers: chosen, ruledOut: ruledOut)
    }

    /// Runs `action` on `tab` by the first route that can do it (see the type's notes). `attempt` records the way, for a
    /// dialog that ends the call early (`WebKitEngine.perform`).
    func perform(_ action: PageAction, in tab: WebKitTab, sensitivity: ActionSensitivity,
                 redact: @escaping @Sendable (String) -> String, timeout: Duration,
                 attempt: InputAttempt) async throws(EngineError) -> ActionOutcome {
        let plan = plan(for: action, textExtractionEnabled: tab.isTextExtractionEnabled, hostWindow: tab.hostWindow,
                        features: SPIFeatures.of(tab.webView))
        guard !plan.drivers.isEmpty else { throw Self.noRoute(for: action, ruledOut: plan.ruledOut) }
        attempt.faults = faults
        let deadline = ContinuousClock.now + timeout
        var index = 0
        while true {
            let driver = plan.drivers[index]
            attempt.begin(driver.route)
            let remaining = index == 0 ? timeout : ContinuousClock.now.duration(to: deadline)
            let result = await attempt.run { () async throws(EngineError) -> ActionOutcome in
                try await driver.perform(action, in: tab, sensitivity: sensitivity, redact: redact, timeout: remaining)
            }
            switch result {
            case .success(let outcome):
                // A driver may name a finer label of its own route (the script route's editing command, ofs-vhe.11).
                let label = outcome.route.flatMap { $0.driverRoute == driver.route ? $0 : nil } ?? driver.route
                return outcome.delivered(by: label, after: attempt.failures)
            case .failure(let error):
                index += 1
                guard index < plan.drivers.count, sensitivity == .ordinary, !Task.isCancelled, ContinuousClock.now < deadline,
                      let reason = attempt.fallthroughReason(after: error, redact: redact) else { throw error }
                attempt.recordFailure(RouteFailure(route: driver.route, reason: reason))
            }
        }
    }

    /// The error for an action no route can take: every route's reason, nothing sent. When the NSEvent route was ruled out
    /// because a session window is revealed to the person, the gap says so (`sessionRevealed`, ofs-i77): the refusal ends
    /// when they close the window, which the hint tells the agent, where `noInputRoute` would say this Mac lacks it.
    static func noRoute(for action: PageAction, ruledOut: [(route: ActionRoute, reason: String)]) -> EngineError {
        let reasons = ruledOut.map { "\($0.route.rawValue): \($0.reason)" }.joined(separator: "; ")
        let revealed = ruledOut.contains { $0.route == .nsevent && InjectionScope.Refusal.isSessionRevealed($0.reason) }
        return .capabilityUnavailable("no input route can \(action.verb) here, so nothing was sent (\(reasons))",
                                      gap: revealed ? .sessionRevealed : .noInputRoute)
    }
}

// MARK: One action's attempt

/// One action's way through the router (ofs-vhe.10): the route running, the routes that failed before it, and what the
/// running route's driver has reported.
///
/// The router makes one per action and binds it as `current` while a driver runs, so a driver's code, however deep, reports
/// in place, with no parameter threaded through it: `willSend()` just before it hands input to the page (or to WebKit for
/// the page), and `routeCannot(_:_:)` where it finds that its route cannot do the action. Outside the router there is no
/// current attempt and both do nothing (the reader bridge's own actions in tests, the checks).
@MainActor
final class InputAttempt {
    @TaskLocal static var current: InputAttempt?

    /// The route running now; before the first runs, the one the router will try first. A dialog that ends the action
    /// early is reported with it.
    private(set) var route: ActionRoute?
    /// The routes that could not do the action, in the order they were tried.
    private(set) var failures: [RouteFailure] = []
    /// The running route has handed input to the page: from here on the action is never tried by another route.
    private(set) var hasSent = false
    /// What the running route's driver reported it cannot do, whether it had sent anything before, and the error it threw.
    private var cannot: (reason: RouteFailure.Reason, afterSending: Bool, error: EngineError)?
    /// What the action's role or text target resolved to before routing (ofs-vhe.12), so an outcome cut short by a dialog
    /// names it too. Nil for a ref, node or point target, and until the target is resolved.
    var resolved: ResolvedTarget?
    /// For a provider-resolved secret fill (ofs-57v.5, `SecretFillBinding`): the frame document the value was resolved for.
    /// Every route checks it just before it hands the value over (`checkSecretBinding()`), so nothing is typed once the page
    /// has moved on. Nil for every other action.
    var secretBinding: SecretFillBinding?
    /// The dev faults of the session's pin (ofs-57v.10, `InputFault`), set by the router; empty outside such a pin.
    var faults: Set<InputFault> = []
    /// The action is a fill of a one-time code (`SecretFillRequest.oneTimeCode`, set by `WebKitTab.perform`): text entry then
    /// also finds a split code whose boxes carry no maxlength (ofs-m0j).
    var oneTimeCode = false

    init(firstRoute: ActionRoute? = nil) {
        route = firstRoute
    }

    func begin(_ route: ActionRoute) {
        self.route = route
        hasSent = false
        cannot = nil
    }

    func recordFailure(_ failure: RouteFailure) {
        failures.append(failure)
    }

    /// Starts another pass of the actionability loop (ofs-vhe.13), which runs the whole router again: the routes that
    /// failed in an earlier pass are not this pass's.
    func startPass() {
        failures = []
    }

    /// Runs `body` with this attempt as `current`, its error as a value.
    func run(_ body: () async throws(EngineError) -> ActionOutcome) async -> Result<ActionOutcome, EngineError> {
        await Self.$current.withValue(self) { () async -> Result<ActionOutcome, EngineError> in
            do throws(EngineError) {
                return .success(try await body())
            } catch {
                return .failure(error)
            }
        }
    }

    /// Marks that the running route is about to hand input to the page. Returns whether it already had, for
    /// `routeCannot(_:_:afterSending:)` when the hand-over itself is refused.
    @discardableResult
    static func willSend() -> Bool {
        guard let attempt = current else { return false }
        defer { attempt.hasSent = true }
        return attempt.hasSent
    }

    /// Throws `SecretActionFailure.frameChanged` when the running action is a provider-resolved secret fill whose frame no
    /// longer holds the document the value was resolved for (ofs-57v.5). Called on every route just before input that can
    /// carry the value is handed to the page or to WebKit; does nothing for any other action.
    static func checkSecretBinding() throws(EngineError) {
        try current?.secretBinding?.check()
    }

    /// `error`, recorded as the running route being unable to do the action for `reason`. `afterSending` says whether
    /// anything reached the page before: by default whether the route had sent anything; for a request WebKit refused,
    /// what `willSend()` returned before it (the refused request itself reached nothing).
    static func routeCannot(_ reason: RouteFailure.Reason, _ error: EngineError, afterSending: Bool? = nil) -> EngineError {
        if let attempt = current { attempt.cannot = (reason, afterSending ?? attempt.hasSent, error) }
        return error
    }

    /// Why the router may try the next route after the running one threw `error`, or nil when `error` is the action's
    /// answer. A reported reason counts only when nothing had reached the page and `error` is still the very error
    /// reported with it, as the driver's layers passed it up through `redact` (`isReport`): anything thrown after or
    /// instead of it, even of the same kind, is an answer. A timeout counts only when the route had sent nothing.
    func fallthroughReason(after error: EngineError, redact: (String) -> String) -> RouteFailure.Reason? {
        if let cannot {
            guard !cannot.afterSending, Self.isReport(error, cannot.error, redact: redact) else { return nil }
            return cannot.reason
        }
        if case .timedOut = error, !hasSent { return .timedOutBeforeSending }
        return nil
    }

    /// Whether `thrown` is `reported` as it left the driver: unchanged, or with its text passed through the action's
    /// redactor by the layers it came up through. At most two do so: the input actor redacts its errors, and the reader
    /// bridge redacts an `actionFailed` or `scriptFailed` again on the way out of `perform`. An error that differs in
    /// anything else (case, gap, text) is another error, so it is the answer, even when a layer would add a third pass:
    /// that only ever keeps an action on its route.
    private static func isReport(_ thrown: EngineError, _ reported: EngineError, redact: (String) -> String) -> Bool {
        let once = reported.redacted(by: redact)
        return thrown == reported || thrown == once || thrown == once.redacted(by: redact)
    }
}

// MARK: Actions

extension SPIFeature {
    /// The features of WebKit's interaction SPI: the trusted route's input.
    static let interactionFeatures: Set<SPIFeature> = [.interactionClick, .interactionKeyPress, .interactionByNode]
}

extension PageAction {
    /// The interaction features the SPI path of this action needs (`InteractionRequest.feature` for each request it
    /// sends): a click or hover at a point or a ref (the point route clicks at a point) needs the click route, one at a
    /// node the by-node properties; paste-style text, select and scroll go by node; keys need the key route, plus the click
    /// route to focus a point first. A per-key fill needs the key route alone (ofs-vhe.11): Offstage's private world focuses
    /// the field. An automatic fill starts paste-style; that a one-time-code target needs the key route is known only once
    /// the page is judged, so its absence then is the action's answer (no input route), never a paste. A key press at a ref
    /// with no uid also clicks its point; that is only known once the ref is resolved, so a missing click route then fails
    /// the SPI route at run time (`RouteFailure.Reason.unavailable`).
    var interactionFeatures: [SPIFeature] {
        switch self {
        case .click(let target), .hover(let target):
            if case .node = target { return [.interactionByNode] }
            return [.interactionClick]
        case .fill(_, _, _, .perKey): return [.interactionKeyPress]
        case .fill, .select, .scroll: return [.interactionByNode]
        case .press(_, let target):
            if case .point? = target { return [.interactionKeyPress, .interactionClick] }
            return [.interactionKeyPress]
        }
    }

    /// True when the action's target is a ref from a read. A role or text target never reaches the router: `WebKitTab.perform`
    /// resolves it to a ref first (ofs-vhe.12).
    var targetsRef: Bool {
        if case .ref? = target { return true }
        return false
    }

    /// The action as a verb, for messages.
    var verb: String {
        switch self {
        case .click: "click"
        case .hover: "hover"
        case .fill: "fill"
        case .press: "press keys"
        case .select: "select"
        case .scroll: "scroll"
        }
    }
}
