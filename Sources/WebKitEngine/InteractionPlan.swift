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

/// Splits what to press into the single keys WebKit takes one interaction at a time.
enum Keystrokes {
    /// Key names WebKit's key press understands as one key. A string equal to one of these is a
    /// single key press; anything else is typed character by character.
    static let namedKeys: Set<String> = [
        "Enter", "Return", "Tab", "Escape", "Backspace", "Delete", "Space",
        "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown",
    ]

    /// The one-key units of `keys`. WebKit's key press types only the printable ASCII characters (measured on macOS 27.3,
    /// ofs-vhe.11: all 95 from U+0020 to U+007E typed; all 96 Latin-1 characters from U+00A0 to U+00FF and a tab refused, with
    /// nothing typed) and a line break, which it presses as Enter. Any other character is refused here, before the first key
    /// is sent, so a press never stops halfway.
    static func split(_ keys: String) throws(EngineError) -> [String] {
        guard !keys.isEmpty else { throw .invalidRequest("press needs at least one key") }
        if namedKeys.contains(keys) { return [keys] }
        let units = keys.map(String.init)
        guard units.allSatisfy({ $0 == "\n" || TextEntryRules.isTypeablePerKey($0) }) else {
            throw .invalidRequest("unsupported key")
        }
        return units
    }
}

/// A key with modifiers, as the press tool takes it (`Meta+A`, `Shift+ArrowLeft`, `Control+Shift+Z`): one or more
/// modifiers, each followed by `+`, then one key, a named key (`Keystrokes.namedKeys`) or one printable ASCII character.
/// Modifier names: Meta, Command, Cmd; Control, Ctrl; Alt, Option; Shift, in any case. Only the NSEvent route presses a
/// chord (ofs-5uz.3): WebKit's key press takes no modifier keys, so the SPI route rules a chord out before anything is sent.
struct KeyChord: Equatable {
    enum Modifier: Hashable {
        case meta, control, alt, shift
    }

    let modifiers: Set<Modifier>
    /// A named key, or one printable ASCII character as given.
    let key: String

    /// The chord `keys` spells, or nil when it is no chord (plain text or a lone named key).
    static func parse(_ keys: String) -> KeyChord? {
        var parts = keys.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // A trailing "++" is the plus key itself.
        if keys.hasSuffix("++") {
            parts.removeLast(2)
            parts.append("+")
        }
        guard parts.count >= 2, let key = parts.last else { return nil }
        var modifiers: Set<Modifier> = []
        for name in parts.dropLast() {
            guard let modifier = modifier(named: name) else { return nil }
            modifiers.insert(modifier)
        }
        if let named = Keystrokes.namedKeys.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) {
            return KeyChord(modifiers: modifiers, key: named)
        }
        guard key.count == 1, TextEntryRules.isTypeablePerKey(key), key != " " else { return nil }
        return KeyChord(modifiers: modifiers, key: key)
    }

    private static func modifier(named name: String) -> Modifier? {
        switch name.lowercased() {
        case "meta", "command", "cmd": .meta
        case "control", "ctrl": .control
        case "alt", "option": .alt
        case "shift": .shift
        default: nil
        }
    }
}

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
