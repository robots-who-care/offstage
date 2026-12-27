import Darwin
import Dispatch
import Synchronization

/// The app's answer to SIGTERM (ofs-285.10): write the persistent stores, then exit, within a bound, and say no goodbye.
///
/// launchd sends SIGTERM when the job is stopped: `launchctl kill` (scripts/lib/app-process.zsh, and so `bundle.zsh`), a
/// bootout, a Homebrew upgrade. At its default action the signal ended the app at once, and a persistent cookie changed in
/// the last ~2 s that no unload had written was lost: WebKit writes a change 1.97-2.09 s after it happens (docs/architecture.md,
/// "Cookie durability").
///
/// - **Watched, not caught.** SIGTERM is ignored at the signal level and watched with a Dispatch signal source on a queue
///   of its own, as the helper's `ProcessLifetime` does, so nothing runs inside a signal handler. The source is set up
///   before the signal is ignored, so a SIGTERM that came before the watch was in place would end the app as before rather
///   than be dropped (a scratch program saw a SIGTERM sent right after this setup 40 times in 40). Signals that arrive
///   together reach the source as one event and count once.
/// - **Children.** An ignored signal stays ignored across exec, so a child started with a plain `posix_spawn` or fork and
///   exec would ignore SIGTERM too. The app's own code starts no child today (WebKit's processes are XPC services, which
///   launchd starts): `LaunchctlClient` (`launchctl print`) runs only for the launch check, which the app's own
///   registration skips (`ensureRegistered(verifyLaunch: false)`), and for the `--register`, `--status`, `--unregister`
///   and `--check-launch` commands, which exit before this is installed. Foundation's `Process` resets SIGTERM to its
///   default action in the child anyway (measured on macOS 27.3 with a scratch program: a child started through `Process`
///   saw SIGTERM at its default action, one started with a plain `posix_spawn` saw it ignored). A child started any other
///   way must reset it, for example with `posix_spawnattr_setsigdefault`.
/// - **Once.** The first SIGTERM starts the work below. A second one while it runs exits at once (status 0): whoever sends
///   it again wants the app gone. No second flush starts either way.
/// - **On the main thread** (the main queue in the app) the quit state decides (`QuitState.signalReceived`). With no quit
///   under way the stores are written within `budget` (`WebKitEngine.flushPersistentStateNow`, logged as every quit logs
///   it), then AppKit is asked to terminate. That request finds the quit `prepared` and is answered at once, so
///   `applicationWillTerminate` still runs (session windows closed, counters saved) and AppKit exits. A quit already under
///   way (the menubar preparation, a logout's wait) writes the stores and terminates by itself, so the signal starts nothing.
/// - **No goodbye.** The goodbye tells attached helpers the user quit, so they stand down instead of starting the app
///   again. A SIGTERM is not the user quitting: the helpers keep their behaviour from before, see the link drop and
///   reconnect, and launchd starts the app on demand (after a rebuild, the new build).
/// - **Bounded.** `backstop` after the signal the process exits (status 1) whatever the main thread is doing: a flush that
///   never returns, a terminate that does not end the process, or a main thread that never gets to the work. The backstop
///   counts from the signal, not from the start of the write, so that the exit stays bounded: a main thread that gets to
///   the work more than `backstop - budget` after the signal leaves the write less than `budget`, and one still busy when
///   the backstop fires ends with nothing written. The log shows such a delay as the handled time minus the flush's own time.
///
/// The steps are injected so that the tests drive all of this without a signal, AppKit or WebKit.
final class SIGTERMHandler: Sendable {
    /// What the handler does, as functions. The app's are in `AppController.handleSIGTERM()`.
    struct Steps: Sendable {
        /// Runs `body` on the main thread. The app uses the main queue.
        var onMain: @Sendable (_ body: @escaping @Sendable () -> Void) -> Void
        /// On the main thread: what this signal does, given the quit state (`QuitState.signalReceived`).
        var begin: @Sendable () -> SignalDecision
        /// On the main thread: writes the persistent stores within `budget`, and logs the result.
        var writeStores: @Sendable (_ budget: Duration) -> Void
        /// On the main thread: asks AppKit to terminate, which ends the process when it works.
        var terminate: @Sendable () -> Void
        /// Ends the process at once with `status`, from any thread.
        var exitNow: @Sendable (_ status: Int32) -> Void
        /// Calls `body` once `delay` has passed, on any thread but the main one.
        var after: @Sendable (_ delay: Duration, _ body: @escaping @Sendable () -> Void) -> Void
        /// Logs one line, as an error when `isError`.
        var log: @Sendable (_ line: String, _ isError: Bool) -> Void
    }

