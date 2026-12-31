import AppKit
import HostShell
import OffstageIdentity
import RelayWire

/// launchd's copy's side of the hand-over (ofs-y16): what a copy a person started was launched for, done here exactly as
/// if Launch Services had sent it to this copy.
///
/// - **What it does.** A reopen is answered as a reopen (`HostShell.handleReopen()`: the status menu, the fallback window
///   when the icon is hidden, or the first run if it was never shown). Links run through `AppLinks`, with the same strict
///   reading and the same person's span as links from Launch Services, after the first run if it was never shown (as a
///   person's first cold launch by a link shows it). So nothing handed over can do more than its menu item, and no link
///   resumes. Nothing to do (a launch that asked to stay unseen, or a copy stepping aside) does nothing.
/// - **When.** Requests wait until this copy has finished launching and shows its icon (`becameReady()`), then run in
///   order; one that has waited `readyLimit` is dropped. Each holds the person-initiated span from the moment it is taken,
///   before the answer goes back, until its action has run, and runs only once this copy is the active app or
///   `activationWait` has passed: the copy handing over gives this one its activation right after the answer, so the menu
///   or window comes forward as it does for a reopen, and the activation is attributed.
/// - **Refused**: a request out of bounds (`HandOverRequest.problem`), and one that arrives after its sender stopped
///   waiting (`HandOverRequest.isStillAwaited`): that copy is running itself by then, and has answered its launch.
@MainActor
final class HandOverReceiver {
    struct Seams {
        /// The reopen's answer (`HostShell.handleReopen`).
        var reopen: @MainActor () -> Void
        /// Shows the first run when a person has never seen it; true when it is now showing.
        var presentFirstRunIfNeverShown: @MainActor () -> Bool
        /// Links as Launch Services hands them over (`AppLinks.receive`), with who sent them, for the log.
        var openLinks: @MainActor (_ urls: [URL], _ sender: String?) -> Void
        /// Opens and closes the person-initiated span around one hand-over (`HostShell.beginLink`, `endLink`).
        var beginPersonAction: @MainActor () -> Void
        var endPersonAction: @MainActor () -> Void
        /// Waits until this process is the active app, at most the given time, and says whether it is.
        var waitUntilActive: @MainActor (Duration, @escaping @MainActor (Bool) -> Void) -> Void
        /// The clock `HandOverRequest.sentAt` uses: `ProcessInfo.systemUptime`.
        var uptime: @MainActor () -> Double
        /// Runs the body on the main actor after the delay.
        var after: @MainActor (Duration, @escaping @MainActor () -> Void) -> Void
    }

    /// How long a hand-over waits for the activation the copy handing over gives this one. That copy waits up to
    /// `PersonCopyHandOver.activationWait` for its own first, so this is longer.
    static let activationWait: Duration = .seconds(1)
    /// How long a hand-over waits for this copy to finish launching and show its icon before it is dropped: normally a
    /// second or two; longer only while another copy that does not step aside holds the menu bar.
    static let readyLimit: Duration = .seconds(30)
    /// The time left for an answer to reach the sender before its wait runs out; a request with less is refused.
    static let answerMargin: Double = 0.25

    private let seams: Seams
    private let processID: Int
    private let log: @MainActor (String) -> Void
    private(set) var isReady = false
    private var waiting: [(number: Int, request: HandOverRequest, sender: Int)] = []
    private var taken = 0
    /// A reopen dropped for waiting too long: harmless to run late, so it runs when this copy becomes ready. Links never do.
    private var lateReopen = false

    init(seams: Seams, processID: Int = Int(ProcessInfo.processInfo.processIdentifier),
         log: @escaping @MainActor (String) -> Void = { HostLog.host.notice("\($0, privacy: .public)") }) {
        self.seams = seams
        self.processID = processID
        self.log = log
    }

    /// Takes a hand-over from the copy with process `sender`, and says whether this copy will act on it.
    func take(_ request: HandOverRequest, from sender: Int) -> HandOverAcknowledgment {
        if let problem = request.problem {
            log("hand-over from pid \(sender) refused: \(problem)")
            return HandOverAcknowledgment(accepted: false, appProcessID: processID, reason: problem)
        }
        guard request.isStillAwaited(now: seams.uptime(), margin: Self.answerMargin) else {
            let reason = "it came after the copy that sent it stopped waiting, so that copy answers its launch itself"
            log("hand-over from pid \(sender) refused: \(reason)")
            return HandOverAcknowledgment(accepted: false, appProcessID: processID, reason: reason)
        }
        switch request.action {
        case .none:
            log("hand-over: a copy a person started (pid \(sender)) steps aside; nothing to do here")
        case .reopen, .links:
            let when = isReady ? "running it now" : "running it once this copy has finished launching"
            log("hand-over: a copy a person started (pid \(sender)) hands over \(PersonCopyHandOver.describe(request)); \(when)")
            // Before the answer goes back: the activation the sender hands over right after it is the person's.
            seams.beginPersonAction()
            if isReady {
                run(request, from: sender)
            } else {
                taken += 1
                let number = taken
                waiting.append((number, request, sender))
                seams.after(Self.readyLimit) { [weak self] in self?.drop(number) }
            }
        }
        return HandOverAcknowledgment(accepted: true, appProcessID: processID)
    }

