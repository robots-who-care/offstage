import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// What a stable check on a ref found (ofs-vhe.4; docs/architecture.md, "Stable check").
struct ReaderStability: Equatable, Sendable {
    enum Verdict: Equatable, Sendable {
        /// The element's boxes were unchanged across `StableCheck.samplesNeeded` consecutive samples spanning at least
        /// `minimumSpan`.
        case stable
        /// The bound ended while the boxes were still changing, or had not yet held still long enough.
        case unstable
        /// The element has no box with area: none at the first sample, or none at the verdict (it was hidden meanwhile).
        case noBox
        /// The element left the page during the check: removed, or replaced by another element. Its ref is stale now
        /// (`staleRef(.elementGone)` on the next call); read the page again.
        case detached
    }

    let ref: String
    let verdict: Verdict
    /// Samples taken.
    let samples: Int
    /// Samples that differed from the one before.
    let changes: Int
    /// The largest change of any box coordinate between two consecutive samples, CSS pixels; 0 when nothing moved.
    let largestDelta: Double
    /// The number of boxes changed between two samples (a line wrap, or the element lost or gained boxes).
    let boxCountChanged: Bool
    /// Page time from the last change to the verdict; nil when nothing changed.
    let sinceLastChange: Duration?
    /// Page time from the first sample to the verdict.
    let elapsed: Duration
    /// Page time and samples of the final run of identical samples.
    let finalRun: Duration
    let finalRunSamples: Int
    /// The longest wait between two samples: how often the page's timers really ran (about the sample interval with
    /// timers unthrottled; up to a second without).
    let largestGap: Duration
    /// Hidden-page timer throttling was off for the check (`hosting.hidden-page-throttling`); without it the check
    /// used `StableCheck.throttledMinimumSpan`.
    let timersUnthrottled: Bool
    /// The span the stable run had to reach.
    let minimumSpan: Duration
    /// The bound the check ran with, after clamping.
    let bound: Duration
    /// Running CSS animations or transitions on the element or an element above it while the document's timeline stood
    /// still: a hidden page's timeline does not advance, so they do not move the element, for the check or for a hit
    /// test made now. 0 when the timeline advanced (their motion then shows in the boxes).
    let pausedAnimations: Int

    var isStable: Bool { verdict == .stable }
}

/// The stable check's parameters (ofs-vhe.4). The numbers come from the measurements in docs/architecture.md,
/// "Stable check".
enum StableCheck {
    /// How often the page samples the boxes (its own `setTimeout`). With timers unthrottled a hidden page ran a 50 ms
    /// chain at 50 to 57 ms gaps (p50 53), and its own 50 ms interval moved the element between every two samples.
    static let sampleInterval: Duration = .milliseconds(50)
    /// Identical consecutive samples a stable verdict needs, whatever the span: two wake-ups of the page's timers after
    /// the first sample, so a page whose timers run slowly (227 to 252 ms gaps were measured in one run after a wake)
    /// still gets a turn to move the element between them.
    static let samplesNeeded = 3
    /// The page time those samples must span, with timers unthrottled: 6 samples at the measured cadence, and about the
    /// slowest gap measured with timers unthrottled (252 ms).
    static let minimumSpan: Duration = .milliseconds(250)
    /// The span without the timer switch: a throttled hidden page's timers fire about once a second (gaps of 999 to
    /// 1,199 ms measured; the page's 50 ms interval moved the element 2 or 3 times in 2 s), so a shorter run of identical
    /// samples can fall between two of its moves. 1.5 s leaves 300 ms over the longest gap measured.
    static let throttledMinimumSpan: Duration = .milliseconds(1500)
    /// The default bound: a still element is stable in about `minimumSpan`; a moving one is reported after this long,
    /// leaving ofs-vhe.13 room for another try and its other checks within its 5 s cap.
    static let defaultBound: Duration = .seconds(2)
    /// The longest bound a caller may ask for: ofs-vhe.13's cap. The time limit can shorten it further.
    static let maximumBound: Duration = .seconds(5)
    /// The whole check's default time limit, host side, from the call to the page's answer (resolving the ref, waking
    /// the page, sampling and the answer's trip): ofs-vhe.13's cap. A caller with its own deadline passes what is left
    /// of it; the check never waits past it, even for a page busy in a long script.
    static let defaultTimeout: Duration = .seconds(5)
    /// How much of the time limit is kept after the in-page bound for the page's answer, with timers unthrottled: the
    /// sample that ends the check comes up to one timer gap after the bound (252 ms was the slowest unthrottled gap
    /// measured), and a call wakes a suspended page in 2 to 4 ms (the idle-transition spike).
    static let answerMargin: Duration = .milliseconds(500)
    /// The same without the timer switch: throttled timers fire up to 1,199 ms apart (measured).
    static let throttledAnswerMargin: Duration = .milliseconds(1500)

