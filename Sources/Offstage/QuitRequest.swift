import CoreServices
import Foundation

/// The reason macOS gives in a quit Apple Event (`kAEQuitApplication`), in its `kAEQuitReason`
/// (`'why?'`) keyword. The codes are AERegistry.h's (MacOSX27.3 SDK):
///
/// - The header lists `kAEQuitAll`, `kAEShutDown`, `kAERestart` and `kAEReallyLogOut` as the
///   values a quit event may carry.
/// - `kAELogOut`, `kAEShowRestartDialog` and `kAEShowShutdownDialog` are documented as events sent
///   *to* loginwindow (its "are you sure" requests), not as quit reasons.
///
/// **All of them, and any unknown code, deliberately count as a session end** (`QuitOrigin.system`),
/// the dialog requests included, for three reasons:
/// - The answer cannot make the app quit when it would otherwise stay up. Every terminate request
///   ends with the app quitting; the origin only decides whether the first request is cancelled
///   before the app quits itself (the menubar path) or answered at once. For a session end,
///   cancelling is the one answer that can do harm: loginwindow would most likely stop the logout
///   and name Offstage.
/// - AppKit treats every one of these codes, carried as an attribute, as a session end: it posts
///   `NSWorkspace.willPowerOffNotification` for each just before it asks the delegate (measured
///   with the dev hook for all 7). The backstop in `QuitOrigin.classify` would make the request a
///   system quit anyway, so leaving the dialog codes out would only change the parameter case, and
///   only to disagree with AppKit.
/// - A sender that sets a reason speaks for the system, not for the person at the menubar.
///
/// Which one a real logout carries on macOS 27 is not measured yet: the person-run sitting step in
/// docs/m2-sitting.md (section H) logs it. Every reason, known or not, gets the same answer.
enum QuitReason: Equatable, Hashable, Sendable, CustomStringConvertible {
    /// `kAELogOut` (`'logo'`).
    case logOut
    /// `kAEReallyLogOut` (`'rlgo'`): the logout itself (sent to loginwindow, it asks for a logout
    /// without the confirmation dialog).
    case reallyLogOut
    /// `kAEShowRestartDialog` (`'rrst'`).
    case showRestartDialog
    /// `kAEShowShutdownDialog` (`'rsdn'`).
    case showShutdownDialog
    /// `kAERestart` (`'rest'`).
    case restart
    /// `kAEShutDown` (`'shut'`).
    case shutDown
    /// `kAEQuitAll` (`'quia'`): every application is being quit.
    case quitAll
    /// Any other code. A sender that sets a reason speaks for the system, so it is treated like
    /// the others.
    case other(OSType)

    /// Every reason AERegistry.h names, for the tests and the dev hook.
    static let known: [QuitReason] = [.logOut, .reallyLogOut, .showRestartDialog, .showShutdownDialog, .restart, .shutDown, .quitAll]

    init(code: OSType) {
        self = Self.known.first { $0.code == code } ?? .other(code)
    }

    var code: OSType {
        switch self {
        case .logOut: OSType(kAELogOut)
        case .reallyLogOut: OSType(kAEReallyLogOut)
        case .showRestartDialog: OSType(kAEShowRestartDialog)
        case .showShutdownDialog: OSType(kAEShowShutdownDialog)
        case .restart: OSType(kAERestart)
        case .shutDown: OSType(kAEShutDown)
        case .quitAll: OSType(kAEQuitAll)
        case .other(let code): code
        }
    }

    /// The name the dev hook takes (`dev-quit-reason=<name>`), and the log's.
    var name: String {
        switch self {
        case .logOut: "logout"
        case .reallyLogOut: "really-logout"
        case .showRestartDialog: "restart-dialog"
        case .showShutdownDialog: "shutdown-dialog"
        case .restart: "restart"
        case .shutDown: "shutdown"
        case .quitAll: "quit-all"
        case .other: "other"
        }
    }

    init?(name: String) {
        guard let known = Self.known.first(where: { $0.name == name }) else { return nil }
        self = known
    }

    /// For example `really-logout ('rlgo')`.
    var description: String { "\(name) ('\(Self.fourCharacters(code))')" }

    static func fourCharacters(_ code: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        let printable = bytes.allSatisfy { (0x20...0x7E).contains($0) }
        return printable ? String(decoding: bytes, as: UTF8.self) : String(format: "0x%08x", code)
    }
}

/// What the Apple Event being handled says about a terminate request.
struct QuitEventFacts: Equatable, Sendable {
    /// Where the event carried `kAEQuitReason`.
    enum Placement: String, Equatable, Sendable {
        case attribute, parameter
    }

    /// True when the event is a quit (`kCoreEventClass`, `kAEQuitApplication`).
    var isQuitEvent: Bool
    var reason: QuitReason?
    var placement: Placement?

    static let noEvent = QuitEventFacts(isQuitEvent: false, reason: nil, placement: nil)

