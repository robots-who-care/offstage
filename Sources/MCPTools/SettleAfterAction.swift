import OffstageEngine

/// Settle after an action (ofs-vhe.15; docs/architecture.md, "Settle after action"): the one step every action tool runs
/// after its action, so a read right after the reply sees what the action led to with no wait call. It holds the one
/// request the tools send (`request`) and the one way its outcome reads in a reply (`line(for:)`, `ToolReply.withSettle`).
///
/// - **The request** is the measured one (ofs-1t4.5): the main frame done loading, no
///   counted request in flight and the DOM quiet, all together for 500 ms, capped at 10 s. When the engine cannot count
///   requests (the resource-load observer is missing or disabled) it skips the network signal and names why in
///   `SettleOutcome.skipped`, and the wait runs on the page's load and DOM quiet: the decided fallback, said on the line.
/// - **Polling pages** (ofs-5uz.29). A wait that reaches the cap
///   only because the page kept making short requests makes the engine remember that the tab's document polls; its line
///   says so. Later waits on that document set the request count aside and run on the page's load and DOM quiet, and
///   their lines say why. The request stays the same; the engine holds the memory and ends it with the document.
/// - **The reply stays the action's.** A page that had not settled at the cap is not an error: the action itself went
///   through, and the line says which signals stayed unmet and why. A tab that closed, or a dialog that paused the page,
///   ends the wait at once (`waitForSettle` returns on both), and the line says so; the dialog's own notice, with how to
///   answer it, comes from the page notices.
/// - **No page text.** The line is built from times, counts, signal names and WebKit's request kinds (`document`, `xhr`,
///   `fetch`, ...), never a URL or anything the page wrote, so it needs nothing in the untrusted block.
/// - **Hosting.** Hidden while driven, live on demand. A settle on a hidden tab whose page waits on rendering (animation
///   frames, animation ends) takes the tab live in place and settles again, in the engine (ofs-57v.15,
///   `BrowserEngine.waitForSettle`); the line then times both waits, and the session's notices say the tab went live. When
///   the engine could not make it live, the rendering line follows the settle line, with why (`RenderingWaitReply`).
/// - **Timing.** The wait runs at least one quiet window and at most the cap plus one last DOM read
///   (`longestWait`), so a tool's call takes its action's own timeout plus up to `longestWait`.
public enum SettleAfterAction {
    /// What every action waits for: `SettleRequest.decided` (ofs-1t4.5).
    public static let request = SettleRequest.decided

    /// The longest a settle can take: the cap, plus the 1 s the engine gives its last DOM read even at the cap
    /// (`SettleWait.minimumReadTime`, kept at 1 s with ofs-1t4.5).
    public static let longestWait: Duration = request.cap + .seconds(1)

    /// Waits on `tab` with `request`. A tab already gone reads as closed during the wait, and a dialog that blocks the
    /// call as one that paused the page, so the reply says what it knows; any other engine error is returned for the
    /// line, never thrown, because the action before it has already happened.
    public static func wait(in tab: TabID, using engine: any BrowserEngine) async -> Result<SettleOutcome, EngineError> {
        do {
            return .success(try await engine.waitForSettle(in: tab, request))
        } catch .unknownTab, .unknownSession {
            return .success(SettleOutcome(reason: .tabClosed, request: request))
        } catch .blockedByDialog(let dialog) {
            return .success(SettleOutcome(reason: .heldDialog(dialog), request: request))
        } catch {
            return .failure(error)
        }
    }

    // MARK: The reply's line

    /// Offstage's line about the settle, for the reply's details.
    public static func line(for result: Result<SettleOutcome, EngineError>) -> String {
        switch result {
        case .success(let outcome): line(for: outcome)
        case .failure(let error): "not settled: Offstage could not wait for the page (\(error.description))"
        }
    }

    /// Why a wait on a document known to poll ran without the request count (ofs-5uz.29).
    static let setAsideReason = "the request count was set aside because this page polls"

    /// The network reason of the capped wait that showed the page polls: what happened, and what changes from here.
    static let pollingFoundReason = "the page kept sending requests (it polls), so later actions on this page settle without the request count"

