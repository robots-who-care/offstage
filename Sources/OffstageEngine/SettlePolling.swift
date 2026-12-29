import Foundation

// The polling memory (ofs-5uz.29; docs/decisions.md, 2026-12-28, "Settle on polling pages", which amends the settle
// entry of ofs-1t4.5). When a tab's settle reaches the cap only because the page kept making short requests, the tab
// remembers that its document polls, and later settles there run on navigation and DOM quiet, with the request count set
// aside. The memory ends with the document. docs/architecture.md, "Settle signals", has the design.

/// The polling memory's part in one settle wait (`SettleOutcome.polling`).
public enum SettlePolling: String, Sendable, Equatable {
    /// This wait reached the cap only because the page kept making short requests (`pagePolls`). The tab now remembers
    /// that its document polls, so later waits there set the request count aside.
    case found
    /// The tab's document was known to poll, so this wait ran on navigation and DOM quiet, with the network signal set
    /// aside. It was still capped.
    case setAside

    /// At least this many counted requests must have finished during the capped wait, on the page's current document, so a
    /// page that sent two or three requests once is not taken for one that polls. Coordinator's default with ofs-5uz.29
    /// (the bead's "several requests completed during the wait"): a page polling every 200 ms finishes about 50 in 10 s.
    public static let minimumFinishedRequests = 3

    /// A counted request that lasted this long or longer during the capped wait, or was open that long at its end, is a slow
    /// request, not a poll: the page's data may still be loading, so the full rule stays. Coordinator's default with
    /// ofs-5uz.29. It also keeps long polls out: a long poll is one long request at a time, which the settle decision leaves
    /// to the full rule until the v1 history says otherwise (docs/decisions.md, "Settle", "Kept as provisional").
    public static let longestPoll: Duration = .seconds(2)

    /// Whether `outcome` shows a page that polls: the wait reached the cap with the network signal the only one unmet
    /// (navigation and DOM quiet both requested, observed and met), at least `minimumFinishedRequests` counted requests
    /// finished during it on the current document, and none of those, nor any counted request open at its end, lasted
    /// `longestPoll` or more. A wait without the request count (skipped, or already set aside) shows nothing.
    public static func pagePolls(_ outcome: SettleOutcome) -> Bool {
        guard outcome.reason == .cap, outcome.polling == nil, outcome.unmet == [.network],
              outcome.met.isSuperset(of: [.navigation, .dom]), let churn = outcome.requestChurn else { return false }
        return churn.finished >= minimumFinishedRequests && churn.longest < longestPoll
    }
}

/// How a settle wait saw requests come and go on the page's current document: what tells a page that polls (many short
/// requests, one after another) from one whose data is slow (one or two long requests). Counted requests only: event
/// streams never count.
public struct RequestChurn: Sendable, Equatable {
    /// Counted requests whose end WebKit reported during the wait, after the current document began. Requests the
    /// engine ended itself (at a commit or a process end) are not among them.
    public var finished: Int
    /// The longest any of those lasted, or any counted request open at the wait's end had been open. Zero when there were
    /// none.
    public var longest: Duration

    public init(finished: Int, longest: Duration) {
        self.finished = finished
        self.longest = longest
    }
}
