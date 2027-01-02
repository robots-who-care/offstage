/// Keys hidden pages cannot receive, pressed by going live on demand (ofs-cmq; docs/architecture.md, "Going live on
/// demand" and "The press tool").
///
/// WebKit's key press, the only key route of a tab hosted hidden, has no spelling for Home, End, PageUp or PageDown: it
/// types their letters (measured, `KeyPress.keyPressSpellings`). Only the NSEvent route presses them, and it needs the tab
/// hosted live. So a press of one of them on a hidden tab makes the tab live in place first (the same page, nothing loaded
/// again, its window parked off every display at alpha 0, never key, the app never activated), as a page that waits on
/// animation frames does, then sends the key by NSEvent. The tab's later life is that of every tab live on demand: it
/// stays live while its pages are on that host and goes back to hidden in place when it loads a page on another.
///
/// A chord of any other key never takes a tab live: it is refused on a hidden tab, as before.
extension KeyPress {
    /// The key hidden pages cannot receive that this press sends: Home, End, PageUp or PageDown (`liveOnlyKeys`), alone or
    /// with modifiers (`Shift+End` gives End). Nil for every other key, a chord of another key included.
    public var liveOnDemandKey: String? {
        switch self {
        case .named(let name): Self.liveOnlyKeys.contains(name) ? name : nil
        case .chord(let chord): Self.liveOnlyKeys.contains(chord.key) ? chord.key : nil
        case .character: nil
        }
    }
}

/// An engine that makes a hidden tab live in place for a key its hidden route cannot send (ofs-cmq).
public protocol LiveKeyHostingControl: BrowserEngine {
    /// Gets `tab` ready to take `key`, a press with a `liveOnDemandKey`: a hidden tab goes live in place, with the switch
    /// kept for `status` and told on the session's next reply (`PageNotice.wentLive`, cause `.key`, trigger `.press`).
    /// Nothing is sent to the page. Returns nil when the tab can take the key now (it was live, or went live for it), else
    /// why it stays hidden, in Offstage's words: going live on demand is off, the session's input is pinned to a route
    /// that cannot send the key, a session window is shown to the person, or the switch was refused. Throws `humanActive`
    /// when the person still has this session's window open after the human lease's brief wait, `blockedByDialog` while a
    /// dialog pauses the page, and `unknownTab`.
    func goLive(forKey key: KeyPress, in tab: TabID) async throws(EngineError) -> String?
}
