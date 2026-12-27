import AppKit
import WebKit

/// The ways the harness can deliver input to a page.
enum InputRoute: String, CaseIterable {
    /// Synthesized NSEvents through `NSWindow.sendEvent`, window left as it is.
    case nsevent
    /// As `nsevent`, but first `makeKey` and `makeFirstResponder`, as Apple's
    /// WebDriver does. It skips ordering the window front, which would show it.
    case nseventKey = "nsevent-key"
    /// WebKit's text-extraction interaction SPI, `_performInteraction:`.
    case spi
    /// DOM events dispatched from script. Untrusted by definition: the floor.
    case js

    var needsWindow: Bool { self == .nsevent || self == .nseventKey }
}

/// Delivers one kind of input. Each method returns nil on success, or a note
/// saying why the input could not even be sent.
@MainActor
protocol InputDriver {
    func click(_ elementID: String) async -> String?
    func type(_ text: String, into elementID: String) async -> String?
    func hover(_ elementID: String) async -> String?
    /// Clicks `elementID`, then sends `text` one keystroke at a time to
    /// whatever has focus, so a field that moves focus on each key (a
    /// one-time-code box) can follow along.
    func typeKeys(_ text: String, startingAt elementID: String) async -> String?
    /// Picks the option labeled `option` in a `<select>`.
    func select(_ option: String, in elementID: String) async -> String?
}

@MainActor
func makeDriver(for route: InputRoute, webView: WKWebView, window: NSWindow?, probe: PageProbe) -> InputDriver? {
    switch route {
    case .nsevent, .nseventKey:
        guard let window else { return nil }
        return NSEventDriver(webView: webView, window: window, probe: probe, makesKeyFirst: route == .nseventKey)
    case .spi:
        return TextExtractionDriver(webView: webView, probe: probe)
    case .js:
        return ScriptDriver(probe: probe)
    }
}

/// One keystroke: what it types, the unshifted character and the virtual key code.
struct KeyStroke {
    let characters: String
    let unmodified: String
    let keyCode: UInt16
    let modifiers: NSEvent.ModifierFlags

    /// Only the characters the fixture types are mapped: "Hi!" and the digits 1-6.
    static func forCharacter(_ character: Character) -> KeyStroke? {
        switch character {
        case "H": return KeyStroke(characters: "H", unmodified: "h", keyCode: 0x04, modifiers: .shift)
        case "i": return KeyStroke(characters: "i", unmodified: "i", keyCode: 0x22, modifiers: [])
        case "!": return KeyStroke(characters: "!", unmodified: "1", keyCode: 0x12, modifiers: .shift)
        default: return digit(character)
        }
    }

    private static let digitKeyCodes: [Character: UInt16] = [
        "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "5": 0x17, "6": 0x16,
    ]

    private static func digit(_ character: Character) -> KeyStroke? {
        guard let keyCode = digitKeyCodes[character] else { return nil }
        let text = String(character)
        return KeyStroke(characters: text, unmodified: text, keyCode: keyCode, modifiers: [])
    }
}

/// Input as synthesized NSEvents sent straight to our own window.
///
/// `sendEvent` delivers only to this window. Nothing is posted to the system
/// event stream, so this cannot type into the user's other apps.
@MainActor
final class NSEventDriver: InputDriver {
    private let webView: WKWebView
    private let window: NSWindow
    private let probe: PageProbe
    private let makesKeyFirst: Bool
    private var eventNumber = 0

    init(webView: WKWebView, window: NSWindow, probe: PageProbe, makesKeyFirst: Bool) {
        self.webView = webView
        self.window = window
        self.probe = probe
        self.makesKeyFirst = makesKeyFirst
    }

    func click(_ elementID: String) async -> String? {
        guard let point = await windowPoint(for: elementID) else { return "element center unavailable" }
        prepareWindow()
        sendMouse(.leftMouseDown, at: point)
        await pause(milliseconds: 30)
        sendMouse(.leftMouseUp, at: point)
        return nil
    }

    func type(_ text: String, into elementID: String) async -> String? {
        await typeKeys(text, startingAt: elementID)
    }

    /// Key events go to the window's first responder, so focus moves in the
    /// page (one-time-code boxes) are followed without extra work.
    func typeKeys(_ text: String, startingAt elementID: String) async -> String? {
        if let note = await click(elementID) { return note }
        await pause(milliseconds: 150)
        for character in text {
            guard let stroke = KeyStroke.forCharacter(character) else { return "no key code for \(character)" }
            prepareWindow()
            sendKey(stroke, isDown: true)
            sendKey(stroke, isDown: false)
            await pause(milliseconds: 20)
        }
        return nil
    }

