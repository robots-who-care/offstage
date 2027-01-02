import Foundation
import MCP
import OffstageEngine

/// The `wait` tool (ofs-vhe.20): waits for a condition on the page, or for a fixed
/// time. It replaces browser_wait_for.
///
/// - **Conditions.** `loaded` (ofs-78w: the page's data requests have finished, `BrowserEngine.waitForNetworkQuiet`, the
///   wait the read tool runs before it reads, with the wait's timeout as its cap), `text` (a case-insensitive substring of
///   the visible text, white space collapsed, in the main frame and the frames the reader reaches), `textGone` (no such
///   frame holds it) and `urlMatches` (the main frame's address: `/regex/`, a glob with `*` over the whole address, or a
///   substring; `URLPattern`). Given together they must all hold at the same moment: with `loaded`, the requests are waited
///   for, then the other parts, then the requests are checked again, until both hold at once or the timeout. At least one,
///   or `timeMs` alone, which the description puts last, after `loaded` and `text`.
/// - **Timeouts.** `timeoutMs` defaults to 10 s and is capped at 60 s; `timeMs` too is capped at 60 s. A capped value is
///   not refused (as navigate's timeout): the reply says it was capped.
/// - **The engine watches** (`BrowserEngine.waitForCondition`): a MutationObserver in Offstage's private world, re-armed on
///   each new document, for the text; KVO on the address, `pushState` included; no page-world script. A dialog that pauses
///   the page or a closed tab ends the wait early, not met. An MCP cancellation cancels the call's task, which ends the
///   engine's wait and releases its observers.
/// - **Not an action.** No input, no `input:` line, no `pageChanged`, no settle.
/// - **Replies.** Met: `condition met after N s: <what held>`. Not met: an error whose first line is
///   `condition not met after N s: <what stayed unmet>`, then what did hold, and on a hidden tab whose page waits on
///   rendering a hidden tab never does, the rendering line (`RenderingWaitReply`, ofs-od0) in place of the advice to wait
///   longer. With going live on demand (ofs-57v.15) such a wait takes the tab live in place and goes on waiting, so the
///   line comes only when the switch could not be made, with why. A fixed time: `waited N s`. The address and title go in the untrusted block; the text and pattern the agent
///   gave are never repeated (the agent has them).
/// - **Status.** A fixed-time wait is counted under `wait_fixed` instead of `wait` (`ToolCallCount`), so the session's
///   `tool_calls_total` still counts each call once and the dogfood harness can read fixed waits apart.
public struct WaitTool: ToolRunning {
    public static let defaultTimeout: Duration = .seconds(10)
    /// The longest `timeoutMs` and `timeMs` can ask for; bigger values are capped, not refused.
    public static let maximumTimeout: Duration = .seconds(60)
    public static let maximumFixedTime: Duration = .seconds(60)
    /// The arguments the schema has.
    static let argumentNames: Set<String> = ["text", "textGone", "urlMatches", "loaded", "timeMs", "timeoutMs", "tab"]

    /// What the call asks for.
    struct Request: Equatable {
        enum Kind: Equatable {
            case condition(PageCondition, timeout: Duration)
            case fixed(Duration)
        }

        var kind: Kind
        /// Offstage's line when a time was capped.
        var capped: String?
        /// `loaded: true` (ofs-78w): the page's data requests must have finished too; with no other part, the condition is
        /// empty and `loaded` is the whole of it.
        var loaded = false
    }

    private let engine: any BrowserEngine
    private let tabs: any TabResolving

    public init(engine: any BrowserEngine, tabs: any TabResolving) {
        self.engine = engine
        self.tabs = tabs
    }

    public func run(_ call: ToolCall) async throws -> ToolReply {
        // Checked before the tab is resolved: a bad request takes no page notices.
        let request = try Self.parse(call.arguments)
        let tab = try await tabs.resolveTab(for: call.caller, requested: ToolArguments(call.arguments).string("tab"))
        var reply: ToolReply
        do {
            switch request.kind {
            case .condition(let condition, let timeout) where request.loaded:
                reply = try await waitLoaded(condition, in: tab.tab, timeout: timeout)
            case .condition(let condition, let timeout):
                let outcome = try await engine.waitForCondition(condition, in: tab.tab, timeout: timeout)
                reply = Self.conditionReply(outcome, condition: condition)
            case .fixed(let time):
                let outcome = try await engine.waitForCondition(PageCondition(), in: tab.tab, timeout: time)
                reply = Self.fixedReply(outcome, time: time)
            }
        } catch {
            reply = .failure(EngineToolCall.message(for: error))
        }
        if let capped = request.capped { reply.details.append(capped) }
        return await reply.withPageNotices(from: engine, for: tab)
    }

