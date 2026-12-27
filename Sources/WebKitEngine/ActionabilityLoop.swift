import Foundation
import OffstageEngine

/// The actionability checks and their wait (ofs-vhe.13; docs/architecture.md, "Actionability"): one place, before any
/// input, for every input route, so the SPI and script routes cannot judge an element differently.
///
/// **Checks** (`ActionabilityCheck.checks(for:pressClicksFirst:)`, after Playwright's table without animation frames):
/// click visible, enabled, stable, receives events; hover visible, stable, receives events; fill visible, enabled,
/// editable; select visible, enabled; a key press at an element with no WebKit node id clicks it first and gets the click's
/// checks; a key press at a node id and a scroll check nothing. Each pass runs, in order: the element's state in one call
/// in Offstage's private world (`ReaderBridge.checkActionState`), the stable check (`ReaderBridge.stability`) for click and
/// hover, then the input router (`act`), whose routes take the point route's hit test and guard: the receives-events
/// check. A fill at an element that can never take typing fails at once (`invalidRequest`).
///
/// **Waiting.** A pass that finds a refusal with an `actionabilityCheck` (not visible, out of view or no box; disabled;
/// read-only; moving; covered; intercepted) is run again from the start after a pause (about 0, 20, 100, 100 and 500 ms,
/// then every 500 ms, as Playwright waits), until it passes or the cap runs out: 5 s, or the action's own deadline if that
/// comes first. The cap is part of the action's timeout, never added to it. The failure is `EngineError.notActionable`
/// with the last finding, the wait and the passes. Everything else ends the action at once, as it is: the refusals waiting
/// cannot clear (`clipped`, `unreachable`, `identityMismatch`, `frameUnmapped`), stale refs, the menu gate, capability
/// errors, invalid requests, timeouts, a stable check the page did not answer in the time it had
/// (`unstable(movedBy: nil)`, as `notActionable`), and a finding judged from the read for a uid line the join did not
/// reach (`NotActionable.judgedFromRead`: only a new read could change it). A role or text target resolves once, before the loop: it never waits
/// for an element to appear and never resolves again mid-wait (the wait tool, ofs-vhe.20, waits for appearance).
///
/// **Past the cap.** The cap bounds when passes start, not when the last one ends: a pass started just before the cap runs
/// to its end, and a click's or hover's stable check gets at least `StableCheck.leastTime` plus `stableHeadroom` (it cannot
/// judge an element in less). So a wait can end after the cap by up to that much and the pass's route: about 1.0 s with
/// the timer lease (a still element's check answers in about 0.3 s of it), about 3.25 s without the lease
/// (`TimerThrottlingLeases.canUnthrottle` false). It never ends past the action's deadline, and a pass that cannot fit
/// before the deadline is not started (`passRoom`).
///
/// Refusals never move an action to another route (the router's table): the loop runs the whole router again, SPI first.
@MainActor
struct ActionabilityLoop {
    /// The actionability cap (docs/feature-priorities.md, "Actionability checks": at most 5 s).
    static let defaultCap: Duration = .seconds(5)
    /// The pauses after the first, second, ... failed pass; every later one waits `steadyPause`.
    static let pauses: [Duration] = [.zero, .milliseconds(20), .milliseconds(100), .milliseconds(100), .milliseconds(500)]
    static let steadyPause: Duration = .milliseconds(500)
    /// Kept on top of the stable check's least time (`StableCheck.leastTime`) for what comes before the page samples: the
    /// resolve, the timer lease and the call. Without it a pass with less than the least time left of the cap was refused
    /// `timedOut` before sampling (measured: every pass after the cap's last 0.8 s).
    static let stableHeadroom: Duration = .milliseconds(200)

    /// The pause after `attempt` failed passes (1-based).
    static func pause(after attempt: Int) -> Duration { attempt >= 1 && attempt <= pauses.count ? pauses[attempt - 1] : steadyPause }

    /// What a pass's checks saw before the input route ran.
    struct Passed: Equatable {
        /// The stable check saw the element move before it held still: the action waited for it.
        var sawMotion = false
    }

