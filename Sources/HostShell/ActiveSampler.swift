import AppKit

/// Samples `NSApp.isActive` every 10 ms and counts each sample that finds Offstage active
/// outside an injection window. The `didBecomeActive` notification alone would miss an app that
/// looks active without activating, as an active-app override would make it (ofs-5uz.1; none is
/// installed since ofs-5uz.27).
///
/// Sampling runs only while an attribution scope (`.agentAction`, `.injection` or
/// `.humanReveal`) is open: those are the spans in which Offstage acts, and the timer used
/// to cost about 1.5% of a core and 100 wakeups a second at idle (measured 2026-12-17, ofs-o0a).
/// With no scope open the timer does not exist. The 10 ms interval is a roadmap requirement
/// (docs/roadmap.md, review item 32).
@MainActor
final class ActiveSampler: CounterWatcher {
    /// The sampling period.
    static let interval: DispatchTimeInterval = .milliseconds(10)

    private unowned let counters: HostCounters
    private var timer: DispatchSourceTimer?
    private let isAppActive: @MainActor () -> Bool
    private var isStarted = false

    /// `isAppActive` is a seam for tests; the app reads `NSApp.isActive`.
    init(counters: HostCounters, isAppActive: @escaping @MainActor () -> Bool = { NSApp.isActive }) {
        self.counters = counters
        self.isAppActive = isAppActive
    }

    /// True while the 10 ms timer exists.
    var isSampling: Bool { timer != nil }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        counters.scopes.observeAnyOpen { [weak self] isOpen in
            self?.setSampling(isOpen)
        }
        setSampling(counters.scopes.isAnyOpen)
    }

    func stop() {
        isStarted = false
        setSampling(false)
    }

    private func setSampling(_ shouldSample: Bool) {
        if shouldSample, isStarted, timer == nil {
            startTimer()
        } else if !shouldSample {
            timer?.cancel()
            timer = nil
        }
    }

    private func startTimer() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.interval, repeating: Self.interval, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer.activate()
        self.timer = timer
    }

    private func sample() {
        record(isActive: isAppActive())
    }

    /// Counts one sample that found the app active, unless an injection window is open.
    func record(isActive: Bool) {
        guard isActive, !counters.scopes.isOpen(.injection) else { return }
        counters.countActiveOutsideInjection()
    }
}