    /// The span a stable run must reach, with or without the timer switch.
    static func span(unthrottled: Bool) -> Duration { unthrottled ? minimumSpan : throttledMinimumSpan }

    /// The time kept for the page's answer, with or without the timer switch.
    static func margin(unthrottled: Bool) -> Duration { unthrottled ? answerMargin : throttledAnswerMargin }

    /// The shortest time limit in which a still element can be called stable: the span, one sample past it and the answer
    /// margin (800 ms unthrottled, 3.05 s throttled). A shorter limit is refused `timedOut` without sampling. The
    /// actionability loop (ofs-vhe.13) gives each stable check at least this much, within the action's own timeout.
    static func leastTime(unthrottled: Bool) -> Duration { span(unthrottled: unthrottled) + sampleInterval + margin(unthrottled: unthrottled) }

    /// The bound the page samples for: `bound`, at least long enough for a still element to reach `span` (one sample
    /// past it), at most `maximumBound`, and ending `margin` before `available` (what is left of the time limit) runs
    /// out. nil when `available` cannot hold that: the caller's time is spent.
    static func clampedBound(_ bound: Duration, span: Duration, margin: Duration, available: Duration) -> Duration? {
        let least = span + sampleInterval
        let most = min(maximumBound, available - margin)
        guard most >= least else { return nil }
        return min(max(bound, least), most)
    }
}

/// The stable check (ofs-vhe.4, docs/architecture.md "Stable check"): does the element a ref names hold still?
///
/// 1. **Resolve** the ref against the held read, with the bridge's stale checks (`resolve`), as the point route does; a
///    line with no script ref is refused `unreachable`. No identity check: the check only observes the element the reader
///    holds, and the point route checks identity before any input.
/// 2. **Timers unthrottled** for the check (`TimerThrottlingLeases`, the settle wait's lease, feature
///    `hosting.hidden-page-throttling`), so the page's own timers, which may be what moves the element, and the check's
///    samples run at their requested cadence. Without the feature the check still runs, with the longer
///    `throttledMinimumSpan` and `throttledAnswerMargin`.
/// 3. **One call** in the element's frame and Offstage's world (`offstageReader.stable`), which samples the element's
///    own client rects (its descendants' boxes when it has none of its own, as the point route falls back) every
///    `sampleInterval` with the page's `setTimeout`, never an animation frame, until they are unchanged across
///    `samplesNeeded` samples spanning `minimumSpan`, or the bound passes. Sampling inside one pending call keeps the
///    page's process running for the whole check, with no window and no change to the session's hosting: separate calls
///    would let WebKit suspend it between samples, and two calls just after a wake mostly saw the element where it froze.
/// 4. **One time limit** (`timeout`, default `StableCheck.defaultTimeout`, ofs-vhe.13's 5 s cap) for all of it: the
///    resolve and the call wait only for what is left, and the page's bound is shortened to end `StableCheck.answerMargin`
///    before the limit, so a page busy in a long script costs the caller the limit and no more.
///
/// `unthrottlesTimers: false` leaves WebKit's throttling on: the path a system without the feature takes. Tests use it
/// so they need not stub the process-wide registry while other suites run.
///
/// Errors: `staleRef` and `invalidRequest` from `resolve`, `targetRefused(.unreachable)`, `staleRef(.documentChanged)`
/// when the frame navigates during the check, `timedOut(operation: "stable check")` when the time limit passes before
/// the page answers or leaves too little time for a still element to be called stable, `scriptFailed`.
extension ReaderBridge {
    func stability(of ref: String, bound: Duration = StableCheck.defaultBound, timeout: Duration = StableCheck.defaultTimeout,
                   unthrottlesTimers: Bool = true) async throws(EngineError) -> ReaderStability {
        do {
            return try await checkStability(of: ref, bound: bound, deadline: ContinuousClock.now + timeout, unthrottlesTimers: unthrottlesTimers)
        } catch {
            if case .timedOut = error { throw .timedOut(operation: "stable check") }
            throw error
        }
    }

