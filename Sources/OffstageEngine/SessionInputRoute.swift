/// One session's input route pin (ofs-5uz.3): the route its actions take, with no fallthrough, and the private symbols
/// treated as missing for its routes. Nil route: the automatic order (SPI, NSEvent, script).
public struct InputRoutePin: Sendable, Equatable {
    public let route: ActionRoute?
    public let missing: [String]

    public init(route: ActionRoute?, missing: [String]) {
        self.route = route
        self.missing = missing
    }

    /// The automatic order with the engine's own capability record: no pin.
    public var isDefault: Bool { route == nil && missing.isEmpty }
}

/// A dev-only control (ofs-5uz.3): pins one session's input route, so an end-to-end run can drive one route alone
/// (`harness/e2e.zsh --route nsevent`). Its own protocol, like `SessionHostingControl`; the app reaches it only through
/// the dev host command `dev-input-route`, which a release signature refuses. It changes that session alone: not the
/// engine's other sessions, not the process-wide SPI registry.
public protocol SessionInputRouteControl: BrowserEngine {
    /// Pins `session`'s routes: `route` alone with no fallthrough (nil: the automatic order), and each of `missing` (a
    /// private symbol, as `OFFSTAGE_SPI_DISABLE` names them) treated as missing for its routes. Applies to the session's
    /// tabs now and to the tabs it opens later. A default pin (`nil`, `[]`) restores the engine's own routing.
    func pinInputRoute(_ route: ActionRoute?, treatingAsMissing missing: [String],
                       for session: SessionID) async throws(EngineError) -> InputRoutePin

    /// The session's pin; the default when none was set.
    func inputRoutePin(of session: SessionID) async throws(EngineError) -> InputRoutePin
}
