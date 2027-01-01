/// A hidden tab the engine made live on its own because its page needs rendering a hidden tab never does (ofs-57v.15;
/// docs/architecture.md, "Going live on demand"). Pages stay hidden while driven; a page that waits on animation frames or
/// animation ends, found by a read, a wait, an action whose target is missing or the settle after an action, or a page on
/// a host listed as stalling while hidden, found as it loads, moves live in place: the same page, nothing reloaded, in the
/// session's window parked off every display at alpha 0, never shown, never key, the app never activated. The next reply
/// on the session says so (`PageNotice.wentLive`), and `status` lists the switch with its reason.
public struct LiveOnDemand: Sendable, Equatable {
    /// Why the tab went live.
    public enum Cause: Sendable, Equatable {
        /// The page was waiting on rendering: the counts a hidden tab's read found (`RenderingWait`).
        case renderingWait(RenderingWait)
        /// The page's host is on Offstage's own list of sites whose pages stall in a hidden tab. The host is the list's
        /// entry, Offstage's words, not page text.
        case stallingHost(String)
    }

    /// What found it.
    public enum Trigger: String, Sendable, Equatable {
        /// A read of the page: it was read again once live.
        case read
        /// A condition wait: it went on waiting once live.
        case wait
        /// An action whose role or text target was not in the page: the action was tried again once live.
        case action
        /// The settle after an action or a navigation: it settled again once live.
        case settle
        /// The page's load, on a listed host.
        case load
    }

    public var tab: TabID
    public var cause: Cause
    public var trigger: Trigger
    /// The switch to live, the rendering probe included.
    public var elapsedMilliseconds: Double

    public init(tab: TabID, cause: Cause, trigger: Trigger, elapsedMilliseconds: Double) {
        self.tab = tab
        self.cause = cause
        self.trigger = trigger
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}
