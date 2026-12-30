import AppKit
import SPIGuard

/// The invisibility counters: whether Offstage ever activated, took the front, showed a window
/// or looked active when it should not have. `start()` begins the watchers; `snapshot()` is what
/// `offstage-mcp status --json` and the harnesses read.
///
/// Inside a person-initiated span (`AttributionScope.humanReveal`, opened with `enterPersonSpan()`) the same events
/// are filed under the `attributed_*` counters instead (ofs-ml8.18): the person opened Offstage or asked for a window.
///
/// Counting is main-actor only, because every watcher reads AppKit state; the beep count is the
/// one exception and is read from `AppKitPatches`.
@MainActor
public final class HostCounters {
    /// How long before a person-initiated span opens an activation or own frontmost change still counts as the
    /// person's. macOS activates an app a person opens from Finder or Spotlight as it sends the reopen event, and which
    /// of the two AppKit delivers first is not known (the sitting checks it, ofs-ml8.18), so `enterPersonSpan()` re-files
    /// the last such event of this window as attributed.
    public static let personActionGrace: Duration = .seconds(1)

    /// The open attribution scopes. Callers that inject input, reveal a window or run an agent
    /// action open the matching scope around it.
    public let scopes = AttributionScopes()

    private var tally = CounterSnapshot()
    private var watchers: [any CounterWatcher] = []
    private let now: @MainActor () -> ContinuousClock.Instant
    /// When the last unattributed activation and own frontmost change were counted, for `enterPersonSpan()`.
    private var lastActivation: ContinuousClock.Instant?
    private var lastFrontmostChange: ContinuousClock.Instant?
    /// The windows the person asked for. Weak: a closed window drops out, and its number stays attributed in the
    /// window watcher's tally.
    private let personWindows = NSHashTable<NSWindow>.weakObjects()
    /// The person's windows that small windows over them are attributed to (`WindowTally`): the reveal windows. Weak, as
    /// `personWindows`.
    private let riderAnchors = NSHashTable<NSWindow>.weakObjects()