    // MARK: Arguments

    static func parse(_ values: [String: Value]) throws(EngineError) -> Request {
        if let unknown = values.keys.filter({ !argumentNames.contains($0) }).sorted().first {
            throw .invalidRequest("wait takes text, textGone, urlMatches, loaded, timeMs, timeoutMs and tab, not \(unknown)")
        }
        let arguments = ToolArguments(values)
        let text = try arguments.string("text")
        let textGone = try arguments.string("textGone")
        let urlMatches = try arguments.string("urlMatches")
        let loaded = try arguments.bool("loaded") == true
        let timeMs = try arguments.milliseconds("timeMs")
        let timeoutMs = try arguments.milliseconds("timeoutMs")
        for (name, value) in [("text", text), ("textGone", textGone)] where value != nil {
            guard !PageCondition.normalized(value ?? "").isEmpty else { throw .invalidRequest("\(name) must hold more than white space") }
        }
        let url = try urlMatches.map { (pattern: String) throws(EngineError) -> URLPattern in try URLPattern.parse(pattern) }
        let hasCondition = text != nil || textGone != nil || url != nil || loaded
        if let timeMs {
            if hasCondition {
                throw .invalidRequest("timeMs waits a fixed time and takes no condition: give loaded, text, textGone or urlMatches "
                    + "(with timeoutMs to change how long), or timeMs alone")
            }
            if timeoutMs != nil { throw .invalidRequest("timeMs waits a fixed time, so it takes no timeoutMs: timeMs is how long it waits") }
            let (time, capped) = cap(timeMs, at: maximumFixedTime, name: "timeMs")
            return Request(kind: .fixed(time), capped: capped)
        }
        guard hasCondition else {
            throw .invalidRequest("give a condition to wait for: loaded, text, textGone or urlMatches, alone or together, "
                + "or timeMs alone for a fixed time (a condition is better: it ends as soon as the page is ready)")
        }
        if let text, let textGone, PageCondition.normalized(text) == PageCondition.normalized(textGone) {
            throw .invalidRequest("text and textGone name the same text, so the two can never hold at once")
        }
        var timeout = defaultTimeout
        var capped: String?
        if let timeoutMs { (timeout, capped) = cap(timeoutMs, at: maximumTimeout, name: "timeoutMs") }
        return Request(kind: .condition(PageCondition(text: text, textGone: textGone, url: url), timeout: timeout), capped: capped,
                       loaded: loaded)
    }

    private static func cap(_ milliseconds: Int, at maximum: Duration, name: String) -> (Duration, String?) {
        let asked = Duration.milliseconds(milliseconds)
        guard asked > maximum else { return (asked, nil) }
        return (maximum, "\(name) capped at \(seconds(maximum)) (asked for \(seconds(asked)))")
    }

    // MARK: Loaded (ofs-78w)

    /// `loaded`, alone or with other parts: the page's data requests finished (a network-quiet wait capped at what is left
    /// of the timeout), then the other parts (a condition wait), then the requests checked again at once; round again while
    /// time is left, until both hold at the same moment.
    private func waitLoaded(_ condition: PageCondition, in tab: TabID, timeout: Duration) async throws(EngineError) -> ToolReply {
        let started = ContinuousClock.now
        let deadline = started + timeout
        func left() -> Duration { max(.zero, ContinuousClock.now.duration(to: deadline)) }
        while true {
            var request = NetworkQuietRequest.standard
            request.cap = left()
            let quiet = try await engine.waitForNetworkQuiet(in: tab, request)
            let elapsed = started.duration(to: .now)
            if Task.isCancelled { return .failure("wait canceled after \(Self.seconds(elapsed))") }
            guard quiet.isQuiet else { return Self.loadedUnmetReply(quiet, after: elapsed) }
            if condition.isEmpty { return ToolReply(outcome: "condition met after \(Self.seconds(elapsed)): " + Self.loadedPart(quiet)) }
            let parts = try await engine.waitForCondition(condition, in: tab, timeout: left())
            guard parts.end == .met else {
                var rest = parts
                rest.elapsed = started.duration(to: .now)
                return Self.conditionReply(rest, condition: condition)
            }
            // Both at the same moment: the requests must still be quiet now.
            var check = NetworkQuietRequest.standard
            check.cap = .zero
            let again = try await engine.waitForNetworkQuiet(in: tab, check)
            var met = parts
            met.elapsed = started.duration(to: .now)
            if again.isQuiet {
                var reply = Self.conditionReply(met, condition: condition)
                reply.outcome = "condition met after \(Self.seconds(met.elapsed)): "
                    + Self.listing([Self.loadedPart(again)] + Self.heldParts(met, condition))
                return reply
            }
            if left() == .zero {
                var reply = Self.loadedUnmetReply(again, after: met.elapsed)
                reply.details.insert("held at the end: " + Self.listing(Self.heldParts(met, condition)), at: 0)
                reply.page = Self.page(of: met)
                return reply
            }
        }
    }

