import CoreGraphics
import OffstageEngine
import SPIGuard
import Testing
@testable import WebKitEngine

@Suite("Interaction plan", .registryIsolated, .timeLimit(.hangBackstop))
struct InteractionPlanTests {
    private let viewport = CGSize(width: 1280, height: 800)

    private func plan(_ action: PageAction) throws -> [InteractionRequest] {
        try InteractionPlan.make(for: action, viewport: viewport).requests
    }

    @Test("a code is one key per interaction, and a key name stays one key")
    func keySplitting() throws {
        #expect(try Keystrokes.split("123456") == ["1", "2", "3", "4", "5", "6"])
        #expect(try Keystrokes.split("Enter") == ["Enter"])
        #expect(try Keystrokes.split("Entr") == ["E", "n", "t", "r"])
    }

    @Test("a named key goes to WebKit's key press in the spelling it takes (measured, ofs-pn5): Return as Enter, Space as a space, any case; never as its letters")
    func keyPressSpellings() throws {
        let sent: [String: String] = [
            "Enter": "Enter", "Return": "Enter", "Tab": "Tab", "Escape": "Escape", "Backspace": "Backspace", "Delete": "Delete",
            "Space": " ", "ArrowUp": "ArrowUp", "ArrowDown": "ArrowDown", "ArrowLeft": "ArrowLeft", "ArrowRight": "ArrowRight",
        ]
        for (name, spelling) in sent {
            #expect(try Keystrokes.split(name) == [spelling], "\(name)")
            #expect(try Keystrokes.split(name.lowercased()) == [spelling], "\(name) in lower case")
            #expect(try Keystrokes.split(name.uppercased()) == [spelling], "\(name) in upper case")
        }
        #expect(try Keystrokes.split(" ") == [" "], "a space is the Space key's own spelling")
        // Whatever the route: the units keep the name as the press tool spells it (the NSEvent route's key map has them all).
        #expect(try Keystrokes.units("home") == ["Home"] && Keystrokes.units("space") == ["Space"] && Keystrokes.units("Entr") == ["E", "n", "t", "r"])
    }