    /// `now` is a seam for tests.
    public init(now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }) {
        self.now = now
    }

    /// Starts the watchers, and attributes every injection span (`InjectionScope.injecting`) to the `.injection`
    /// scope. Calling it twice has no effect.
    public func start() {
        guard watchers.isEmpty else { return }
        watchers = [FocusWatcher(counters: self), ActiveSampler(counters: self), WindowWatcher(counters: self)]
        watchers.forEach { $0.start() }
        InjectionScope.spanObserver = self
    }

    /// Stops the watchers. The counts stay readable.
    public func stop() {
        watchers.forEach { $0.stop() }
        watchers = []
        if InjectionScope.spanObserver === self { InjectionScope.spanObserver = nil }
    }

    /// The counts so far.
    public func snapshot() -> CounterSnapshot {
        var snapshot = tally
        snapshot.alertBeepsSuppressed = AppKitPatches.suppressedBeepCount
        return snapshot
    }

    // MARK: Person-initiated spans (ofs-ml8.18)

    /// Opens a person-initiated span (`.humanReveal`), and re-files as attributed the last activation and own
    /// frontmost change counted within `personActionGrace` before it. Pair every call with `leavePersonSpan()`.
    public func enterPersonSpan() {
        scopes.enter(.humanReveal)
        defer {
            lastActivation = nil
            lastFrontmostChange = nil
        }
        // An agent at work now could have caused what came just before: it stays a steal.
        guard !isAgentAtWork else { return }
        let cutoff = now() - Self.personActionGrace
        if let at = lastActivation, at >= cutoff, tally.activations > 0 {
            tally.activations -= 1
            tally.attributedActivations += 1
        }
        if let at = lastFrontmostChange, at >= cutoff, tally.frontmostChanges > 0 {
            tally.frontmostChanges -= 1
            tally.attributedFrontmostChanges += 1
        }
    }

    /// Closes a span opened by `enterPersonSpan()`.
    public func leavePersonSpan() {
        scopes.leave(.humanReveal)
    }

    /// Marks `window` as one the person asked for: the window watcher counts it under `attributed_windows_on_display`,
    /// never `own_windows_on_display`. Call it before the window is first ordered in. With `acceptsRiders` (a session's
    /// reveal window, ofs-ml8.3, where the person types into a page), small windows that lie over it while it is on a
    /// display are counted as theirs too: the text input windows AppKit shows for their typing (`WindowTally`). Over any
    /// other window of theirs, such a window is judged on its own.
    public func attributePersonWindow(_ window: NSWindow, acceptsRiders: Bool = false) {
        personWindows.add(window)
        if acceptsRiders { riderAnchors.add(window) }
    }

    /// True when `window` was marked with `attributePersonWindow(_:)` and still exists.
    public func isPersonWindow(_ window: NSWindow) -> Bool {
        personWindows.contains(window)
    }

    /// True when `window` was marked with `acceptsRiders` and still exists.
    func isRiderAnchor(_ window: NSWindow) -> Bool {
        riderAnchors.contains(window)
    }

    /// The window-server numbers of the person's windows marked `acceptsRiders` that have one.
    func riderAnchorNumbers() -> Set<Int> {
        Set(riderAnchors.allObjects.map(\.windowNumber).filter { $0 > 0 })
    }

    /// The window-server numbers of the person's windows that have one (a window gets it when first ordered in), with the
    /// windows AppKit attached to them: child windows (a revealed page's date picker or suggestion list) and sheets (the open
    /// panel of a revealed page's file chooser, ofs-ml8.3), and theirs in turn.
    func personWindowNumbers() -> Set<Int> {
        var numbers: Set<Int> = []
        var pending = personWindows.allObjects
        var seen: Set<ObjectIdentifier> = []
        while let window = pending.popLast() {
            guard seen.insert(ObjectIdentifier(window)).inserted else { continue }
            if window.windowNumber > 0 { numbers.insert(window.windowNumber) }
            pending += window.childWindows ?? []
            if let sheet = window.attachedSheet { pending.append(sheet) }
        }
        return numbers
    }

    // MARK: Counting

    private var isPersonSpanOpen: Bool { scopes.isOpen(.humanReveal) }

    /// True while an agent action or an injection is running. What happens then may be the agent's doing, so a person's
    /// span never claims it: an activation or own frontmost change in one is a steal, even while a window the person
    /// asked for is open (they can stay open for as long as the person leaves them), and it is never re-filed by a
    /// person's span that opens just after.
    private var isAgentAtWork: Bool { scopes.isAnyOpen(of: [.agentAction, .injection]) }

    func countActivation() {
        if isPersonSpanOpen && !isAgentAtWork {
            tally.attributedActivations += 1
        } else {
            tally.activations += 1
            lastActivation = isAgentAtWork ? nil : now()
        }
    }

    func countDeactivation() {
        if isPersonSpanOpen {
            tally.attributedDeactivations += 1
        } else {
            tally.deactivations += 1
        }
    }

    func countFrontmostChange() {
        if isPersonSpanOpen && !isAgentAtWork {
            tally.attributedFrontmostChanges += 1
        } else {
            tally.frontmostChanges += 1
            lastFrontmostChange = isAgentAtWork ? nil : now()
        }
    }

    func countActiveOutsideInjection() {
        tally.activeOutsideInjection += 1
    }

    func setOwnWindowsOnDisplay(_ count: Int) {
        tally.ownWindowsOnDisplay = count
    }

    func setAttributedWindowsOnDisplay(_ count: Int) {
        tally.attributedWindowsOnDisplay = count
    }
}

/// The `.injection` scope is open for exactly each injection span, and the 10 ms sampler counts only what it sees
/// outside one (ofs-5uz.1).
extension HostCounters: InjectionSpanObserver {
    public func injectionSpanDidOpen() {
        scopes.enter(.injection)
    }

    public func injectionSpanDidClose() {
        scopes.leave(.injection)
    }
}

/// A source of counter events.
@MainActor
protocol CounterWatcher: AnyObject {
    func start()
    func stop()
}
