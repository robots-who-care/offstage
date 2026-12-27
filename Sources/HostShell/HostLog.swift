import Foundation
import OffstageIdentity
import os

/// The app's loggers, one per subsystem of the product, all under `OffstageIdentity.logSubsystem`.
///
/// Read them with `log show --predicate 'subsystem == "<bundle id>"'`. Interpolated strings and
/// numbers are private unless a call site says `.public`; URLs go through `info(event:url:)`,
/// which keeps them private, because a URL can carry a token, an account name or a search.
public enum HostLog {
    /// The MCP listener, transport and tool calls.
    public static let mcp = logger("mcp")
    /// Browser sessions: creation, tabs, unload.
    public static let session = logger("session")
    /// Credential providers and fills. Never log a value, only that a fill happened.
    public static let credentials = logger("credentials")
    /// The visit and tool-call history.
    public static let history = logger("history")
    /// The host itself: launch, capabilities, state folder, counters.
    public static let host = logger("host")

    /// Every category name, for `log show` predicates and tests.
    public static let categories = ["mcp", "session", "credentials", "history", "host"]

    private static func logger(_ category: String) -> Logger {
        Logger(subsystem: OffstageIdentity.logSubsystem, category: category)
    }
}

extension Logger {
    /// Logs `event` (public, so keep it to a fixed phrase) followed by `url` (private).
    public func info(event: String, url: URL) {
        info("\(event, privacy: .public) \(url.absoluteString, privacy: .private)")
    }

    /// Like `info(event:url:)`, at error level.
    public func error(event: String, url: URL) {
        error("\(event, privacy: .public) \(url.absoluteString, privacy: .private)")
    }
}