    static func line(for outcome: SettleOutcome) -> String {
        let withoutCount = outcome.request.signals.contains(.network) && outcome.skipped[.network] != nil
        let setAside = outcome.polling == .setAside
        switch outcome.reason {
        case nil:
            let alone = setAside ? setAsideReason : withoutCount ? "the request count is unavailable" : nil
            return "settled in \(time(outcome.elapsed))" + (alone.map { ", on the page's load and DOM quiet alone: \($0)" } ?? "")
        case .cap?:
            var parts: [String] = []
            let unmet = outcome.unmet
            if unmet.contains(.navigation) { parts.append("the page was still loading") }
            if unmet.contains(.network) { parts.append(outcome.polling == .found ? pollingFoundReason : networkPart(outcome)) }
            if unmet.contains(.dom) { parts.append(domPart(outcome)) }
            if withoutCount { parts.append("the request count is unavailable") }
            if setAside { parts.append(setAsideReason) }
            if parts.isEmpty { parts.append("no signal was met in time") }
            return "not settled after \(time(outcome.request.cap)): \(parts.joined(separator: "; ")). "
                + "The action itself went through; read the page, or wait for what you expect."
        case .tabClosed?:
            return "not settled: the tab closed during the wait"
        case .heldDialog(let dialog)?:
            return "not settled: dialog \(dialog.id) paused the page during the wait (see its line below)"
        case .noSignals?:
            return "not settled: Offstage cannot observe this page, so it did not wait"
        }
    }

    /// Why the network signal stayed unmet: the requests still open, by kind, or a page that kept sending them.
    private static func networkPart(_ outcome: SettleOutcome) -> String {
        let open = outcome.openRequests.filter { $0.excludedAs == nil && !$0.isLong }
        let count = max(outcome.inFlight ?? 0, open.count)
        guard count > 0 else { return "the page kept sending requests (none was open at the end)" }
        // The committed document's own load, kept open across its commit: the page itself still arriving.
        let ownDocument = open.firstIndex { $0.kind == "document" && $0.keptAcrossCommit }
        var kinds: [String] = ownDocument == nil ? [] : ["the page's own document"]
        var tally: [(kind: String, count: Int)] = []
        for (index, request) in open.enumerated() where index != ownDocument {
            if let entry = tally.firstIndex(where: { $0.kind == request.kind }) { tally[entry].count += 1 } else { tally.append((request.kind, 1)) }
        }
        kinds += tally.map { "\($0.count) \($0.kind)" }
        if count > open.count { kinds.append("\(count - open.count) more not listed") }
        let early = open.enumerated().filter { $0.offset != ownDocument && $0.element.keptAcrossCommit }.count
        let since = early > 0 ? "; \(early) open since before the current page arrived" : ""
        return "\(count) request\(count == 1 ? " was" : "s were") still open (\(kinds.joined(separator: ", "))\(since))"
    }

    /// Why the DOM signal stayed unmet: a page whose content could not be read, or one that kept changing it.
    private static func domPart(_ outcome: SettleOutcome) -> String {
        switch outcome.lastDOMReadFailure {
        case .timedOut?: "the page did not answer content reads in time (busy in a long script, or suspended)"
        case .failed?: "the page's content could not be read (it may have been navigating)"
        case nil: "the page's content kept changing"
        }
    }

    /// "640 ms" under a second, "1.2 s" or "10 s" from there.
    static func time(_ duration: Duration) -> String {
        let parts = duration.components
        let milliseconds = max(0, Int((Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15).rounded()))
        if milliseconds < 1_000 { return "\(milliseconds) ms" }
        let tenths = (milliseconds + 50) / 100
        return tenths % 10 == 0 ? "\(tenths / 10) s" : "\(tenths / 10).\(tenths % 10) s"
    }
}

extension ToolReply {
    /// The reply with the settle line (`SettleAfterAction.line(for:)`) last among its details, followed by the rendering
    /// line when the settle ended on a hidden page that waits on rendering and stayed hidden (ofs-57v.15). It never makes
    /// the reply an error: the action went through, settled or not.
    public func withSettle(_ result: Result<SettleOutcome, EngineError>) -> ToolReply {
        var reply = self
        reply.details.append(SettleAfterAction.line(for: result))
        if case .success(let outcome) = result, let rendering = outcome.renderingWait {
            reply.details.append(RenderingWaitReply.line(for: rendering))
        }
        return reply
    }
}