    /// Reads `NSAppleEventManager.shared().currentAppleEvent`, or a synthesized event in the tests.
    /// The reason is looked for as an attribute first, as Qt and Firefox read it, then as a
    /// parameter, as AERegistry.h describes it. A reason of code 0 counts as none.
    init(_ event: NSAppleEventDescriptor?) {
        guard let event, event.descriptorType == DescType(typeAppleEvent),
              event.eventClass == AEEventClass(kCoreEventClass), event.eventID == AEEventID(kAEQuitApplication) else {
            self = .noEvent
            return
        }
        let keyword = AEKeyword(kAEQuitReason)
        if let code = event.attributeDescriptor(forKeyword: keyword).flatMap(Self.code(of:)) {
            self.init(isQuitEvent: true, reason: QuitReason(code: code), placement: .attribute)
        } else if let code = event.paramDescriptor(forKeyword: keyword).flatMap(Self.code(of:)) {
            self.init(isQuitEvent: true, reason: QuitReason(code: code), placement: .parameter)
        } else {
            self.init(isQuitEvent: true, reason: nil, placement: nil)
        }
    }

    init(isQuitEvent: Bool, reason: QuitReason?, placement: Placement?) {
        self.isQuitEvent = isQuitEvent
        self.reason = reason
        self.placement = placement
    }

    /// The four-character code a reason descriptor holds, whether it was sent as an enumerated
    /// value, a type, or four raw bytes. Nil for none or zero.
    static func code(of descriptor: NSAppleEventDescriptor) -> OSType? {
        if descriptor.enumCodeValue != 0 { return descriptor.enumCodeValue }
        if descriptor.typeCodeValue != 0 { return descriptor.typeCodeValue }
        let data = descriptor.data
        guard data.count == MemoryLayout<OSType>.size else { return nil }
        let code = data.withUnsafeBytes { $0.loadUnaligned(as: OSType.self) }
        return code == 0 ? nil : code
    }
}

/// Who is asking the app to quit, which decides how the request is answered (ofs-285.11).
enum QuitOrigin: Equatable, Sendable, CustomStringConvertible {
    /// The menubar's Quit, `dev-quit`, a quit event with no reason (AppleScript's `quit`), or no
    /// event at all.
    case user
    /// macOS ending the session or quitting every app: a quit event with `kAEQuitReason`, or a
    /// request within `powerOffWindow` of NSWorkspace announcing a logout or power-off
    /// (`willPowerOffNotification`), then with no reason.
    ///
    /// AppKit posts that notification itself while it handles a quit event whose reason is an
    /// attribute, just before it asks the delegate (measured with every code above; not for a
    /// parameter or no reason). So the announcement is AppKit's own reading of the event, a
    /// backstop for an encoding `QuitEventFacts` might not read.
    case system(QuitReason?)

    /// How long NSWorkspace's announcement speaks for a terminate request that carries no reason.
    ///
    /// Measured, the request comes under a millisecond after it (AppKit announces while handling
    /// the same quit event). The window is far wider because the two mistakes differ in cost: a
    /// logout's request taken for the user's is cancelled, which most likely stops the logout; a
    /// user's request taken for the system's only skips the cancel, and still says goodbye and
    /// writes the stores. It is bounded so that a logout another app cancelled does not change how
    /// the menubar Quit is answered for the rest of the run.
    static let powerOffWindow: Duration = .seconds(60)

    /// `powerOffAge` is how long ago NSWorkspace announced a logout, restart or shutdown in this
    /// run, or nil if it has not.
    static func classify(_ facts: QuitEventFacts, powerOffAge: Duration?) -> QuitOrigin {
        if facts.isQuitEvent, let reason = facts.reason { return .system(reason) }
        guard let powerOffAge, powerOffAge <= powerOffWindow else { return .user }
        return .system(nil)
    }

    var description: String {
        switch self {
        case .user: "user"
        case .system(let reason?): "system \(reason)"
        case .system(nil): "system (power-off announced, no reason in the event)"
        }
    }
}

/// How far this run of the app has got with quitting.
enum QuitPhase: String, Equatable, Sendable {
    /// No terminate request yet.
    case running
    /// The menubar path: the first request was cancelled, and the goodbye and the store flush run.
    case preparing
    /// The menubar path is done, a request was answered at once, or the SIGTERM path wrote the
    /// stores: the next request terminates.
    case prepared
    /// Inside `applicationShouldTerminate` for a system request, waiting for the goodbye and the
    /// flush before it returns `.terminateNow`.
    case answeringNow = "answering-now"
    /// A SIGTERM came with no quit under way, and its path is writing the stores on the main thread
    /// before it asks AppKit to terminate (ofs-285.10, `SIGTERMHandler`).
    case sigterm

    /// The phase once the menubar preparation finishes. Only `preparing` moves on: when a system
    /// request took over meanwhile (`answeringNow`), the preparation's own terminate request must
    /// not be answered with `.terminateNow` from inside that request's wait, which would end the
    /// process before the flush the system request waits for.
    func afterPreparation() -> QuitPhase {
        self == .preparing ? .prepared : self
    }
}

