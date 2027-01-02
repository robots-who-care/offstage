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
/// - **Hosting.** Hidden while driven, live on demand. A settle that reaches its cap on a hidden tab whose page waits on
///   rendering (animation frames, animation ends) takes the tab live in place and settles again, in the engine (ofs-57v.15,
///   ofs-24d, `BrowserEngine.waitForSettle`); the line then times both waits, and the session's notices say the tab went
///   live. A settle that settled leaves the tab hidden. When the engine could not make it live, the rendering line follows
///   the settle line, with why (`RenderingWaitReply`).
/// - **The page's data requests** (ofs-78w). A settle that settled is followed by a network-quiet wait
///   (`BrowserEngine.waitForNetworkQuiet`, `dataRequests`): no request open by WebKit's count or by the page's own fetch and
///   XMLHttpRequest count for 500 ms, requests older than 4 s left out, capped at 5 s and never past the settle's own cap. A
///   page already quiet costs one read. The line says when it had to wait, and when its cap came first. It is skipped after
///   a settle that did not settle, and on a document known to poll (the request count set aside).
/// - **Timing.** The wait runs at least one quiet window and at most the cap plus one last DOM read
///   (`longestWait`), so a tool's call takes its action's own timeout plus up to `longestWait`. The network-quiet wait fits
///   inside the same cap.
public enum SettleAfterAction {
    /// What every action waits for: `SettleRequest.decided` (ofs-1t4.5).
    public static let request = SettleRequest.decided

    /// The network-quiet wait after a settle that settled (ofs-78w): `NetworkQuietRequest.standard`, its cap cut to what is
    /// left of the settle's.
    public static let dataRequestsWait = NetworkQuietRequest.standard

    /// The longest a settle can take: the cap, plus the 1 s the engine gives its last DOM read even at the cap
    /// (`SettleWait.minimumReadTime`, kept at 1 s with ofs-1t4.5).
    public static let longestWait: Duration = request.cap + .seconds(1)

    /// Waits on `tab` with `request`. A tab already gone reads as closed during the wait, and a dialog that blocks the
    /// call as one that paused the page, so the reply says what it knows; any other engine error is returned for the
    /// line, never thrown, because the action before it has already happened.
    public static func wait(in tab: TabID, using engine: any BrowserEngine) async -> Result<SettleOutcome, EngineError> {
        do {
            var outcome = try await engine.waitForSettle(in: tab, request)
            await waitForDataRequests(after: &outcome, in: tab, using: engine)
            return .success(outcome)
        } catch .unknownTab, .unknownSession {
            return .success(SettleOutcome(reason: .tabClosed, request: request))
        } catch .blockedByDialog(let dialog) {
            return .success(SettleOutcome(reason: .heldDialog(dialog), request: request))
        } catch {
            return .failure(error)
        }
    }

    /// After a settle that settled (and did not set the request count aside), waits for the page's data requests
    /// (ofs-78w), within what is left of the settle's cap, and keeps the outcome in `dataRequests`. A dialog or a closed tab
    /// during it ends the settle as it would have ended the settle itself; any other error leaves the settle as it was.
    static func waitForDataRequests(after outcome: inout SettleOutcome, in tab: TabID, using engine: any BrowserEngine) async {
        guard outcome.isSettled, outcome.polling != .setAside else { return }
        let left = outcome.request.cap - outcome.elapsed
        guard left > .zero else { return }
        var quiet = dataRequestsWait
        quiet.cap = min(quiet.cap, left)
        guard let found = try? await engine.waitForNetworkQuiet(in: tab, quiet) else { return }
        switch found.end {
        case .heldDialog(let dialog): outcome.reason = .heldDialog(dialog)
        case .tabClosed: outcome.reason = .tabClosed
        case .quiet, .cap: break
        }
        outcome.dataRequests = found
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
            let data = outcome.dataRequests
            // Until the page's data requests finished, when they did; the capped part says how long it went on.
            let settled = "settled in \(time(outcome.elapsed + (data?.isQuiet == true ? data?.elapsed ?? .zero : .zero)))"
            // The page's own fetch and XMLHttpRequest count stood in for WebKit's (ofs-78w).
            if withoutCount, !setAside, data?.observed.contains(.pageRequests) == true {
                return settled + ", on the page's load, DOM quiet and its own fetch and XHR calls: the request count is unavailable"
                    + dataRequestsPart(data)
            }
            let alone = setAside ? setAsideReason : withoutCount ? "the request count is unavailable" : nil
            return settled + (alone.map { ", on the page's load and DOM quiet alone: \($0)" } ?? "") + dataRequestsPart(data)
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

    /// What the network-quiet wait after the settle adds to the settled line (ofs-78w): nothing when the page was already
    /// quiet, how long its data requests took when the wait waited for them, and that they were still open when its cap came.
    static func dataRequestsPart(_ data: NetworkQuietOutcome?) -> String {
        guard let data, data.waited || !data.isQuiet else { return "" }
        if data.isQuiet {
            return ", including \(time(data.elapsed)) for the page's data requests to finish" + (leftOutPart(data).map { "; \($0)" } ?? "")
        }
        if data.polling == .found {
            return ", but the page kept sending requests for \(time(data.elapsed)) more (it polls), so later actions on this page "
                + "settle without the request count"
        }
        return ", but " + dataRequestsStillOpen(data, after: "\(time(data.request.cap)) more")
            + ". The action itself went through; read the page, or wait with loaded for its data."
    }

    /// `the page was still loading` or `the page's data requests were still open after 5 s more (1 fetch, 1 xhr)`: Offstage's
    /// words for a network-quiet wait that reached its cap, with counts and WebKit's request kinds only.
    static func dataRequestsStillOpen(_ data: NetworkQuietOutcome, after: String) -> String {
        if data.openRequests.isEmpty {
            return data.isLoading ? "the page was still loading after \(after)" : "the page kept sending data requests for \(after)"
        }
        return "the page's data requests were still open after \(after) (\(kinds(data.openRequests)))"
    }

    /// `1 fetch open longer than 4 s was not waited for`, or `3 requests (2 fetch, 1 xhr) open longer ... were ...`: the
    /// requests a quiet network-quiet wait left out as long (a long poll, a streaming response or a slow request); nil when
    /// there were none.
    static func leftOutPart(_ data: NetworkQuietOutcome) -> String? {
        guard !data.leftOut.isEmpty else { return nil }
        let count = data.leftOut.reduce(0) { $0 + $1.count }
        let what = data.leftOut.count == 1 ? kinds(data.leftOut) : "\(count) requests (\(kinds(data.leftOut)))"
        return "\(what) open longer than \(time(data.request.longRequestLimit)) \(count == 1 ? "was" : "were") not waited for"
    }

    /// `2 fetch, 1 xhr`.
    static func kinds(_ list: [NetworkQuietOutcome.OpenKind]) -> String {
        list.map { "\($0.count) \($0.kind)" }.joined(separator: ", ")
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
    /// line when the settle reached its cap on a hidden page that waits on rendering and stayed hidden (ofs-57v.15). It
    /// never makes the reply an error: the action went through, settled or not.
    public func withSettle(_ result: Result<SettleOutcome, EngineError>) -> ToolReply {
        var reply = self
        reply.details.append(SettleAfterAction.line(for: result))
        if case .success(let outcome) = result, let rendering = outcome.renderingWait {
            reply.details.append(RenderingWaitReply.line(for: rendering))
        }
        return reply
    }
}