    /// The exit status when the backstop ends the process.
    static let backstopStatus: Int32 = 1
    /// The exit status when a second SIGTERM ends the process.
    static let secondSignalStatus: Int32 = 0

    /// The app's timer for the backstop: a global queue, which a busy main thread cannot hold back.
    static let afterOnGlobalQueue: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void = { delay, body in
        let nanoseconds = Int(delay / .nanoseconds(1))
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .nanoseconds(nanoseconds), execute: body)
    }

    private struct State {
        var signals = 0
        var ended = false
    }

    /// How long the stores may take to reach disk.
    let budget: Duration
    /// How long after the signal the process exits whatever happens.
    let backstop: Duration
    private let steps: Steps
    private let state = Mutex(State())
    private let source = Mutex<(any DispatchSourceSignal)?>(nil)
    private let queue = DispatchQueue(label: "offstage.sigterm", qos: .userInteractive)

    init(budget: Duration, backstop: Duration, steps: Steps) {
        self.budget = budget
        self.backstop = backstop
        self.steps = steps
    }

    /// Watches SIGTERM from now on, and ignores it at the signal level. Call once.
    func install() {
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        source.setEventHandler { [weak self] in self?.receive() }
        source.resume()
        signal(SIGTERM, SIG_IGN)
        self.source.withLock { $0 = source }
    }

    /// Handles one SIGTERM. The signal source calls it on the handler's queue; the tests call it directly.
    func receive() {
        let isFirst = state.withLock { state in
            state.signals += 1
            return state.signals == 1
        }
        guard isFirst else {
            steps.log("SIGTERM again while the first is handled: exiting now (status \(Self.secondSignalStatus))", true)
            end(Self.secondSignalStatus)
            return
        }
        let clock = ContinuousClock()
        let received = clock.now
        steps.log("SIGTERM received: writing the stores, then exiting; no goodbye, so attached helpers reconnect and launchd starts the app on demand", false)
        steps.after(backstop) { [self] in
            guard !hasEnded else { return }
            steps.log("SIGTERM: the app has not exited \(Self.milliseconds(backstop)) ms after the signal: exiting now (status \(Self.backstopStatus))", true)
            end(Self.backstopStatus)
        }
        steps.onMain { [self] in
            switch steps.begin() {
            case .writeStoresThenTerminate:
                steps.writeStores(budget)
                // In the app a hard exit during the flush has already ended the process; this matters to the tests.
                guard !hasEnded else { return }
                steps.log("SIGTERM handled in \(Self.milliseconds(clock.now - received)) ms: terminating", false)
                steps.terminate()
            case .leaveToQuitUnderWay(let phase):
                steps.log("SIGTERM during a quit already under way (phase \(phase.rawValue)): that quit writes the stores and terminates; nothing more starts", false)
            }
        }
    }

    /// Ends the process once, whichever of the backstop and a second signal comes first.
    private func end(_ status: Int32) {
        let isFirst = state.withLock { state in
            defer { state.ended = true }
            return !state.ended
        }
        if isFirst { steps.exitNow(status) }
    }

    private var hasEnded: Bool { state.withLock { $0.ended } }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int((duration / .milliseconds(1)).rounded())
    }
}