/// The answer to one terminate request: a pure function of who asks and the phase (ofs-285.11).
///
/// | phase \ origin | user | system |
/// |---|---|---|
/// | running | prepare, cancel, ask again (ofs-gck) | goodbye + flush, then terminate now |
/// | preparing | cancel (already preparing) | flush and wait for the preparation's goodbye, then terminate now |
/// | prepared | terminate now | terminate now |
/// | answering now | cancel (re-entrant) | cancel (re-entrant) |
/// | sigterm | cancel (re-entrant) | cancel (re-entrant) |
///
/// The SIGTERM path (ofs-285.10) writes the stores synchronously on the main thread
/// (`flushPersistentStateNow`, inside a main-queue block), so a request during it is re-entrant in
/// the same way; it then moves the phase to `prepared` and asks to terminate itself, so its own
/// request is answered at once, with no goodbye.
///
/// A re-entrant request can only come from code the wait itself runs. The wait runs the main run
/// loop in its default mode (`MainRunLoopWait`): run-loop sources and timers, and, when the request
/// came from the event loop rather than from a main-queue block, the main queue too (main-actor
/// tasks). It does not run AppKit's event loop, which dispatches menu clicks, so the menubar cannot
/// ask meanwhile; Apple Events from other processes are expected to arrive that way too (not
/// measured: that needs another process to send one). What can ask from inside the wait is
/// main-actor code: the menubar preparation finishing and asking again, or a `dev-quit` from a
/// helper. Either is cancelled, and the request in progress terminates for both. A second quit
/// event would be cancelled as well; none is expected while the sender of the first still waits
/// for its answer. Nothing else the wait can run changes the phase.
enum QuitDecision: Equatable, Sendable, CustomStringConvertible {
    /// The menubar path, unchanged: start the goodbye and the flush, cancel this request, and ask
    /// again when both are done.
    case prepareThenAskAgain
    /// Cancel; nothing new starts.
    case cancel
    /// Wait for the flush and the goodbye inside this request, within the session-end budget,
    /// then terminate on this request. `sayGoodbye` is false when the menubar preparation already
    /// sent the goodbye: the wait is then for that one, and no second goodbye goes out.
    case answerNow(sayGoodbye: Bool)
    /// Terminate on this request; nothing is left to do.
    case terminate

    static func decide(origin: QuitOrigin, phase: QuitPhase) -> QuitDecision {
        switch (phase, origin) {
        case (.prepared, _): .terminate
        case (.answeringNow, _), (.sigterm, _): .cancel
        case (.running, .user): .prepareThenAskAgain
        case (.preparing, .user): .cancel
        case (.running, .system): .answerNow(sayGoodbye: true)
        case (.preparing, .system): .answerNow(sayGoodbye: false)
        }
    }

    var description: String {
        switch self {
        case .prepareThenAskAgain: "cancel, prepare, ask again"
        case .cancel: "cancel"
        case .answerNow(let sayGoodbye): sayGoodbye ? "goodbye and flush, then terminate now" : "flush, wait for the preparation's goodbye, then terminate now"
        case .terminate: "terminate now"
        }
    }
}

/// The phase and the decisions together: what `AppController` keeps between terminate requests.
/// Each request is decided and moves the phase at once, before any wait starts, so a request that
/// arrives during the wait (re-entrant) already sees the new phase.
struct QuitState: Equatable, Sendable {
    private(set) var phase = QuitPhase.running

    /// Decides a request and moves to the phase its decision starts.
    mutating func request(from origin: QuitOrigin) -> QuitDecision {
        let decision = QuitDecision.decide(origin: origin, phase: phase)
        switch decision {
        case .prepareThenAskAgain: phase = .preparing
        case .answerNow: phase = .answeringNow
        case .cancel, .terminate: break
        }
        return decision
    }

    /// The menubar preparation finished; its own terminate request follows.
    mutating func preparationFinished() {
        phase = phase.afterPreparation()
    }

    /// The system request's wait ended; it returns `.terminateNow` next.
    mutating func answeredNow() {
        phase = .prepared
    }

    /// A SIGTERM reached the main thread (ofs-285.10). Only a running app starts the SIGTERM path;
    /// in any other phase a quit is already under way that writes the stores and terminates, so the
    /// signal starts nothing, and no second flush or goodbye goes out.
    mutating func signalReceived() -> SignalDecision {
        guard phase == .running else { return .leaveToQuitUnderWay(phase) }
        phase = .sigterm
        return .writeStoresThenTerminate
    }

    /// The SIGTERM path wrote the stores; the terminate request it makes next is answered at once.
    mutating func signalStoresWritten() {
        phase = .prepared
    }
}

/// What a SIGTERM does, given how far the app has got with quitting (ofs-285.10, `SIGTERMHandler`).
enum SignalDecision: Equatable, Sendable {
    /// No quit under way: write the stores within the budget, then ask AppKit to terminate. The
    /// phase is `sigterm` meanwhile, so any terminate request then is cancelled; the path's own
    /// request comes after `signalStoresWritten` and terminates. No goodbye either way.
    case writeStoresThenTerminate
    /// A quit is already under way in this phase (the menubar preparation, a logout's wait, or the
    /// terminate request that follows either): it writes the stores and terminates by itself.
    case leaveToQuitUnderWay(QuitPhase)
}