    /// The `loaded` part as held (ofs-78w), in a met reply.
    static func loadedPart(_ quiet: NetworkQuietOutcome) -> String {
        if quiet.polling == .setAside { return "the page has loaded (its requests were not waited for: this page polls)" }
        if quiet.observed.isEmpty { return "the page has loaded (Offstage cannot see its requests)" }
        guard !quiet.leftOut.isEmpty else { return "the page has finished loading its data" }
        return "the page has finished loading its data, except " + SettleAfterAction.kinds(quiet.leftOut)
            + " open longer than \(seconds(quiet.request.longRequestLimit)) (a long poll, or a slow request: wait for text you expect)"
    }

    /// The reply when the network-quiet wait for `loaded` did not end quiet: its cap (the timeout), a dialog or a closed tab.
    static func loadedUnmetReply(_ quiet: NetworkQuietOutcome, after elapsed: Duration) -> ToolReply {
        let after = seconds(elapsed)
        switch quiet.end {
        case .heldDialog(let dialog):
            return .failure("condition not met after \(after): \(dialogPart(dialog))")
        case .tabClosed:
            return .failure("condition not met after \(after): the tab closed during the wait")
        case .quiet, .cap:
            let part: String
            if quiet.polling == .found {
                part = "the page kept sending requests (it polls), so a wait for loaded on this page no longer waits for them"
            } else if quiet.openRequests.isEmpty {
                part = quiet.isLoading ? "the page was still loading" : "the page kept sending data requests"
            } else {
                part = "the page's data requests were still open (\(SettleAfterAction.kinds(quiet.openRequests)))"
            }
            var reply = ToolReply.failure("condition not met after \(after): " + part)
            reply.details.append(quiet.polling == .found ? "Wait for loaded again, or for text you expect."
                                 : "Read the page to see what it shows, or wait again with a longer timeoutMs.")
            return reply
        }
    }

    // MARK: Replies

    /// The reply for a condition wait.
    static func conditionReply(_ outcome: ConditionOutcome, condition: PageCondition) -> ToolReply {
        let after = seconds(outcome.elapsed)
        var reply: ToolReply
        switch outcome.end {
        case .met:
            reply = ToolReply(outcome: "condition met after \(after): " + listing(heldParts(outcome, condition)))
        case .timedOut:
            var unmet = unmetParts(outcome, condition)
            if unmet.isEmpty { unmet = ["the parts never held at the same moment"] }
            reply = .failure("condition not met after \(after): " + unmet.joined(separator: "; "))
            let held = heldParts(outcome, condition)
            if !held.isEmpty { reply.details.append("held at the end: " + listing(held)) }
            if let rendering = outcome.renderingWait {
                // A longer wait cannot help: the page waits on rendering the hidden tab will not do (ofs-od0).
                reply.details.append(RenderingWaitReply.line(for: rendering))
                reply.details.append("Read the page to see what it shows.")
            } else {
                reply.details.append("Read the page to see what it shows, or wait again with a longer timeoutMs.")
            }
        case .tabClosed:
            reply = .failure("condition not met after \(after): the tab closed during the wait")
        case .heldDialog(let dialog):
            reply = .failure("condition not met after \(after): \(dialogPart(dialog))")
        case .canceled:
            reply = .failure("wait canceled after \(after)")
        }
        if condition.readsText, let coverage = coverageLine(outcome) { reply.details.append(coverage) }
        reply.page = page(of: outcome)
        return reply
    }

