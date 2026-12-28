/// A span of time during which a counted event has a known, legitimate cause.
public enum AttributionScope: Sendable, CaseIterable {
    /// Offstage's own NSEvents are being injected (`InjectionScope.injecting`, the one gate around NSEvent injection).
    case injection
    /// The person asked to see an Offstage window or menu: a session reveal (a menubar click, a notification), the
    /// reopen fallback window or the first run (ofs-ml8.18, `PersonWindowCoordinator`). Becoming active and frontmost
    /// is expected, and the windows the person asked for are theirs (`HostCounters.attributePersonWindow(_:)`), so the
    /// counters file what happens in this span as attributed, never as a steal.
    case humanReveal
    /// An agent tool call is running. Any frontmost change in this span is a suspect.
    case agentAction
}

/// Tracks which attribution scopes are open. Scopes nest, and each can be open more than once at
/// a time (two tool calls at once), so each keeps a depth.
@MainActor
public final class AttributionScopes {
    private struct OpenStateHandler {
        let scopes: Set<AttributionScope>
        let handler: @MainActor (Bool) -> Void
    }

    private var depths: [AttributionScope: Int] = [:]
    private var openStateHandlers: [OpenStateHandler] = []

    public init() {}

    /// True while a span of any scope is open.
    public var isAnyOpen: Bool {
        depths.values.contains { $0 > 0 }
    }

    /// True while a span of any of `scopes` is open.
    public func isAnyOpen(of scopes: Set<AttributionScope>) -> Bool {
        scopes.contains { isOpen($0) }
    }

    /// Calls `handler` with `true` when the first span opens and with `false` when the last
    /// one closes, so a watcher can run only while a scope explains what it sees.
    func observeAnyOpen(_ handler: @escaping @MainActor (Bool) -> Void) {
        observeOpen(of: Set(AttributionScope.allCases), handler)
    }

    /// Calls `handler` with `true` when the first span of any of `scopes` opens and with `false` when the last one of
    /// them closes. Spans of other scopes never call it.
    func observeOpen(of scopes: Set<AttributionScope>, _ handler: @escaping @MainActor (Bool) -> Void) {
        openStateHandlers.append(OpenStateHandler(scopes: scopes, handler: handler))
    }

    /// True while at least one span of `scope` is open.
    public func isOpen(_ scope: AttributionScope) -> Bool {
        depths[scope, default: 0] > 0
    }

    /// Opens a span. Pair every call with `leave(_:)`; prefer `within(_:_:)` for synchronous work.
    public func enter(_ scope: AttributionScope) {
        let opening = openStateHandlers.filter { $0.scopes.contains(scope) && !isAnyOpen(of: $0.scopes) }
        depths[scope, default: 0] += 1
        opening.forEach { $0.handler(true) }
    }

    /// Closes a span opened by `enter(_:)`.
    public func leave(_ scope: AttributionScope) {
        precondition(isOpen(scope), "leave(\(scope)) without a matching enter")
        depths[scope, default: 0] -= 1
        openStateHandlers.filter { $0.scopes.contains(scope) && !isAnyOpen(of: $0.scopes) }.forEach { $0.handler(false) }
    }

    /// Runs `body` with `scope` open.
    public func within<Result>(_ scope: AttributionScope, _ body: () throws -> Result) rethrows -> Result {
        enter(scope)
        defer { leave(scope) }
        return try body()
    }
}
