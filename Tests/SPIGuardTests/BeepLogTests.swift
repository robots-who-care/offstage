import AppKit
@_spi(Check) @testable import SPIGuard
import Testing

/// The suppressed-beep log line (ofs-sv7): its facts are the source, the view and window classes, the first responder,
/// the running action and the key event, and no typed character or printable key code ever appears.
@MainActor
@Suite("Suppressed beep log", .registryIsolated, .timeLimit(.hangBackstop))
struct BeepLogTests {
    init() { _ = NSApplication.shared }

    private func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = [], type: NSEvent.EventType = .keyDown) -> NSEvent? {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)
    }

    @Test("a non-printable key is named by its key code and its modifiers")
    func namedKey() throws {
        let facts = try #require(BeepLog.KeyFacts(key("\r", code: 36, flags: [.shift, .command])))
        #expect(!facts.isPrintable && facts.keyCode == 36)
        #expect(facts.text == "keyDown, key code 36, modifiers shift+command")
        let arrow = try #require(BeepLog.KeyFacts(key("\u{F702}", code: 123, type: .keyUp)))
        #expect(!arrow.isPrintable && arrow.text == "keyUp, key code 123, modifiers none")
    }

    @Test("a printable key is logged as that and nothing else: no character, no key code")
    func printableKey() throws {
        let facts = try #require(BeepLog.KeyFacts(key("q", code: 12)))
        #expect(facts.isPrintable)
        #expect(facts.text == "keyDown, a printable key, modifiers none")
        #expect(!facts.text.contains("12") && !facts.text.contains("q"))
    }

    @Test("a beep the noResponder replacement swallows logs its source, classes, first responder, action and key")
    func swallowedBeepIsLogged() throws {
        _ = AppKitPatches.suppressAlertBeeps()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        let field = NSView(frame: NSRect(x: 0, y: 0, width: 50, height: 20))
        window.contentView?.addSubview(field)
        BeepLog.activity = { "press" }
        defer { BeepLog.activity = nil }
        let before = BeepLog.recentLines.withLock { $0.count }
        let tally = AppKitPatches.suppressedBeepCount
        field.noResponder(for: #selector(NSResponder.keyDown(with:)))
        #expect(AppKitPatches.suppressedBeepCount == tally + 1)
        let lines = BeepLog.recentLines.withLock { Array($0.dropFirst(min(before, $0.count))) }
        let line = try #require(lines.last(where: { $0.contains("noResponderFor") }))
        #expect(line.contains("receiver NSView") && line.contains("window NSWindow (not key)") && line.contains("first responder NSWindow"), "\(line)")
        #expect(line.contains("action press"), "\(line)")
        #expect(line.contains("event not a key event") || line.contains("printable key") || line.contains("key code"), "\(line)")
    }
}
