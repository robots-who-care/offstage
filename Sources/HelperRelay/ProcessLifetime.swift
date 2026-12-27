import Darwin
import Dispatch
import Foundation

/// Ends the helper when it should end, whatever else is happening.
///
/// - SIGINT and SIGTERM: Claude Code sends SIGINT first and SIGKILLs a stdio server that is still
///   there 500 ms later, so these must act at once.
/// - The parent exiting: a kqueue `NOTE_EXIT` watch (what a Dispatch process source is), so a
///   helper whose Claude Code was killed does not linger.
///
/// Both run on a queue of their own, so a relay blocked writing to a full pipe cannot delay them.
/// The app never depends on any of this: it sees the connection end either way.
final class ProcessLifetime: @unchecked Sendable {
    private let queue = DispatchQueue(label: "offstage-mcp.lifetime", qos: .userInteractive)
    private let terminate: @Sendable (Int32, String) -> Void
    private let log: any RelayLog
    private var sources: [any DispatchSourceProtocol] = []

    init(log: any RelayLog, terminate: @escaping @Sendable (Int32, String) -> Void) {
        self.log = log
        self.terminate = terminate
    }

    func start() {
        // A write to a closed pipe must fail with EPIPE, not kill the process silently.
        signal(SIGPIPE, SIG_IGN)
        for number in [SIGINT, SIGTERM] { watchSignal(number) }
        watchParent()
    }

    private func watchSignal(_ number: Int32) {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
        source.setEventHandler { [terminate, log] in
            log.event("signal", ["number": String(number)])
            terminate(0, "signal \(number)")
        }
        source.resume()
        sources.append(source)
    }

    private func watchParent() {
        let parent = getppid()
        // Started by launchd or already orphaned: there is no parent to follow.
        guard parent > 1 else { return }
        let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: queue)
        source.setEventHandler { [terminate] in terminate(0, "parent \(parent) exited") }
        source.resume()
        sources.append(source)
        // The parent may have exited before the watch existed; a source only reports later exits.
        if getppid() != parent { terminate(0, "parent \(parent) exited before the watch started") }
    }
}
