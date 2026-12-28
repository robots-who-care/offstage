import Foundation
import RelayWire
@testable import HelperRelay

/// Collects what the relay writes to Claude Code.
final class RecordingSink: FrameSink, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Data] = []

    func write(_ frame: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(frame)
    }

    var frames: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var texts: [String] { frames.map { String(decoding: $0, as: UTF8.self) } }
}

/// A link to a pretend app. The test decides when the hello is acknowledged and when the app
/// sends frames or disappears. Callbacks fire on the relay queue, as a real link's do.
final class FakeLink: AppLink, @unchecked Sendable {
    let queue: DispatchQueue
    private(set) var hello: HelperHello?
    private(set) var sent: [Data] = []
    private(set) var isClosed = false
    private var onFrame: (@Sendable (Data) -> Void)?
    private var onLost: (@Sendable (String) -> Void)?
    private var onGoodbye: (@Sendable () -> Void)?
    private var completion: (@Sendable (Result<HelloAcknowledgement, LinkFailure>) -> Void)?
    var flushCompletes = true

    init(queue: DispatchQueue) { self.queue = queue }

    func open(
        hello: HelperHello,
        onFrame: @escaping @Sendable (Data) -> Void,
        onLost: @escaping @Sendable (String) -> Void,
        onGoodbye: @escaping @Sendable () -> Void,
        completion: @escaping @Sendable (Result<HelloAcknowledgement, LinkFailure>) -> Void
    ) {
        self.hello = hello
        self.onFrame = onFrame
        self.onLost = onLost
        self.onGoodbye = onGoodbye
        self.completion = completion
    }

    func send(_ frame: Data) { sent.append(frame) }
    func flush(completion: @escaping @Sendable () -> Void) { if flushCompletes { completion() } }
    func close() { isClosed = true }

    // MARK: Test controls (call on the relay queue, through `Harness.onQueue`)

    func acknowledge(attach: AttachKind = .new) {
        completion?(.success(HelloAcknowledgement(appProcessID: 4242, attach: attach)))
    }

    func fail(_ reason: String) { completion?(.failure(LinkFailure(reason: reason))) }
    func appSends(_ text: String) { onFrame?(Data(text.utf8)) }
    func appSaysGoodbye() { onGoodbye?() }
    func appDisappears(_ reason: String = "Connection interrupted") { onLost?(reason) }

    var sentTexts: [String] { sent.map { String(decoding: $0, as: UTF8.self) } }
}

final class FakeLinkFactory: AppLinkFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var made: [FakeLink] = []

    func makeLink(queue: DispatchQueue) -> any AppLink {
        let link = FakeLink(queue: queue)
        lock.lock()
        made.append(link)
        lock.unlock()
        return link
    }

    var links: [FakeLink] {
        lock.lock()
        defer { lock.unlock() }
        return made
    }
}

/// Counts the exits the relay asks for.
final class ExitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var reasons: [String] = []

    func record(_ code: Int32, _ reason: String) {
        lock.lock()
        defer { lock.unlock() }
        reasons.append("\(code): \(reason)")
    }

    var exits: [String] {
        lock.lock()
        defer { lock.unlock() }
        return reasons
    }
}

/// Keeps the warnings the relay writes to stderr.
final class WarningRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func record(_ warning: String) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(warning)
    }

    var warnings: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

struct SilentLog: RelayLog {
    func event(_ name: String, _ fields: [String: String]) {}
    func trace(_ direction: String, _ frame: Data) {}
}

/// Keeps every traced frame with its direction.
final class TraceRecorder: RelayLog, @unchecked Sendable {
    private let lock = NSLock()
    private var records: [(direction: String, frame: Data)] = []

    func event(_ name: String, _ fields: [String: String]) {}

    func trace(_ direction: String, _ frame: Data) {
        lock.lock()
        defer { lock.unlock() }
        records.append((direction, frame))
    }

    /// The traced frames, as text, in direction `direction`.
    func lines(_ direction: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return records.filter { $0.direction == direction }.map { String(decoding: $0.frame, as: UTF8.self) }
    }
}

/// A relay core wired to fakes, on a queue the test can step.
final class Harness: @unchecked Sendable {
    let queue = DispatchQueue(label: "relay-test")
    let links = FakeLinkFactory()
    let sink = RecordingSink()
    let exits = ExitRecorder()
    let warnings = WarningRecorder()
    let core: RelayCore

    init(timing: RelayTiming = RelayTiming(connectTimeout: .seconds(5), retryDelays: [.milliseconds(20)],
                                          flushTimeout: .milliseconds(30), replayTimeout: .milliseconds(200)),
         log: RelayLog = SilentLog()) {
        let exits = self.exits
        let warnings = self.warnings
        core = RelayCore(
            queue: queue, links: links, output: sink, log: log, timing: timing,
            makeHello: { isReconnect in
                HelperHello(claudeSessionID: "session-1", claudeProjectDirectory: "/work/project",
                            currentDirectory: "/work/project", parentProcessID: 100, helperProcessID: 200,
                            isReconnect: isReconnect)
            },
            terminate: { exits.record($0, $1) },
            warn: { warnings.record($0) })
        core.start()
        settle()
    }

    /// Waits until everything queued on the relay queue has run.
    func settle() { queue.sync {} }

    /// Runs a test control on the relay queue.
    func onQueue(_ body: () -> Void) { queue.sync(execute: body) }

    /// The `index`th link the relay made.
    func link(_ index: Int = 0) -> FakeLink { links.links[index] }

    func claudeSends(_ text: String) {
        core.receiveFromClaude(Data(text.utf8))
        settle()
    }

    /// Polls until `condition` holds, for outcomes that arrive on a timer.
    func waitUntil(_ description: String, timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }
}
