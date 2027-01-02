/// A hidden tab the engine made live on its own because its page needs rendering a hidden tab never does (ofs-57v.15,
/// ofs-24d; docs/architecture.md, "Going live on demand"). Pages stay hidden while driven, and a page that waits on
/// animation frames or animation ends goes live only when something is missing or at stake: an action whose target is not
/// in the page or not ready, a condition wait still unmet, a settle that reached its cap, a screenshot, or an action that fills a secret.
/// A plain read, and a settle that settled, leave it hidden; the read says the page waits on rendering. A page on a host
/// listed as stalling while hidden goes live as it loads. The tab moves live in place: the same page, nothing reloaded, in
/// the session's window parked off every display at alpha 0, never shown, never key, the app never activated. So does a tab
/// the agent presses Home, End, PageUp or PageDown on, which a hidden tab's key route cannot send (ofs-cmq). The next
/// reply on the session says so (`PageNotice.wentLive`), and `status` lists the switch with its reason.
public struct LiveOnDemand: Sendable, Equatable {
    /// Why the tab went live.
    public enum Cause: Sendable, Equatable {
        /// The page was waiting on rendering: the counts a hidden tab's read found (`RenderingWait`).
        case renderingWait(RenderingWait)
        /// The page's host is on Offstage's own list of sites whose pages stall in a hidden tab. The host is the list's
        /// entry, Offstage's words, not page text.
        case stallingHost(String)
        /// The agent pressed a key hidden pages cannot receive (ofs-cmq): Home, End, PageUp or PageDown, alone or with
        /// modifiers (`KeyPress.liveOnDemandKey`), which WebKit's key press, a hidden tab's only key route, has no spelling
        /// for. The press as Offstage spells it (`KeyPress.keys`, such as `Home` or `Shift+End`), never page text.
        case key(String)
    }

    /// What found it.
    public enum Trigger: String, Sendable, Equatable {
        /// A condition wait still unmet: it went on waiting once live.
        case wait
        /// An ordinary action whose role or text target was not in the page, or was there but not ready in a way a frame can
        /// change (ofs-24d): the action was tried again once live.
        case action
        /// The settle after an action or a navigation reached its cap: it settled again once live.
        case settle
        /// The page's load, on a listed host.
        case load
        /// A press of a key hidden pages cannot receive (ofs-cmq): the key was pressed once live, by NSEvent.
        case press
        /// An action that fills a secret (sign_in, fill_totp, a fill of a secret field), before it acted: a sign-in or
        /// code page whose fields take input only with animation frames running gets them live (ofs-24d). sign_in and
        /// fill_totp go live at their form search, so the call may still end with nothing filled (a choice of logins, a
        /// refused origin, no form).
        case credential
        /// A screenshot, before the capture: the image shows the page as it renders, not held at its animations' start.
        case screenshot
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