    @Test("Home, End, PageUp and PageDown, which WebKit's key press would type as their letters, are refused before any key is sent, in any case")
    func liveOnlyKeysRefused() throws {
        #expect(KeyPress.liveOnlyKeys == ["Home", "End", "PageUp", "PageDown"])
        for name in KeyPress.liveOnlyKeys {
            for keys in [name, name.lowercased(), name.uppercased()] {
                #expect(throws: EngineError.invalidRequest(Keystrokes.keyPressCannotSend(name)), "\(keys)") { try Keystrokes.split(keys) }
                #expect(throws: EngineError.invalidRequest(Keystrokes.keyPressCannotSend(name)), "\(keys) planned") {
                    try plan(.press(keys: keys, target: .node("3")))
                }
            }
            #expect(try Keystrokes.units(name) == [name], "the NSEvent route's units keep \(name)")
        }
        #expect(Keystrokes.keyPressCannotSend("Home") == "WebKit's key press has no Home key (it types the name's letters instead), "
            + "so Home needs the NSEvent route, on a tab hosted live")
        // Text that only contains a name is text: typed per character, as before.
        #expect(try Keystrokes.split("Homes") == ["H", "o", "m", "e", "s"] && Keystrokes.split("End!") == ["E", "n", "d", "!"])
    }

    @Test("a character the key press cannot type (outside printable ASCII, a line break aside) is refused before any key is sent")
    func unsupportedKey() throws {
        // Measured on macOS 27.3 (ofs-vhe.11): WebKit's key press refuses every Latin-1 character from U+00A0 and a tab.
        for keys in ["12€4", "café", "ñ", "ß", "a\tb", "\u{A0}"] {
            #expect(throws: EngineError.invalidRequest("unsupported key"), "\(keys)") { try Keystrokes.split(keys) }
        }
        #expect(try Keystrokes.split("a\nb") == ["a", "\n", "b"], "a line break presses Enter")
        #expect(throws: EngineError.invalidRequest("press needs at least one key")) { try Keystrokes.split("") }
    }

    @Test("a per-key fill at a node is one key press per character, the first at the node; text it cannot type is refused")
    func perKeyFillAtNode() throws {
        let requests = try plan(.fill(.node("4"), text: "a1!", replacing: false, entry: .perKey))
        #expect(requests.map(\.action) == [.keyPress, .keyPress, .keyPress])
        #expect(requests.map(\.nodeIdentifier) == ["4", nil, nil] && requests.map(\.text) == ["a", "1", "!"])
        #expect(throws: TextEntryRules.perKeyRefusal) { try plan(.fill(.node("4"), text: "é", replacing: true, entry: .perKey)) }
        #expect(try plan(.fill(.node("4"), text: "é", replacing: true, entry: .pasteStyle)).map(\.action) == [.textInput])
    }

    @Test("a node target adds no focusing click: the first key carries the node, later keys follow focus")
    func pressAtNode() throws {
        let requests = try plan(.press(keys: "123", target: .node("7")))
        #expect(requests.map(\.action) == [.keyPress, .keyPress, .keyPress])
        #expect(requests.map(\.nodeIdentifier) == ["7", nil, nil])
        #expect(requests.map(\.text) == ["1", "2", "3"])
    }

    @Test("a point target is clicked once, then the keys follow")
    func pressAtPoint() throws {
        let requests = try plan(.press(keys: "ab", target: .point(x: 10, y: 20)))
        #expect(requests.map(\.action) == [.click, .keyPress, .keyPress])
        #expect(requests[0].location == CGPoint(x: 10, y: 20))
        #expect(requests.dropFirst().allSatisfy { $0.nodeIdentifier == nil && $0.location == nil })
    }

    @Test("keys with no target go to whatever has focus, with no click")
    func pressAtFocus() throws {
        let requests = try plan(.press(keys: "Tab", target: nil))
        #expect(requests.map(\.action) == [.keyPress])
        #expect(requests[0].nodeIdentifier == nil)
    }

    @Test("fill is one text input by node, with no separate click")
    func fill() throws {
        let requests = try plan(.fill(.node("3"), text: "hello", replacing: true))
        #expect(requests == [InteractionRequest(action: .textInput, nodeIdentifier: "3", text: "hello", replacesAll: true)])
        #expect(throws: EngineError.self) { try plan(.fill(.point(x: 1, y: 1), text: "x", replacing: false)) }
    }

    @Test("select needs a node, and carries the option value as text")
    func select() throws {
        #expect(try plan(.select(.node("9"), value: "b2")) == [InteractionRequest(action: .selectMenuItem, nodeIdentifier: "9", text: "b2")])
        #expect(throws: EngineError.self) { try plan(.select(.point(x: 1, y: 1), value: "b2")) }
    }

    @Test("click, hover and scroll go by point or node; a scroll is one viewport in its direction")
    func pointerActions() throws {
        #expect(try plan(.click(.node("1"))) == [InteractionRequest(action: .click, nodeIdentifier: "1")])
        #expect(try plan(.hover(.point(x: 5, y: 6))) == [InteractionRequest(action: .hover, location: CGPoint(x: 5, y: 6))])
        #expect(try plan(.scroll(.point(x: 5, y: 6), direction: .down))[0].scrollDelta == CGSize(width: 0, height: 800))
        #expect(try plan(.scroll(.node("2"), direction: .left))[0].scrollDelta == CGSize(width: -1280, height: 0))
        #expect(try plan(.scroll(.node("2"), direction: .up))[0].nodeIdentifier == "2")
    }
}

@Suite("Secret action failures", .registryIsolated, .timeLimit(.hangBackstop))
struct SecretActionFailureTests {
    @Test("every engine error reduces to a fixed message with no payload text")
    func fixedMessages() {
        let secret = "hunter2-payload"
        let errors: [EngineError] = [
            .actionFailed(secret), .scriptFailed(secret), .invalidRequest(secret), .capabilityUnavailable(secret),
            .timedOut(operation: secret), .navigationFailed(secret), .unknownTab(TabID(secret)),
        ]
        for error in errors {
            let message = SecretActionFailure.message(for: error)
            #expect(message.hasPrefix("fill failed: "))
            #expect(!message.contains(secret))
        }
        #expect(SecretActionFailure.message(for: .timedOut(operation: "x")) == "fill failed: timed out")
    }
}