    /// This copy has finished launching and shows its icon: the requests that waited run, in order, and later ones at once.
    func becameReady() {
        guard !isReady else { return }
        isReady = true
        let queued = waiting
        waiting = []
        for item in queued { run(item.request, from: item.sender) }
        if lateReopen {
            lateReopen = false
            log("hand-over: running the reopen that was dropped while this copy was launching")
            seams.reopen()
        }
    }

    private func drop(_ number: Int) {
        guard let index = waiting.firstIndex(where: { $0.number == number }) else { return }
        let item = waiting.remove(at: index)
        let late = item.request.action == .reopen
        log("hand-over from pid \(item.sender) dropped: this copy did not finish launching within \(Self.readyLimit)"
            + (late ? "; the reopen runs once it has" : ""))
        if late { lateReopen = true }
        seams.endPersonAction()
    }

    private func run(_ request: HandOverRequest, from sender: Int) {
        seams.waitUntilActive(Self.activationWait) { [weak self] isActive in
            guard let self else { return }
            if !isActive { self.log("hand-over: Offstage is not the active app; going on without activation") }
            self.perform(request, from: sender)
            self.seams.endPersonAction()
        }
    }

    private func perform(_ request: HandOverRequest, from sender: Int) {
        switch request.action {
        case .reopen:
            seams.reopen()
        case .links:
            let urls = request.links.compactMap { URL(string: $0) }
            if urls.count < request.links.count {
                log("hand-over: \(request.links.count - urls.count) of \(request.links.count) links ignored: not a link")
            }
            _ = seams.presentFirstRunIfNeverShown()
            seams.openLinks(urls, "\(request.linkSender ?? "an unnamed process"), handed over by pid \(sender)")
        case .none:
            break
        }
    }
}

/// The other copies of Offstage running now that can hold the menu bar, and their comings and goings.
@MainActor
protocol OtherCopiesWatching: AnyObject {
    /// The other processes of Offstage's bundle id that run as menu bar apps (accessory), not yet terminated.
    func others() -> [Int]
    /// Calls `handler` on the main actor whenever the running apps change.
    func onChange(_ handler: @escaping @MainActor () -> Void)
}

/// `OtherCopiesWatching` through Launch Services: `NSRunningApplication` and the workspace's running apps, which it
/// announces through key-value observing.
@MainActor
final class WorkspaceCopies: OtherCopiesWatching {
    private var observation: NSKeyValueObservation?
    private var handlers: [@MainActor () -> Void] = []

    func others() -> [Int] {
        let own = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: OffstageIdentity.bundleIdentifier)
            .filter { $0.processIdentifier != own && !$0.isTerminated && $0.activationPolicy == .accessory }
            .map { Int($0.processIdentifier) }
    }

    func onChange(_ handler: @escaping @MainActor () -> Void) {
        handlers.append(handler)
        guard observation == nil else { return }
        observation = NSWorkspace.shared.observe(\.runningApplications, options: []) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    for handler in self.handlers { handler() }
                }
            }
        }
    }
}

/// The backstop in launchd's copy (ofs-y16): it never shows a second icon. When another copy of Offstage holds the menu
/// bar as launchd's starts (a copy a person started that could not hand over, or one still exiting), launchd's copy
/// serves helpers at once but starts its shell, and with it the icon, only once the other copies have quit. It asks
/// nothing of them: it has no way into a copy that does not listen, and quitting one could take the first run or
/// Settings away mid-step. A copy a person started steps aside by itself once the person is done with it
/// (`PersonCopyHandOver.considerSteppingAside`). launchd's copy never quits for another: it alone can answer helpers,
/// and a launchd job that exits with messages waiting is started again at once.
@MainActor
final class IconGate {
    /// How often the gate looks again while it waits, in case a change was not announced.
    static let recheckInterval: Duration = .seconds(1)

    private let copies: any OtherCopiesWatching
    private let log: @MainActor (String) -> Void
    private let recheckInterval: Duration?
    private var pending: (@MainActor () -> Void)?
    private var isWatching = false
    private var recheck: DispatchSourceTimer?

    /// `recheckInterval` nil looks again only when the copies announce a change (tests).
    init(copies: any OtherCopiesWatching, recheckInterval: Duration? = IconGate.recheckInterval,
         log: @escaping @MainActor (String) -> Void = { HostLog.host.notice("\($0, privacy: .public)") }) {
        self.copies = copies
        self.recheckInterval = recheckInterval
        self.log = log
    }

    /// True while the shell waits for another copy to quit.
    var isWaiting: Bool { pending != nil }

    /// Runs `start` now when no other copy holds the menu bar, or once the last of them has quit.
    func whenAlone(_ start: @escaping @MainActor () -> Void) {
        let others = copies.others()
        guard !others.isEmpty else { return start() }
        let list = others.map(String.init).joined(separator: ", ")
        log("launch: another copy of Offstage holds the menu bar (pid \(list)); this copy, launchd's, answers helpers now and shows its icon once that copy has quit")
        pending = start
        if !isWatching {
            isWatching = true
            copies.onChange { [weak self] in self?.check() }
        }
        if let recheckInterval, recheck == nil {
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + recheckInterval.asSeconds, repeating: recheckInterval.asSeconds)
            timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.check() } }
            timer.activate()
            recheck = timer
        }
    }

    private func check() {
        guard let start = pending, copies.others().isEmpty else { return }
        pending = nil
        recheck?.cancel()
        recheck = nil
        log("launch: the other copy of Offstage has quit; showing the icon")
        start()
    }
}
