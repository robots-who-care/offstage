import Foundation
@testable import LaunchAgent

/// A clock the tests advance by pausing, so polling loops finish at once.
final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed: TimeInterval = 0
    private(set) var pauses: [TimeInterval] = []

    var timing: Timing {
        Timing(
            now: { [self] in lock.withLock { Date(timeIntervalSince1970: 1_000 + elapsed) } },
            pause: { [self] seconds in lock.withLock { elapsed += seconds; pauses.append(seconds) } }
        )
    }
}

/// The registrar's retry notices, in order.
final class NoticeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var lines: [String] { lock.withLock { stored } }
    func append(_ line: String) { lock.withLock { stored.append(line) } }
}

/// An agent registration that records every call.
final class FakeAgentService: AgentService, @unchecked Sendable {
    private let lock = NSLock()
    private var currentStatus: AgentServiceStatus
    private var onRegister: AgentServiceStatus
    private(set) var calls: [String] = []

    /// `onRegister` is the status after `register()`; use `.requiresApproval` to model a denied agent.
    init(status: AgentServiceStatus = .notRegistered, onRegister: AgentServiceStatus = .enabled) {
        currentStatus = status
        self.onRegister = onRegister
    }

    var status: AgentServiceStatus { lock.withLock { currentStatus } }

    func register() throws(AgentRegistrationError) {
        lock.withLock { calls.append("register"); currentStatus = onRegister }
    }

    func unregister() throws(AgentRegistrationError) {
        lock.withLock { calls.append("unregister"); currentStatus = .notRegistered }
    }
}

/// launchd as a script: each `jobState()` call returns the next state, and the last one repeats.
final class FakeLaunchd: LaunchdQuerying, @unchecked Sendable {
    private let lock = NSLock()
    private var states: [LaunchdJobState?]

    init(_ states: [LaunchdJobState?]) { self.states = states }

    func jobState() throws(AgentRegistrationError) -> LaunchdJobState? {
        lock.withLock { states.count > 1 ? states.removeFirst() : states[0] }
    }
}

/// Counts wake-up connections.
final class FakeWaker: LaunchWaking, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var wakeCount = 0

    func wake() -> WakeToken {
        lock.withLock { wakeCount += 1 }
        return WakeToken()
    }
}

/// Builds `launchctl print` text: the job's own lines have one tab, nested lines have two.
func printOutput(_ lines: [String], nested: [String] = ["state = active", "ID = 415891"]) -> String {
    let jobLines = lines.map { "\t" + $0 }
    let nestedLines = ["\tresource coalition = {"] + nested.map { "\t\t" + $0 } + ["\t}"]
    return (["gui/501/io.github.robots-who-care.Offstage.agent = {"] + jobLines + nestedLines + ["}"]).joined(separator: "\n")
}

extension LaunchdJobState {
    static let running = LaunchdJobState(printOutput: printOutput(["state = running", "pid = 4242", "last exit code = (never exited)"]))
    static let idle = LaunchdJobState(printOutput: printOutput(["state = not running", "last exit code = 0"]))
    static let refused = LaunchdJobState(printOutput: printOutput(
        ["state = spawn scheduled", "last exit code = 78: EX_CONFIG", "job state = spawn failed",
         "properties = partial import | needs LWCR update | has LWCR"]
    ))
}