    private func checkStability(of ref: String, bound: Duration, deadline: ContinuousClock.Instant,
                                unthrottlesTimers: Bool) async throws(EngineError) -> ReaderStability {
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "stable check") }
            return left
        }
        let target = try await resolve(ref, timeout: try remaining())
        guard let scriptRef = target.scriptRef, let frame = target.frame else { throw .targetRefused(ref, reason: .unreachable) }
        let generation = commitGeneration
        let lease = StableTimerLease(webView.configuration.preferences, acquiring: unthrottlesTimers)
        defer { lease.release() }
        let span = StableCheck.span(unthrottled: lease.unthrottled)
        guard let bound = StableCheck.clampedBound(bound, span: span, margin: StableCheck.margin(unthrottled: lease.unthrottled),
                                                   available: try remaining()) else {
            throw .timedOut(operation: "stable check")
        }
        let options: [String: Any] = [
            "sampleMs": StableCheck.sampleInterval.milliseconds, "samples": StableCheck.samplesNeeded,
            "spanMs": span.milliseconds, "boundMs": bound.milliseconds,
        ]
        let callTimeout = try remaining()
        let outcome: Result<Any?, EngineError> = await withTaskCancellationHandler {
            do throws(EngineError) {
                return .success(try await callInFrame("offstageReader.stable(ref, options)", ["ref": scriptRef, "options": options],
                                                      frame: frame, ref: ref, timeout: callTimeout))
            } catch {
                return .failure(error)
            }
        } onCancel: {
            // A held dialog cancels the caller (`WebKitSession.whileUnblocked`) while WebKit still holds the call: give the
            // timers back now, not when the call ends.
            Task { @MainActor in lease.release() }
        }
        let reply: Any?
        switch outcome {
        case .success(let value): reply = value
        case .failure(let error):
            if commitGeneration != generation { throw .staleRef(ref, reason: .documentChanged) }
            throw error
        }
        guard let object = reply as? [String: Any] else { throw .scriptFailed("the reader script returned no stable check") }
        try Self.throwIfStale(object, ref: ref)
        let verdict: ReaderStability.Verdict
        switch object["status"] as? String {
        case "stable": verdict = .stable
        case "unstable": verdict = .unstable
        case "no-box": verdict = .noBox
        case "detached": verdict = .detached
        default: throw .scriptFailed("the reader script's stable check had no status")
        }
        func number(_ key: String) -> Double { (object[key] as? NSNumber)?.doubleValue ?? 0 }
        func duration(_ key: String) -> Duration { .milliseconds(number(key)) }
        return ReaderStability(
            ref: ref, verdict: verdict, samples: Int(number("samples")), changes: Int(number("changes")),
            largestDelta: number("largestDelta"), boxCountChanged: object["countChanged"] as? Bool ?? false,
            sinceLastChange: (object["sinceLastChangeMs"] as? NSNumber).map { .milliseconds($0.doubleValue) },
            elapsed: duration("elapsedMs"), finalRun: duration("runMs"), finalRunSamples: Int(number("runSamples")),
            largestGap: duration("largestGapMs"), timersUnthrottled: lease.unthrottled, minimumSpan: span, bound: bound,
            pausedAnimations: Int(number("pausedAnimations")))
    }
}

/// The stable check's hold on `TimerThrottlingLeases`: taken at once, given back once, from `release` or a canceled
/// check, whichever comes first.
@MainActor
private final class StableTimerLease {
    private let preferences: WKPreferences
    let unthrottled: Bool
    private var held: Bool

    /// Takes the lease when `acquiring`; otherwise holds nothing and leaves the page's timers as they are.
    init(_ preferences: WKPreferences, acquiring: Bool) {
        self.preferences = preferences
        unthrottled = acquiring && TimerThrottlingLeases.acquire(preferences)
        held = unthrottled
    }

    func release() {
        guard held else { return }
        held = false
        TimerThrottlingLeases.release(preferences)
    }
}

private extension Duration {
    var milliseconds: Double {
        let parts = components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }
}
