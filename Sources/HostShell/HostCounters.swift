import SPIGuard

/// The invisibility counters: whether Offstage ever activated, took the front, showed a window
/// or looked active when it should not have. `start()` begins the watchers; `snapshot()` is what
/// `offstage-mcp status --json` and the harnesses read.
///
/// Counting is main-actor only, because every watcher reads AppKit state; the beep count is the
/// one exception and is read from `AppKitPatches`.
@MainActor
public final class HostCounters {
    /// The open attribution scopes. Callers that inject input, reveal a window or run an agent
    /// action open the matching scope around it.
    public let scopes = AttributionScopes()

    private var tally = CounterSnapshot()
    private var watchers: [any CounterWatcher] = []

    public init() {}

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

    func countActivation() {
        tally.activations += 1
    }

    func countDeactivation() {
        tally.deactivations += 1
    }

    func countFrontmostChange() {
        tally.frontmostChanges += 1
    }

    func countActiveOutsideInjection() {
        tally.activeOutsideInjection += 1
    }

    func setOwnWindowsOnDisplay(_ count: Int) {
        tally.ownWindowsOnDisplay = count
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
