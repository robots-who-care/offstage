import Foundation

/// How long the main actor kept a job of its own waiting over a window (ofs-kaz, ofs-5uz.23): a heartbeat task on the main
/// actor wakes every 10 ms and adds up how late each beat ran.
///
/// Every test in a target's process shares one main actor, and under full-suite load other tests' jobs hold it: in every
/// full run up to 548aeb0 one beat was 3.5 to 4.6 s late, which was one test reading `log show` on the main thread
/// (InputActorTests, now off it; found with the opt-in stall recorder, `MainThreadStalls.swift`). A
/// call into a page needs the main actor several times (to start, for WebKit to deliver its completion, to resume the
/// caller), and while one of those jobs waits the main thread is busy with other work, which is when the heartbeat's beats
/// are late too. So a call's elapsed time less this lag is what the call took by itself: a bound on that difference holds
/// under load, and still fails when the call ends late for a reason of its own, a timer that fires late or a dialog that
/// does not end the call, on a quiet process and under load alike. The subtraction cannot tell whose work held the main
/// thread, so it would also forgive the product blocking the main thread itself during the window: these bounds are not
/// the check for that.
///
/// Each beat sleeps with no tolerance, and its first 5 ms of lateness are not counted: on a quiet process the beats ran
/// up to 5 ms late (134 ms over 37 beats in one run: timer wake-up and the hop to the main thread of a process at nice 15),
/// which counted in full would add about a third of the window. Under load the beats that matter are late by hundreds of
/// milliseconds.
@MainActor
final class MainActorLag {
    private static let interval: Duration = .milliseconds(10)
    private static let allowance: Duration = .milliseconds(5)
    private var total: Duration = .zero
    private var worst: Duration = .zero
    private var beats = 0
    /// When the next beat is due.
    private var due: ContinuousClock.Instant
    private var task: Task<Void, Never>?

    /// Starts the heartbeat now.
    init() {
        due = .now + Self.interval
        task = Task { @MainActor [weak self] in
            while !Task.isCancelled, let due = self?.due {
                guard (try? await Task.sleep(until: due, tolerance: .zero, clock: .continuous)) != nil else { return }
                self?.beat()
            }
        }
    }

    private func beat() {
        let now = ContinuousClock.now
        record(late: max(.zero, due.duration(to: now)))
        due = now + Self.interval
    }

    private func record(late: Duration) {
        total += max(.zero, late - Self.allowance)
        worst = max(worst, late)
        beats += 1
    }

    /// The summed lateness so far, a beat that is due and still waiting included, without stopping the heartbeat: for a
    /// wait that bounds its own time while it runs.
    var soFar: Duration {
        guard task != nil else { return total }
        return total + max(.zero, due.duration(to: .now) - Self.allowance)
    }

    /// Stops the heartbeat and returns the summed lateness past each beat's allowance, the worst single beat (in full) and
    /// the beat count. A beat that is due
    /// and still waiting counts too: the job that stops the probe (a call's end) can run before a beat queued with it.
    func stop() -> (total: Duration, worst: Duration, beats: Int) {
        guard let task else { return (total, worst, beats) }
        task.cancel()
        self.task = nil
        let waiting = due.duration(to: .now)
        if waiting > .zero { record(late: waiting) }
        return (total, worst, beats)
    }

    /// Milliseconds, for records.
    static func milliseconds(_ duration: Duration) -> Int {
        Int((Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15).rounded())
    }
}
