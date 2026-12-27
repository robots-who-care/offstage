/// A span of time during which a counted event has a known, legitimate cause.
public enum AttributionScope: Sendable, CaseIterable {
    /// Offstage's own NSEvents are being injected (`InjectionScope.injecting`, the one gate around NSEvent injection).
    case injection
    /// The user asked to see a session window (a menubar click, a notification). Becoming
    /// frontmost is expected.
    case humanReveal
    /// An agent tool call is running. Any frontmost change in this span is a suspect.
    case agentAction
}

/// Tracks which attribution scopes are open. Scopes nest, and each can be open more than once at
/// a time (two tool calls at once), so each keeps a depth.
@MainActor
public final class AttributionScopes {
    private var depths: [AttributionScope: Int] = [:]
    private var openStateHandlers: [@MainActor (Bool) -> Void] = []

    public init() {}

    /// True while a span of any scope is open.
    public var isAnyOpen: Bool {
        depths.values.contains { $0 > 0 }
    }

    /// Calls `handler` with `true` when the first span opens and with `false` when the last
    /// one closes, so a watcher can run only while a scope explains what it sees.
    func observeAnyOpen(_ handler: @escaping @MainActor (Bool) -> Void) {
        openStateHandlers.append(handler)
    }

    /// True while at least one span of `scope` is open.
    public func isOpen(_ scope: AttributionScope) -> Bool {
        depths[scope, default: 0] > 0
    }

    /// Opens a span. Pair every call with `leave(_:)`; prefer `within(_:_:)` for synchronous work.
    public func enter(_ scope: AttributionScope) {
        let wasAnyOpen = isAnyOpen
        depths[scope, default: 0] += 1
        if !wasAnyOpen { openStateHandlers.forEach { $0(true) } }
    }

    /// Closes a span opened by `enter(_:)`.
    public func leave(_ scope: AttributionScope) {
        precondition(isOpen(scope), "leave(\(scope)) without a matching enter")
        depths[scope, default: 0] -= 1
        if !isAnyOpen { openStateHandlers.forEach { $0(false) } }
    }

    /// Runs `body` with `scope` open.
    public func within<Result>(_ scope: AttributionScope, _ body: () throws -> Result) rethrows -> Result {
        enter(scope)
        defer { leave(scope) }
        return try body()
    }
}