    /// Not attempted: clicking a `<select>` opens a native menu with its own
    /// modal tracking loop, which could appear on screen.
    func select(_ option: String, in elementID: String) async -> String? {
        "not attempted: a click would open a native menu"
    }

    func hover(_ elementID: String) async -> String? {
        guard let point = await windowPoint(for: elementID) else { return "element center unavailable" }
        prepareWindow()
        sendMouse(.mouseMoved, at: point)
        return nil
    }

    /// Hover through the `_simulateMouseMove:` SPI instead of `sendEvent`.
    func hoverViaSimulateMouseMove(_ elementID: String) async -> String? {
        let selector = NSSelectorFromString("_simulateMouseMove:")
        guard webView.responds(to: selector) else { return "SPI _simulateMouseMove: missing" }
        guard let point = await windowPoint(for: elementID),
              let event = mouseEvent(.mouseMoved, at: point) else { return "element center unavailable" }
        webView._simulateMouseMove(event)
        return nil
    }

    private func prepareWindow() {
        guard makesKeyFirst else { return }
        window.makeKey()
        window.makeFirstResponder(webView)
    }

    private func windowPoint(for elementID: String) async -> NSPoint? {
        guard let center = await probe.center(of: elementID) else { return nil }
        let viewPoint = webView.isFlipped ? center : NSPoint(x: center.x, y: webView.bounds.height - center.y)
        return webView.convert(viewPoint, to: nil)
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint) -> NSEvent? {
        eventNumber += 1
        return NSEvent.mouseEvent(
            with: type,
            location: point,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: eventNumber,
            clickCount: type == .mouseMoved ? 0 : 1,
            pressure: type == .leftMouseDown ? 1 : 0
        )
    }

    private func sendMouse(_ type: NSEvent.EventType, at point: NSPoint) {
        guard let event = mouseEvent(type, at: point) else { return }
        window.sendEvent(event)
    }

    private func sendKey(_ stroke: KeyStroke, isDown: Bool) {
        guard let event = NSEvent.keyEvent(
            with: isDown ? .keyDown : .keyUp,
            location: .zero,
            modifierFlags: stroke.modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: stroke.characters,
            charactersIgnoringModifiers: stroke.unmodified,
            isARepeat: false,
            keyCode: stroke.keyCode
        ) else { return }
        window.sendEvent(event)
    }
}

/// Input as untrusted DOM events, dispatched from `callAsyncJavaScript`.
@MainActor
final class ScriptDriver: InputDriver {
    private let probe: PageProbe

    init(probe: PageProbe) {
        self.probe = probe
    }

    func click(_ elementID: String) async -> String? {
        note(await probe.run("document.getElementById(id).click(); return true", arguments: ["id": elementID]))
    }

    func type(_ text: String, into elementID: String) async -> String? {
        let body = """
        const field = document.getElementById(id);
        field.focus();
        for (const key of text) {
          field.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true }));
          field.value += key;
          field.dispatchEvent(new InputEvent('input', { data: key, inputType: 'insertText', bubbles: true }));
          field.dispatchEvent(new KeyboardEvent('keyup', { key, bubbles: true }));
        }
        return true
        """
        return note(await probe.run(body, arguments: ["id": elementID, "text": text]))
    }

    func hover(_ elementID: String) async -> String? {
        let body = """
        const target = document.getElementById(id);
        target.dispatchEvent(new MouseEvent('mouseover', { bubbles: true }));
        target.dispatchEvent(new MouseEvent('mouseenter'));
        return true
        """
        return note(await probe.run(body, arguments: ["id": elementID]))
    }

    func typeKeys(_ text: String, startingAt elementID: String) async -> String? {
        let body = """
        document.getElementById(id).focus();
        for (const key of text) {
          const field = document.activeElement;
          field.dispatchEvent(new KeyboardEvent('keydown', { key, bubbles: true }));
          field.value += key;
          field.dispatchEvent(new InputEvent('input', { data: key, inputType: 'insertText', bubbles: true }));
          field.dispatchEvent(new KeyboardEvent('keyup', { key, bubbles: true }));
        }
        return true
        """
        return note(await probe.run(body, arguments: ["id": elementID, "text": text]))
    }

    func select(_ option: String, in elementID: String) async -> String? {
        let body = """
        const menu = document.getElementById(id);
        menu.value = option;
        menu.dispatchEvent(new Event('input', { bubbles: true }));
        menu.dispatchEvent(new Event('change', { bubbles: true }));
        return true
        """
        return note(await probe.run(body, arguments: ["id": elementID, "option": option]))
    }

    private func note(_ outcome: ScriptOutcome) -> String? {
        switch outcome {
        case .value: return nil
        case .failure(let message): return "script failed: \(message)"
        case .timedOut: return "script timed out"
        }
    }
}
