import CoreGraphics
import OffstageEngine
import SPIGuard

/// The SPI interactions one engine action takes, decided before anything is sent, so an action
/// that cannot work (an unsupported key halfway through a code) fails before the page sees any
/// of it.
///
/// What spike 1 and the input actor's own measurements fixed:
/// - `textInput` and `keyPress` by node id focus the node themselves (a click's pointer events
///   for text input, a script focus for keys), so a node target never gets a separate focusing
///   click. A second click is what the old design did, and it is redundant.
/// - A point target has no node to focus, so key presses at a point click it once first.
/// - `keyPress` takes one key per interaction. Only the first key carries the node id: later
///   keys go to whatever has focus, which is how a six-box code advances from box to box.
struct InteractionPlan: Equatable {
    var requests: [InteractionRequest]

    static func make(for action: PageAction, viewport: CGSize) throws(EngineError) -> InteractionPlan {
        switch action {
        case .click(let target): return InteractionPlan(requests: [try request(.click, at: target)])
        case .hover(let target): return InteractionPlan(requests: [try request(.hover, at: target)])
        case .fill(let target, let text, let replacing, .perKey): return InteractionPlan(requests: try perKey(target, text, replacing))
        case .fill(let target, let text, let replacing, _): return InteractionPlan(requests: [try fill(target, text, replacing)])
        case .press(let keys, let target): return InteractionPlan(requests: try press(Keystrokes.split(keys), at: target))
        case .select(let target, let value): return InteractionPlan(requests: [try select(target, value)])
        case .scroll(let target, let direction):
            var request = try request(.scroll, at: target)
            request.scrollDelta = direction.delta(viewport: viewport)
            return InteractionPlan(requests: [request])
        }
    }

    // MARK: Per action

    private static func fill(_ target: ElementTarget, _ text: String, _ replacing: Bool) throws(EngineError) -> InteractionRequest {
        guard case .node(let node) = target else { throw .invalidRequest("fill needs a node from a snapshot, not a point") }
        return InteractionRequest(action: .textInput, nodeIdentifier: node, text: text, replacesAll: replacing)
    }

    /// A per-key fill at a node id (dev tools and tests; a fill at a ref goes through the reader bridge's text entry, which
    /// clears the field, checks the focus between keys and reads the value back): one key press per character, the first at
    /// the node, which WebKit focuses with a script. The keys go where that focus puts the caret; nothing is cleared first, so
    /// `replacing` is not honoured here.
    private static func perKey(_ target: ElementTarget, _ text: String, _ replacing: Bool) throws(EngineError) -> [InteractionRequest] {
        guard case .node(let node) = target else { throw .invalidRequest("fill needs a node from a snapshot, not a point") }
        guard !text.isEmpty else { throw .invalidRequest("a per-key fill needs at least one character") }
        guard TextEntryRules.isTypeablePerKey(text) else { throw TextEntryRules.perKeyRefusal }
        var requests = text.map { InteractionRequest(action: .keyPress, text: String($0)) }
        requests[0].nodeIdentifier = node
        return requests
    }

    private static func select(_ target: ElementTarget, _ value: String) throws(EngineError) -> InteractionRequest {
        guard case .node(let node) = target else { throw .invalidRequest("select needs a node from a snapshot, not a point") }
        return InteractionRequest(action: .selectMenuItem, nodeIdentifier: node, text: value)
    }

    private static func press(_ keys: [String], at target: ElementTarget?) throws(EngineError) -> [InteractionRequest] {
        var requests = keys.map { InteractionRequest(action: .keyPress, text: $0) }
        switch target {
        case nil: break
        case .node(let node)?: requests[0].nodeIdentifier = node
        case .point?: requests.insert(try request(.click, at: target!), at: 0)
        case .ref?: throw unresolvedRef
        case .role?, .text?: throw ElementTarget.unresolvedLocator
        }
        return requests
    }

    private static func request(_ action: InteractionRequest.Action, at target: ElementTarget) throws(EngineError) -> InteractionRequest {
        switch target {
        case .node(let node): InteractionRequest(action: action, nodeIdentifier: node)
        case .point(let x, let y): InteractionRequest(action: action, location: CGPoint(x: x, y: y))
        case .ref: throw unresolvedRef
        case .role, .text: throw ElementTarget.unresolvedLocator
        }
    }

    /// A ref reaches the plan only resolved (`ReaderBridge.perform` turns it into a node or a checked point).
    private static let unresolvedRef = EngineError.invalidRequest("a ref must be resolved against the tab's read before it is planned")
}

/// Splits what to press into single keys: `units` for any route, `split` in the spellings WebKit's key press takes one
/// interaction at a time.
enum Keystrokes {
    /// The one-key units of `keys`, whatever the route. A named key in any case (`KeyPress.namedKey`, the press tool's
    /// grammar) is one unit, as `KeyPress.namedKeys` spells it, never typed as its letters. Anything else is one unit per
    /// character, each a printable ASCII character or a line break, which presses Enter. WebKit's key press types only those
    /// (measured on macOS 27.3, ofs-vhe.11: all 95 from U+0020 to U+007E typed; all 96 Latin-1 characters from U+00A0 to
    /// U+00FF and a tab refused, with nothing typed), and the NSEvent route's key map has no others. Any other character is
    /// refused here, before the first key is sent, so a press never stops halfway.
    static func units(_ keys: String) throws(EngineError) -> [String] {
        guard !keys.isEmpty else { throw .invalidRequest("press needs at least one key") }
        if let named = KeyPress.namedKey(keys) { return [named] }
        let units = keys.map(String.init)
        guard units.allSatisfy({ $0 == "\n" || TextEntryRules.isTypeablePerKey($0) }) else {
            throw .invalidRequest("unsupported key")
        }
        return units
    }

    /// The keys of `keys` as WebKit's key press takes them, one interaction each: `units`, with a named key in its key press
    /// spelling (`KeyPress.keyPressSpellings`: Return is sent as Enter and Space as a space, since WebKit types the letters
    /// of a name it does not know). A named key it has no spelling for (`KeyPress.liveOnlyKeys`: Home, End, PageUp,
    /// PageDown) is refused before anything is sent, so its name is never typed into the page (ofs-pn5). The SPI driver
    /// rules such a press out before this (`SPIInputDriver.unavailability`); this is the last check before WebKit.
    static func split(_ keys: String) throws(EngineError) -> [String] {
        let units = try units(keys)
        guard let named = KeyPress.namedKey(keys) else { return units }
        guard let spelling = KeyPress.keyPressSpelling(for: named) else { throw .invalidRequest(keyPressCannotSend(named)) }
        return [spelling]
    }

    /// Why WebKit's key press cannot press `name`, one of `KeyPress.liveOnlyKeys`: an engine error's text and the SPI
    /// route's reason for ruling the press out.
    static func keyPressCannotSend(_ name: String) -> String {
        "WebKit's key press has no \(name) key (it types the name's letters instead), so \(name) needs the NSEvent route, "
            + "on a tab hosted live"
    }
}

// `KeyChord`, the chord grammar, is in OffstageEngine (`KeyPress.swift`), which the press tool shares (ofs-vhe.20).

extension ScrollDirection {
    /// One viewport in this direction, in points; positive y scrolls down.
    func delta(viewport: CGSize) -> CGSize {
        switch self {
        case .up: CGSize(width: 0, height: -viewport.height)
        case .down: CGSize(width: 0, height: viewport.height)
        case .left: CGSize(width: -viewport.width, height: 0)
        case .right: CGSize(width: viewport.width, height: 0)
        }
    }
}
