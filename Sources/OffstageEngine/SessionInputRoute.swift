/// One session's input route pin (ofs-5uz.3): the route its actions take, with no fallthrough, and the private symbols
/// treated as missing for its routes. Nil route: the automatic order (SPI, NSEvent, script). `faults` are dev-only
/// injected faults (`InputFault`, ofs-57v.10), none by default.
public struct InputRoutePin: Sendable, Equatable {
    public let route: ActionRoute?
    public let missing: [String]
    public let faults: [InputFault]

    public init(route: ActionRoute?, missing: [String], faults: [InputFault] = []) {
        self.route = route
        self.missing = missing
        self.faults = faults
    }

    /// The automatic order with the engine's own capability record and no fault: no pin.
    public var isDefault: Bool { route == nil && missing.isEmpty && faults.isEmpty }
}

/// A fault a dev pin injects into one session's input (ofs-57v.10), so an end-to-end case can make a hazard happen on
/// purpose and show that nothing of a secret escapes. Set only through the dev host command `dev-input-route`, which a
/// release signature refuses; a session without the pin never has one.
public enum InputFault: String, Sendable, Equatable, CaseIterable {
    /// Per-key entry on the SPI route sends its whole text as one key press instead of one press per character. WebKit
    /// takes a text that is no key name by typing each character, and its summary then quotes the text ("'…' is not a
    /// valid key, but we successfully fell back to typing each character in the string separately"): a secret's per-key
    /// entry (a fill_totp code, a password's per-key retry) puts the secret into WebKit's summary, which must still reach
    /// no reply and no log.
    case wholeTextKeyPress = "whole-text-key-press"
}

/// A dev-only control (ofs-5uz.3): pins one session's input route, so an end-to-end run can drive one route alone
/// (`harness/e2e.zsh --route nsevent`). Its own protocol, like `SessionHostingControl`; the app reaches it only through
/// the dev host command `dev-input-route`, which a release signature refuses. It changes that session alone: not the
/// engine's other sessions, not the process-wide SPI registry.
public protocol SessionInputRouteControl: BrowserEngine {
    /// Pins `session`'s routes: `route` alone with no fallthrough (nil: the automatic order), each of `missing` (a
    /// private symbol, as `OFFSTAGE_SPI_DISABLE` names them) treated as missing for its routes, and each of `faults`
    /// injected into its input (ofs-57v.10). Applies to the session's tabs now and to the tabs it opens later. A default
    /// pin (`nil`, `[]`, `[]`) restores the engine's own routing.
    func pinInputRoute(_ route: ActionRoute?, treatingAsMissing missing: [String], faults: [InputFault],
                       for session: SessionID) async throws(EngineError) -> InputRoutePin

    /// The session's pin; the default when none was set.
    func inputRoutePin(of session: SessionID) async throws(EngineError) -> InputRoutePin
}

extension SessionInputRouteControl {
    /// Pins `session`'s routes with no fault.
    public func pinInputRoute(_ route: ActionRoute?, treatingAsMissing missing: [String],
                              for session: SessionID) async throws(EngineError) -> InputRoutePin {
        try await pinInputRoute(route, treatingAsMissing: missing, faults: [], for: session)
    }
}