    let ref: String
    let checks: [ActionabilityCheck]
    /// How long the loop may go on starting passes: `defaultCap` in the product; tests shorten it (`WebKitEngine.actionabilityCap`).
    let cap: Duration
    /// The shortest time a pass needs within the action's deadline (the stable check's least time and the route's): with
    /// less left, the loop stops instead of starting a pass it cannot finish.
    let passRoom: Duration
    /// The state and stable checks of one pass, before input. `capLeft` is what is left of the cap, `actionLeft` of the
    /// action's timeout. Throws a finding as `targetRefused`, or the action's answer.
    let check: @MainActor (_ capLeft: Duration, _ actionLeft: Duration) async throws(EngineError) -> Passed
    /// The input: the router at the ref, with what is left of the action's timeout.
    let act: @MainActor (_ actionLeft: Duration) async throws(EngineError) -> ActionOutcome
    /// Waits between passes; tests replace it.
    var sleep: @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    func run(deadline: ContinuousClock.Instant) async throws(EngineError) -> ActionOutcome {
        let start = ContinuousClock.now
        let capEnd = min(start + cap, deadline)
        var attempts = 0
        var lastCheck: ActionabilityCheck?
        while true {
            attempts += 1
            let finding: TargetRefusal
            do throws(EngineError) {
                let passed = try await check(ContinuousClock.now.duration(to: capEnd), ContinuousClock.now.duration(to: deadline))
                let checked = ContinuousClock.now
                let outcome = try await act(checked.duration(to: deadline))
                let elapsed = start.duration(to: checked)
                let waited = attempts > 1 || passed.sawMotion
                let report = ActionabilityReport(checks: checks, elapsed: elapsed, waited: waited ? elapsed : nil, attempts: attempts,
                                                 waitedFor: attempts > 1 ? lastCheck : (passed.sawMotion ? .stable : nil))
                return outcome.withActionability(report)
            } catch {
                // A finding judged from the read (a line the join did not reach): no wait can change it.
                if case .notActionable(let early) = error {
                    throw .notActionable(NotActionable(ref: ref, finding: early.finding, waited: start.duration(to: ContinuousClock.now),
                                                       attempts: attempts, judgedFromRead: early.judgedFromRead))
                }
                guard let refusal = Self.retryable(error) else { throw error }
                finding = refusal
            }
            lastCheck = finding.actionabilityCheck
            let now = ContinuousClock.now
            func failure() -> EngineError {
                .notActionable(NotActionable(ref: ref, finding: finding, waited: start.duration(to: ContinuousClock.now), attempts: attempts))
            }
            // The page did not answer the stable check in the time it had: the time is spent.
            if case .unstable(nil) = finding { throw failure() }
            guard now < capEnd, !Task.isCancelled else { throw failure() }
            let pause = min(Self.pause(after: attempts), now.duration(to: capEnd))
            guard (now + pause).duration(to: deadline) >= passRoom else { throw failure() }
            do { try await sleep(pause) } catch { throw failure() }
        }
    }

    /// The finding in `error` when the loop waits it out: a refusal whose check waiting can clear.
    static func retryable(_ error: EngineError) -> TargetRefusal? {
        guard case .targetRefused(_, let reason) = error, reason.actionabilityCheck != nil else { return nil }
        return reason
    }
}

extension WebKitTab {
    /// `action` at `ref` with its actionability checks and their wait (`ActionabilityLoop`), then the input router; an
    /// action that checks nothing goes straight to the router. A secret-carrying action's failures are reduced to
    /// `SecretActionFailure` (a `notActionable` to `notActionable`), as the routes reduce their own.
    func performChecked(_ action: PageAction, at ref: String, sensitivity: ActionSensitivity, redact: @escaping @Sendable (String) -> String,
                        deadline: ContinuousClock.Instant, attempt: InputAttempt) async throws(EngineError) -> ActionOutcome {
        let pressClicksFirst: Bool
        if case .press = action, let line = reader.held?.line(for: ref) { pressClicksFirst = line.uid == nil } else { pressClicksFirst = false }
        let checks = ActionabilityCheck.checks(for: action, pressClicksFirst: pressClicksFirst)
        let router = inputRouter
        func route(_ left: Duration) async throws(EngineError) -> ActionOutcome {
            guard left > .zero else { throw .timedOut(operation: "input at a ref") }
            attempt.startPass()
            return try await router.perform(action, in: self, sensitivity: sensitivity, redact: redact, timeout: left, attempt: attempt)
        }
        guard !checks.isEmpty else { return try await route(ContinuousClock.now.duration(to: deadline)) }

        let stable = checks.contains(.stable)
        let stableRoom = StableCheck.leastTime(unthrottled: TimerThrottlingLeases.canUnthrottle(webView.configuration.preferences))
            + ActionabilityLoop.stableHeadroom
        let reader = reader
        let typeable: Bool
        if case .fill = action { typeable = true } else { typeable = false }
        let loop = ActionabilityLoop(
            ref: ref, checks: checks, cap: actionabilityCap, passRoom: (stable ? stableRoom : .zero) + .milliseconds(200),
            check: { (capLeft: Duration, actionLeft: Duration) async throws(EngineError) -> ActionabilityLoop.Passed in
                let passEnd = ContinuousClock.now + actionLeft
                let capEnd = ContinuousClock.now + capLeft
                try await reader.checkActionState(ref, checks: checks, typeable: typeable, timeout: min(actionLeft, .seconds(5)))
                guard stable else { return ActionabilityLoop.Passed() }
                // At least the least time a still element needs, more while the cap lasts, never past the action's deadline.
                let now = ContinuousClock.now
                let budget = min(now.duration(to: passEnd), max(now.duration(to: capEnd), stableRoom))
                let stability: ReaderStability
                do throws(EngineError) {
                    stability = try await reader.stability(of: ref, timeout: budget)
                } catch {
                    if case .timedOut = error { throw .targetRefused(ref, reason: .unstable(movedBy: nil)) }
                    throw error
                }
                switch stability.verdict {
                case .stable: return ActionabilityLoop.Passed(sawMotion: stability.changes > 0)
                case .unstable: throw .targetRefused(ref, reason: .unstable(movedBy: stability.largestDelta))
                case .noBox: throw .targetRefused(ref, reason: .noBox)
                case .detached: throw .staleRef(ref, reason: .elementGone)
                }
            },
            act: route)
        do throws(EngineError) {
            return try await loop.run(deadline: deadline)
        } catch {
            guard sensitivity == .carriesSecret else { throw error }
            // The routes have already reduced their own errors; keep those as they are.
            throw SecretActionFailure.reduced(error)
        }
    }
}