    /// The reply for a fixed-time wait: `waited N s`, or how far it got when a dialog or a closed tab ended it.
    static func fixedReply(_ outcome: ConditionOutcome, time: Duration) -> ToolReply {
        let waited = seconds(outcome.elapsed)
        var reply: ToolReply
        switch outcome.end {
        case .timedOut, .met:
            reply = ToolReply(outcome: "waited \(waited)")
        case .tabClosed:
            reply = .failure("waited \(waited) of \(seconds(time)): the tab closed during the wait")
        case .heldDialog(let dialog):
            reply = .failure("waited \(waited) of \(seconds(time)): \(dialogPart(dialog))")
        case .canceled:
            reply = .failure("wait canceled after \(waited)")
        }
        reply.page = page(of: outcome)
        return reply
    }

    /// As the settle line names it: the dialog's own notice comes below, with how to answer it.
    static func dialogPart(_ dialog: PageDialog) -> String {
        "dialog \(dialog.id) paused the page during the wait (see its line below)"
    }

    static func heldParts(_ outcome: ConditionOutcome, _ condition: PageCondition) -> [String] {
        var parts: [String] = []
        if condition.text != nil, outcome.textFound == true { parts.append("the text is on the page") }
        if condition.textGone != nil, outcome.textGoneAbsent == true { parts.append("the textGone text is not on the page") }
        if condition.url != nil, outcome.urlMatched == true { parts.append("the URL matches urlMatches") }
        return parts
    }

    private static func unmetParts(_ outcome: ConditionOutcome, _ condition: PageCondition) -> [String] {
        var parts: [String] = []
        if condition.readsText, outcome.textFound == nil, outcome.textGoneAbsent == nil {
            parts.append("the page's text could not be read (\(outcome.textReadFailure ?? "no reading arrived"))")
        } else {
            if condition.text != nil, outcome.textFound == false { parts.append("the text is not on the page") }
            if condition.textGone != nil, outcome.textGoneAbsent == false { parts.append("the textGone text is still on the page") }
        }
        if condition.url != nil, outcome.urlMatched != true { parts.append("the URL does not match urlMatches") }
        return parts
    }

    /// Which frames the text was read in, when the page has frames.
    static func coverageLine(_ outcome: ConditionOutcome) -> String? {
        guard outcome.framesRead > 1 || outcome.framesOmitted > 0 else { return nil }
        let subframes = max(0, outcome.framesRead - 1)
        var line = "text read in the main frame and \(subframes) frame\(subframes == 1 ? "" : "s")"
        if outcome.framesOmitted > 0 {
            line += "; \(outcome.framesOmitted) frame\(outcome.framesOmitted == 1 ? "" : "s") not reached (past 16 frames or 3 levels down, or not answering)"
        }
        return line
    }

    static func page(of outcome: ConditionOutcome) -> PageContent? {
        guard outcome.url != nil || outcome.title?.isEmpty == false else { return nil }
        return PageContent(url: outcome.url, title: outcome.title?.isEmpty == false ? outcome.title : nil)
    }

    /// `a`, `a and b`, `a, b and c`.
    static func listing(_ items: [String]) -> String {
        guard items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
    }

    /// Seconds as the wait's replies give them: `0.5 s`, `1.6 s`, `10 s`, to a tenth; `40 ms` under a tenth of a second.
    static func seconds(_ duration: Duration) -> String {
        let parts = duration.components
        let milliseconds = max(0, Int((Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15).rounded()))
        if milliseconds < 100 { return "\(milliseconds) ms" }
        let tenths = (milliseconds + 50) / 100
        return tenths % 10 == 0 ? "\(tenths / 10) s" : "\(tenths / 10).\(tenths % 10) s"
    }
}

/// The key a call is counted under in the session's status (`tool_calls`): the tool's name, except a fixed-time wait
/// (`timeMs` and no condition, `loaded` included), which is `wait_fixed` instead of `wait` (ofs-vhe.20). Instead, not
/// besides, so `tool_calls_total` stays one per call; the dogfood harness reads `tool_calls["wait_fixed"]` as its fixed-wait
/// count.
public enum ToolCallCount {
    public static let fixedWaitKey = "wait_fixed"

    public static func key(for call: ToolCall) -> String {
        guard call.tool == .wait else { return call.tool.rawValue }
        let given = { (name: String) -> Bool in call.arguments[name].map { $0 != .null } ?? false }
        let isFixed = given("timeMs") && !given("text") && !given("textGone") && !given("urlMatches") && call.arguments["loaded"] != .bool(true)
        return isFixed ? fixedWaitKey : call.tool.rawValue
    }
}
