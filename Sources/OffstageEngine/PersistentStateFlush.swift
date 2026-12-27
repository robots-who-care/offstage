import Foundation

/// What `BrowserEngine.flushPersistentState(timeout:)` did, for the quit log and the tests.
///
/// An engine can hold a change to a persistent store in memory for a while before it writes it.
/// WebKit on macOS 27.3 writes a cookie change about 2 s after it happens, and a quit in that
/// window discards it (bug ofs-1t4.22, spikes/07-persistence "Just-set cookie loss").
public struct PersistentStateFlush: Sendable, Equatable, CustomStringConvertible {
    /// How the engine made its stores durable.
    public enum Method: String, Sendable, Equatable {
        /// No persistent store held anything unwritten: none was open, or each was already written
        /// since its last change (an unload flushes its session's store), so the quit asked
        /// nothing of the engine.
        case nothingToWrite = "nothing-to-write"
        /// The engine asked every persistent store with unwritten changes to write now.
        /// `failures` lists the ones that did not confirm in time.
        case flushed
        /// The engine could not ask (its flush is unavailable on this macOS), so it waited until
        /// the newest change was old enough to have been written by the engine itself.
        case waited
        /// Stores had changes since their last confirmed write, but the process that holds and
        /// writes them had already ended, so there was nothing left to write and the engine did
        /// not ask: at a logout or restart loginwindow kills WebKit's network process before it
        /// quits the app (ofs-9q7, ofs-e1k), and a crash ends it the same way. What is on disk is
        /// what was written before it ended (WebKit's change flush, `CookieChangeFlush`).
        case noNetworkProcess = "no-network-process"
    }

    public var method: Method
    /// Persistent stores the quit flushed or waited for.
    public var stores: Int
    /// Persistent stores it left alone: written since their last change, or never changed.
    public var upToDate: Int
    /// How long the engine waited for the stores, flushing or waiting.
    public var elapsed: Duration
    /// One line per store that did not confirm in time. Empty on success.
    public var failures: [String]
    /// Of `stores`, how many had no process left to write them: all of them with
    /// `Method.noNetworkProcess`, none otherwise. Nothing was written for these.
    public var unwritten: Int

    public init(method: Method, stores: Int, upToDate: Int = 0, elapsed: Duration, failures: [String] = [], unwritten: Int = 0) {
        self.method = method
        self.stores = stores
        self.upToDate = upToDate
        self.elapsed = elapsed
        self.failures = failures
        self.unwritten = unwritten
    }

    /// For example `flushed: 1 persistent store in 3 ms (2 up to date)`, or
    /// `no-network-process: 1 persistent store in 0 ms, nothing written: ...`.
    public var description: String {
        let milliseconds = Int((elapsed / .milliseconds(1)).rounded())
        var text = "\(method.rawValue): \(stores) persistent store\(stores == 1 ? "" : "s") in \(milliseconds) ms"
        if method == .noNetworkProcess {
            text += ", nothing written: its network process had already ended (loginwindow kills it at a logout or "
                + "restart; a crash or jetsam ends it too), so what is on disk is what was written before"
        }
        if upToDate > 0 { text += " (\(upToDate) up to date)" }
        return failures.isEmpty ? text : text + "; " + failures.joined(separator: "; ")
    }
}
