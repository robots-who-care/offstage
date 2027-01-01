import AppKit

/// Hears each injection span open and close, on the main thread. The app's invisibility counters (`HostCounters`) are
/// the one observer: they open their `.injection` attribution scope for exactly the span, so the 10 ms active sampler
/// excuses what it sees then and counts everything outside it.
@MainActor
public protocol InjectionSpanObserver: AnyObject {
    func injectionSpanDidOpen()
    func injectionSpanDidClose()
}

/// The injection scope: the one gate around NSEvent injection (ofs-5uz.1; docs/architecture.md, "The injection
/// scope").
///
/// Renamed from `ActiveAppOverride` (ofs-4uw): the old name is history.
///
/// ofs-5uz.1 added AppKit's private "is the app active" method to the app's NSApplication subclass, answering yes
/// only inside this scope, so NSEvents could reach an inactive app's window (spike 1, the MiniBrowser trick).
/// **Measured on macOS 27.3, that answer had no effect:** AppKit asks the method once per process, at launch, and
/// keeps the answer (1 original answer, 0 yes over the gate's injection spans), so an override takes effect only by
/// answering yes then, which makes it app-global. The inert override was removed (ofs-5uz.2; ofs-5uz.27): no override is installed, and an app-wide one is only a
/// last resort with the person's consent.
///
/// What stays is the scope. `injecting(_:)` is meant only around `sendEvent` of Offstage's own NSEvents to Offstage's
/// own windows (with the `makeFirstResponder` that must precede a key), and is what the counters' `.injection`
/// attribution, the main-thread rule and the reveal refusal hang on. The NSEvent input route (`NSEventInputDriver`,
/// ofs-5uz.3) needs no override: its host window is borderless and can never become key, a click sent to it lands with
/// WebKit's own first-mouse answer, and keys go to the window's first responder; the window never becomes key and the
/// app never becomes active (measured, ofs-5uz.3). The scope refuses, and runs nothing, when:
/// - it is called off the main thread;
/// - a session window is revealed to the person (`setRevealed(_:for:)`): an NSEvent sent then could make a hidden window
///   key and take the key window, and so the person's typing, away from the window they are using.
public enum InjectionScope {
    /// Why `injecting(_:)` did not open a span. Nothing ran.
    public enum Refusal: Error, Equatable, Sendable, CustomStringConvertible {
        /// The scope opens only on the main thread, where AppKit takes events.
        case offMainThread
        /// This many session windows are revealed to the person.
        case sessionRevealed(count: Int)

        public var description: String {
            switch self {
            case .offMainThread: "an injection scope opens only on the main thread"
            case .sessionRevealed(let count):
                "\(count) session window\(count == 1 ? " is" : "s are") revealed to the person, " + Self.sessionRevealedTail
            }
        }

        /// How the reveal refusal's description ends, whatever the count: a route's reason that ends so is this refusal.
        public static let sessionRevealedTail = "so no NSEvent is injected: making a hidden window key would take the person's key window"

        /// Whether a route's reason is the reveal refusal's description.
        public static func isSessionRevealed(_ reason: String) -> Bool {
            reason.hasSuffix(sessionRevealedTail)
        }
    }

    // MARK: The scope

    /// Runs `body` on the main thread with the injection span open for exactly that long: it closes on every exit, a
    /// throw included. Spans nest; the span stays open until the outermost closes.
    /// Throws `Refusal` before running anything when the span cannot open, and rethrows what `body` throws.
    public nonisolated static func injecting<Result: Sendable>(_ body: @MainActor () throws -> Result) throws -> Result {
        guard Thread.isMainThread else { throw Refusal.offMainThread }
        return try MainActor.assumeIsolated { try openSpan(body) }
    }

    /// True while a span is open on the main thread.
    @MainActor public static var isInjecting: Bool { depth > 0 }

    /// The current nesting depth, for tests.
    @MainActor static var spanDepth: Int { depth }

    /// The counters, or nil. Held weakly; the span keeps the observer it opened with until it closes.
    @MainActor public static weak var spanObserver: (any InjectionSpanObserver)?

    /// Outermost spans opened and spans refused since launch: evidence for the gate's facts that every NSEvent send ran
    /// inside the scope.
    @MainActor public private(set) static var spanCounts = (opened: 0, refused: 0)

    @MainActor
    private static func openSpan<Result>(_ body: @MainActor () throws -> Result) throws -> Result {
        let revealed = revealedOwners.allObjects.count
        guard revealed == 0 else {
            spanCounts.refused += 1
            throw Refusal.sessionRevealed(count: revealed)
        }
        let isOutermost = depth == 0
        let observer = isOutermost ? spanObserver : nil
        if isOutermost { spanCounts.opened += 1 }
        depth += 1
        if isOutermost { observer?.injectionSpanDidOpen() }
        defer {
            depth -= 1
            if isOutermost { observer?.injectionSpanDidClose() }
        }
        return try body()
    }

    /// Written only by `openSpan`, on the main thread.
    @MainActor private static var depth = 0

    // MARK: Revealed sessions

    /// Notes that `owner` (a session's web view or window) is revealed to the person, or concealed again. While any is
    /// revealed, `injecting(_:)` refuses. Held weakly, so an owner that goes away stops counting.
    @MainActor
    public static func setRevealed(_ isRevealed: Bool, for owner: AnyObject) {
        if isRevealed { revealedOwners.add(owner) } else { revealedOwners.remove(owner) }
    }

    /// How many owners are revealed now.
    @MainActor public static var revealedCount: Int { revealedOwners.allObjects.count }

    @MainActor private static let revealedOwners = NSHashTable<AnyObject>.weakObjects()
}
