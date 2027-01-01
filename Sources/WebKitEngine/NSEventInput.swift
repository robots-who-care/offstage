import AppKit
import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

// MARK: The driver

/// Trusted input through NSEvents (M5, ofs-5uz.3; docs/architecture.md, "NSEvent input route"): the second route of the
/// input router, between the SPI route and the script route. Offstage builds mouse, key and scroll wheel events and hands
/// them to the live host window of the tab's own web view with `-[NSWindow sendEvent:]` (`NSEventSender`): never the
/// system event stream, never an event tap, never another app's window. The page sees them as trusted input.
///
/// **Where it applies.** Only to a tab hosted live: its web view sits in the session's one window
/// (`NativePopupSuppression.HostWindow`, `SessionWindow`, ofs-ml8.2), parked off every display, transparent and
/// click-through, with the session's other live views (a live page's popups). The window's hit test goes to its frontmost
/// view, so each send brings the target's view to the front first, inside the injection span; a popup that covered its
/// opener then sits behind it. A tab hosted hidden has no window, so the route is ruled out
/// before anything is sent and the automatic mode goes on to the script route. The route never creates, orders in, orders
/// front, reveals or makes key a window for itself, and never makes the app active. The borderless host window can never
/// become key, and a click sent to it lands although WebKit's own `acceptsFirstMouse(for:)` answers no (measured,
/// ofs-5uz.3), so the route needs no override and no web view subclass (the gate's earlier lead, a web view answering
/// yes, was measured in the gate's own host window, which can become key). Keys go to the window's first responder, the
/// web view, which the route sets with no `makeKey`.
///
/// **The injection scope.** Every send runs inside `InjectionScope.injecting`: on the main thread, with the
/// counters' `.injection` attribution for exactly the span, and refused while any session is revealed to the person
/// (then the route is ruled out up front, and a refusal at send time is a route gap).
///
/// **What it does** (`ReaderBridge.performByNSEvent`):
/// - click: at a ref, the point route's checked point (`ReaderBridge.pointer`, with the guard), at a point that point; a
///   mouse-down, a 30 ms hold, a mouse-up. Never on a menu-style `<select>` (a route gap: the script route chooses no
///   option, the select tool does).
/// - press: keys and chords (`Meta+A`, `Shift+ArrowLeft`) through a US-layout key map of the printable ASCII characters
///   and the named keys (`NSEventKeys`), to the focus; at a ref the element is focused from Offstage's private world first
///   (clicked at its checked point when it takes no focus), at a point the point is clicked first. No clipboard or app
///   shortcut (`Meta+C`, `Meta+X`, `Meta+V`, `Meta+Q`, ...). Never while a menu-style `<select>` has the focus. Any other
///   Meta chord reaches only the page and WebKit's key bindings: WebKit hands an unhandled one back to AppKit, where only a
///   main menu or a key window could act on it, and the app has neither (measured, `NSEventInputTests.metaChords`).
/// - fill: at a ref, or a role or text target the tab resolves to a ref before routing, per key (text entry's per-key steps: clear, focus from the private world, the key guard, one key per
///   character with the focus checked before each, the value read back and verified, typed once more on a mismatch when
///   replacing). Printable ASCII only. A paste-style fill, a fixed-form value (date, time, color, range) or a field
///   inside a frame is not this route's: ruled out, or a route gap before anything is typed, so the script route's
///   editing command takes it.
/// - scroll: one scroll wheel event (pixel deltas, one viewport) at the target's point, built from a `CGEvent` that is
///   never posted (`NSEventSender.wheelEvent`).
/// - hover and select: never (route gaps). WebKit treats a mouse move in a window that is not key as a scrollbar update
///   only (`WebPage::mouseEvent`, the focus controller inactive), so no `:hover`, `mouseover` or `mousemove` reaches the
///   page, and nothing public changes that; a select would open a native menu.
struct NSEventInputDriver: InputDriver {
    var route: ActionRoute { .nsevent }

    func unavailability(for action: PageAction, in context: InputRouteContext) -> String? {
        guard context.hostWindow is NativePopupSuppression.HostWindow else { return NSEventInput.windowlessDetail }
        let revealed = InjectionScope.revealedCount
        if revealed > 0 { return InjectionScope.Refusal.sessionRevealed(count: revealed).description }
        switch action {
        case .hover: return NSEventInput.hoverDetail
        case .select: return NSEventInput.selectDetail
        case .fill(let target, let text, _, let entry):
            // A role or text target is resolved to a ref before any route runs (`WebKitTab.perform`), so it reaches the
            // route as a ref (ofs-5uz.25); a node or a point never does.
            switch target {
            case .ref, .role, .text: break
            case .node, .point: return NSEventInput.fillTargetDetail
            }
            if entry == .pasteStyle { return NSEventInput.pasteDetail }
            if entry == .automatic, !TextEntryRules.isTypeablePerKey(text) { return NSEventInput.untypeableDetail }
            return nil
        case .click(let target), .scroll(let target, _):
            if case .node(let node) = target { return NSEventInput.nodeDetail(node) }
            return nil
        case .press(_, let target):
            if case .node(let node)? = target { return NSEventInput.nodeDetail(node) }
            return nil
        }
    }

    func perform(_ action: PageAction, in tab: WebKitTab, sensitivity: ActionSensitivity,
                 redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        try await tab.reader.performByNSEvent(action, sender: NSEventSender(webView: tab.webView), sensitivity: sensitivity,
                                              redact: redact, timeout: timeout)
    }
}

/// The NSEvent route's fixed words: route gaps, refusals and sentences. Never the page's text or a typed value.
@MainActor
enum NSEventInput {
    static let windowlessReason = "the tab is hosted hidden, with no window for NSEvents"
    static let windowlessDetail = "the NSEvent route needs a tab hosted live: NSEvents go to the page's own host window, and a "
        + "tab hosted hidden has none (Offstage makes no window for the route)"
    static let hoverDetail = "the NSEvent route cannot hover: WebKit treats a mouse move in a window that is not key as a "
        + "scrollbar update only, so no :hover, mouseover or mousemove reaches the page, and the host window is never made key"
    static let selectDetail = "the NSEvent route never chooses an option: a click on a <select> would open its native menu"
    static let pasteDetail = "the NSEvent route has no paste-style entry: an NSEvent paste is Command-V through the system "
        + "pasteboard, which Offstage never uses"
    static let untypeableDetail = "the NSEvent route types per key through a US key map, which has only the printable ASCII "
        + "characters (U+0020 to U+007E)"
    static let fillTargetDetail = "the NSEvent route fills only at a ref: text entry focuses and reads back the element by its ref"
    static func nodeDetail(_ node: String) -> String {
        "the NSEvent route acts at refs and points; a WebKit node id (\(node)) is the SPI route's"
    }

    static let menuReason = "the NSEvent route clicks no <select>, whose native menu would open"
    static let menuDetail = "the target is a <select> (or inside one), and an NSEvent click would open its native menu; "
        + "choose the option with select instead"
    static let focusedMenuReason = "the NSEvent route presses no key while a <select> has the focus, which could open its menu"
    static let fixedFormReason = "the NSEvent route types per key, and a date, time, color or range field takes its value whole"
    static let frameReason = "the NSEvent route types per key only into the main frame, where text entry's key guard runs"
    static let unreachableReason = "the NSEvent route needs the private world to focus the element, and it cannot reach it"
    static let frameDetail = "per-key entry on the NSEvent route types only into the main frame, where text entry's key guard "
        + "runs, and the field is inside a frame, so nothing was typed. Fill it paste-style instead"

    /// The scope's refusal as the route gap it is (nothing of this send left).
    static func refused(_ refusal: InjectionScope.Refusal) -> EngineError {
        // A reveal ends when the person closes the window, so its refusal has a gap of its own (ofs-i77).
        let gap: CapabilityGap = if case .sessionRevealed = refusal { .sessionRevealed } else { .notOnRoute(.nsevent) }
        return InputAttempt.routeCannot(.notOnRoute(refusal.description), .capabilityUnavailable(refusal.description, gap: gap))
    }

    /// A route gap found before anything was sent.
    static func gap(_ reason: String, _ detail: String? = nil) -> EngineError {
        InputAttempt.routeCannot(.notOnRoute(reason), .capabilityUnavailable(detail ?? reason, gap: .notOnRoute(.nsevent)))
    }
}

// MARK: Sending

/// Builds Offstage's NSEvents and sends them to the tab's live host window (`-[NSWindow sendEvent:]`), each send inside the
/// injection scope (`InjectionScope.injecting`). Points are in the web view's coordinates (the main frame's viewport,
/// CSS pixels at page zoom 1), as the point route gives them.
@MainActor
final class NSEventSender {
    private let webView: WKWebView
    private static var eventNumber = 0

    /// How long a click holds the button down between its mouse-down and mouse-up, as a person's click does.
    static let clickHold = Duration.milliseconds(30)

    init(webView: WKWebView) {
        self.webView = webView
    }

    /// The window the events go to: the session window holding the tab's view, while every view in it is hidden from the
    /// person. Anything else is a route gap before any span opens: the tab rehosted hidden since the router chose the route
    /// (no window), or the tab or another view of its window revealed to the person (the scope's own refusal, in its words).
    private func hostWindow() throws(EngineError) -> NSWindow {
        guard let window = webView.window as? NativePopupSuppression.HostWindow else {
            throw NSEventInput.gap(NSEventInput.windowlessReason, NSEventInput.windowlessDetail)
        }
        guard NativePopupSuppression.isHidden(webView), NativePopupSuppression.everyWebViewIsHidden(in: window) else {
            throw NSEventInput.refused(.sessionRevealed(count: max(1, InjectionScope.revealedCount)))
        }
        return window
    }

    /// Sends `events` to the host window inside one injection span: the web view brought to the front of the session window
    /// (the window's hit test goes to its frontmost view, ofs-ml8.2) and made first responder first (no `makeKey`: the
    /// window is never key). Counts as sending from the first event on.
    private func send(_ events: @MainActor (NSWindow) throws(EngineError) -> [NSEvent]) throws(EngineError) {
        let window = try hostWindow()
        let built = try events(window)
        do {
            try InjectionScope.injecting {
                SessionWindow.bringToFront(webView)
                if window.firstResponder !== webView { window.makeFirstResponder(webView) }
                InputAttempt.willSend()
                for event in built { window.sendEvent(event) }
            }
        } catch let refusal as InjectionScope.Refusal {
            throw NSEventInput.refused(refusal)
        } catch {
            throw .actionFailed("the NSEvent send failed: \(error)")
        }
    }

    /// A click or a scroll at a point, as the point route or the driver hands it over; the summary in Offstage's words.
    func perform(_ action: PageAction, deadline: ContinuousClock.Instant) async throws(EngineError) -> ActionOutcome {
        switch action {
        case .click(.point(let x, let y)):
            try await click(at: CGPoint(x: x, y: y), deadline: deadline)
            return ActionOutcome(summary: "Clicked at (\(Int(x)), \(Int(y))) with \(ActionRoute.nsevent.summary).")
        case .scroll(.point(let x, let y), let direction):
            try await scroll(at: CGPoint(x: x, y: y), direction: direction, deadline: deadline)
            return ActionOutcome(summary: "Scrolled \(direction.rawValue) one viewport at (\(Int(x)), \(Int(y))) with one scroll wheel "
                + "event, \(ActionRoute.nsevent.summary).")
        case .hover: throw NSEventInput.gap(NSEventInput.hoverDetail)
        default: throw .invalidRequest("the NSEvent route sends only clicks and scrolls at a point")
        }
    }

    // MARK: Click

    /// A left click at `point`: mouse-down, `clickHold`, mouse-up, then the page's turn to handle them.
    func click(at point: CGPoint, deadline: ContinuousClock.Instant) async throws(EngineError) {
        let location = try windowPoint(point)
        try send { window throws(EngineError) in [try mouseEvent(.leftMouseDown, at: location, in: window)] }
        try? await Task.sleep(for: Self.clickHold)
        try send { window throws(EngineError) in [try mouseEvent(.leftMouseUp, at: location, in: window)] }
        await settle(deadline: deadline)
    }

    private func mouseEvent(_ type: NSEvent.EventType, at location: NSPoint, in window: NSWindow) throws(EngineError) -> NSEvent {
        Self.eventNumber += 1
        guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                                             timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: Self.eventNumber, clickCount: 1,
                                             pressure: type == .leftMouseDown ? 1 : 0) else {
            throw .actionFailed("AppKit made no mouse event")
        }
        return event
    }

    // MARK: Keys

    /// One key down and up per stroke, to the first responder (the web view), which hands them to the page's focus; each
    /// stroke handled by the page before the next is sent.
    func press(_ strokes: [KeyStroke], deadline: ContinuousClock.Instant) async throws(EngineError) {
        for stroke in strokes {
            try send { window throws(EngineError) in try keyEvents(for: stroke, in: window) }
            await settle(deadline: deadline)
        }
    }

    /// One key of text entry, handled by the page before this returns, so text entry's focus check and read-back see it.
    func typeKey(_ character: String, deadline: ContinuousClock.Instant) async throws(EngineError) {
        guard character.count == 1, let stroke = NSEventKeys.stroke(for: Character(character)) else {
            throw TextEntryRules.perKeyRefusal
        }
        try send { window throws(EngineError) in try keyEvents(for: stroke, in: window) }
        await settle(deadline: deadline)
    }

    private func keyEvents(for stroke: KeyStroke, in window: NSWindow) throws(EngineError) -> [NSEvent] {
        try [true, false].map { (isDown: Bool) throws(EngineError) -> NSEvent in
            guard let event = NSEvent.keyEvent(with: isDown ? .keyDown : .keyUp, location: .zero, modifierFlags: stroke.modifiers,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, characters: stroke.characters,
                                               charactersIgnoringModifiers: stroke.charactersIgnoringModifiers, isARepeat: false,
                                               keyCode: stroke.keyCode) else {
                throw .actionFailed("AppKit made no key event")
            }
            return event
        }
    }

    // MARK: Scroll

    /// One scroll wheel event of one viewport's pixels in `direction` at `point` (WebKit scrolled 0.8 of it, measured), then
    /// the wait for the page's offset to hold still. Two animation frames go first: a wheel event that arrives before the
    /// page's first rendering update reached WebKit's scrolling tree is dropped without reaching the page (measured on
    /// 27.3 right after a load, ofs-5uz.3: none of four landed with no wait or one frame, every one after two frames).
    func scroll(at point: CGPoint, direction: ScrollDirection, deadline: ContinuousClock.Instant) async throws(EngineError) {
        let location = try windowPoint(point)
        let delta = direction.delta(viewport: webView.bounds.size)
        await renderingUpdates(2, deadline: deadline)
        try send { window throws(EngineError) in [try wheelEvent(delta: delta, at: location, in: window)] }
        await settleScroll(deadline: deadline)
    }

    /// Waits for `count` animation frames of the page, in Offstage's private world, for at most a second. A document that
    /// leaves meanwhile ends the wait at its `pagehide`: its frames stop, and WebKit would otherwise keep the call, and the
    /// page's process in the foreground, open after the second (ofs-zrb).
    private func renderingUpdates(_ count: Int, deadline: ContinuousClock.Instant) async {
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero, !Task.isCancelled else { return }
        let webView = webView
        _ = try? await awaitCallback("animation frames", timeout: min(left, .seconds(1))) { (done: @escaping @Sendable (Bool) -> Void) in
            webView.callAsyncJavaScript(ScriptSourceTap.sent(Self.framesScript), arguments: ["n": count], in: nil, in: WebViewFactory.agentWorld) { _ in done(true) }
        }
    }

    private static let framesScript = """
        return await new Promise(resolve => {
          let left = n;
          const done = value => { removeEventListener('pagehide', hidden); resolve(value); };
          const hidden = event => { if (event.isTrusted) done(false); };
          addEventListener('pagehide', hidden);
          const frame = () => { if (--left <= 0) done(true); else requestAnimationFrame(frame); };
          if (left <= 0) done(true); else requestAnimationFrame(frame);
        });
        """

    /// A continuous scroll wheel event with pixel deltas for the host window. AppKit has no scroll wheel constructor, and a
    /// `CGEventCreateScrollWheelEvent2` event comes back from `NSEvent(cgEvent:)` with no window, its location in screen
    /// coordinates, so the host window's hit test misses (measured, ofs-5uz.3). So a mouse move is made for the host
    /// window, and its `CGEvent`, which carries the window, is copied and retyped as a scroll wheel event: that comes back
    /// as an NSEvent of the host window at the point. The `CGEvent` is never posted.
    private func wheelEvent(delta: CGSize, at location: NSPoint, in window: NSWindow) throws(EngineError) -> NSEvent {
        guard let move = NSEvent.mouseEvent(with: .mouseMoved, location: location, modifierFlags: [],
                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                            context: nil, eventNumber: 0, clickCount: 0, pressure: 0),
              let cgEvent = move.cgEvent?.copy() else {
            throw .actionFailed("AppKit made no event to build the scroll wheel event from")
        }
        // A negative value scrolls toward the bottom or the right. Line deltas a tenth of the pixels, as a trackpad's carry.
        let (dy, dx) = (-delta.height, -delta.width)
        cgEvent.type = .scrollWheel
        cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cgEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
        cgEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx))
        cgEvent.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(dy / 10))
        cgEvent.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(dx / 10))
        cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: dy / 10)
        cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: dx / 10)
        guard let event = NSEvent(cgEvent: cgEvent), event.type == .scrollWheel, event.windowNumber == window.windowNumber else {
            throw .actionFailed("AppKit made no scroll wheel event for the host window")
        }
        return event
    }

    // MARK: Places and waits

    /// `point` in the host window's coordinates; a point outside the web view is refused before anything is sent.
    private func windowPoint(_ point: CGPoint) throws(EngineError) -> NSPoint {
        let bounds = webView.bounds
        guard point.x >= 0, point.y >= 0, point.x < bounds.width, point.y < bounds.height else {
            throw .invalidRequest("the point (\(Int(point.x)), \(Int(point.y))) is outside the page's viewport")
        }
        let viewPoint = webView.isFlipped ? point : NSPoint(x: point.x, y: bounds.height - point.y)
        return webView.convert(viewPoint, to: nil)
    }

    /// The page's turn to handle what was sent: two round trips to the page, 20 ms apart. WebKit hands queued input events
    /// to the page one at a time, each when the page has handled the one before, on the same connection as script calls:
    /// the first round trip comes back after the page handled the first event of a pair (a key's down, a click's down), by
    /// which time WebKit has sent the second, and the second round trip comes back after that one.
    func settle(deadline: ContinuousClock.Instant) async {
        for _ in 0..<2 {
            guard await roundTrip(deadline: deadline) else { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Waits until the main frame's scroll offset holds still for two samples, as the SPI route's scroll does; a scroller
    /// inside the page is covered by the same wait (its wheel scroll is not animated).
    private func settleScroll(deadline: ContinuousClock.Instant) async {
        var previous: [Double]?
        while ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(60))
            let offset = try? await webView.callAsyncJavaScript(ScriptSourceTap.sent("return [scrollX, scrollY]"), arguments: [:], in: nil,
                                                               contentWorld: WebViewFactory.agentWorld) as? [Double]
            if let offset, offset == previous { return }
            previous = offset
        }
    }

    private func roundTrip(deadline: ContinuousClock.Instant) async -> Bool {
        let left = ContinuousClock.now.duration(to: deadline)
        guard left > .zero, !Task.isCancelled else { return false }
        let webView = webView
        let answered = try? await awaitCallback("NSEvent settle", timeout: min(left, .seconds(2))) { (done: @escaping @Sendable (Bool) -> Void) in
            webView.callAsyncJavaScript(ScriptSourceTap.sent("return 1"), arguments: [:], in: nil, in: WebViewFactory.agentWorld) { _ in done(true) }
        }
        return answered == true
    }
}

// MARK: The key map

/// One key of the US layout: its virtual key code, the characters it types, and the modifier flags it is sent with.
struct KeyStroke: Equatable {
    let keyCode: UInt16
    let characters: String
    let charactersIgnoringModifiers: String
    let modifiers: NSEvent.ModifierFlags
}

/// The US-layout key map of the NSEvent route: the 95 printable ASCII characters, all the named keys of
/// `KeyPress.namedKeys` (Home, End, PageUp and PageDown too, which WebKit's key press cannot send; measured, ofs-pn5:
/// each reaches the page as one trusted keydown with its own key and code) and chords of those with modifiers
/// (`KeyChord`). A line break presses Return, as on the SPI route.
enum NSEventKeys {
    /// The strokes of a press: one chord, one named key (in any case), or the characters one by one. `invalidRequest` for
    /// anything the map lacks, and for a clipboard or app shortcut, before the first key is sent.
    static func strokes(for keys: String) throws(EngineError) -> [KeyStroke] {
        if let chord = KeyChord.parse(keys) { return [try stroke(for: chord)] }
        return try Keystrokes.units(keys).map { (unit: String) throws(EngineError) -> KeyStroke in
            if let named = named[unit] { return named }
            guard unit.count == 1, let stroke = stroke(for: Character(unit)) else { throw .invalidRequest("unsupported key") }
            return stroke
        }
    }

    /// The stroke that types `character`, or nil when the map has none.
    static func stroke(for character: Character) -> KeyStroke? {
        if character == "\n" { return named["Enter"] }
        let text = String(character)
        guard let (code, shifted) = printable[character] else { return nil }
        return KeyStroke(keyCode: code, characters: text, charactersIgnoringModifiers: text, modifiers: shifted ? .shift : [])
    }

    /// Shortcuts Offstage never presses: the clipboard's (the page could reach the system pasteboard) and the app's and
    /// window's (a main menu or AppKit could act on Offstage itself). `KeyPress.refusedMetaKeys`, which the press tool checks
    /// too, before anything is sent (ofs-vhe.20).
    static var refusedCommandKeys: Set<String> { KeyPress.refusedMetaKeys }

    static func stroke(for chord: KeyChord) throws(EngineError) -> KeyStroke {
        if let refusal = KeyPress.refusal(for: chord) { throw .invalidRequest(refusal) }
        var flags: NSEvent.ModifierFlags = []
        if chord.modifiers.contains(.meta) { flags.insert(.command) }
        if chord.modifiers.contains(.control) { flags.insert(.control) }
        if chord.modifiers.contains(.alt) { flags.insert(.option) }
        if chord.modifiers.contains(.shift) { flags.insert(.shift) }
        if let named = named[chord.key] {
            return KeyStroke(keyCode: named.keyCode, characters: named.characters, charactersIgnoringModifiers: named.charactersIgnoringModifiers,
                             modifiers: named.modifiers.union(flags))
        }
        guard chord.key.count == 1, let character = chord.key.first else { throw .invalidRequest("unsupported key") }
        // A letter is the key, whatever its case: Shift in the chord makes it upper case.
        let base: Character = character.isLetter ? Character(character.lowercased()) : character
        let typed: Character = character.isLetter && chord.modifiers.contains(.shift) ? Character(base.uppercased()) : base
        guard let plain = stroke(for: typed) else { throw .invalidRequest("unsupported key") }
        flags.formUnion(plain.modifiers)
        var characters = plain.characters
        // Control with a letter types the control character, as AppKit's own key events carry it.
        if chord.modifiers.contains(.control), let ascii = base.asciiValue, base.isLetter {
            characters = String(UnicodeScalar(ascii & 0x1F))
        }
        return KeyStroke(keyCode: plain.keyCode, characters: characters, charactersIgnoringModifiers: plain.charactersIgnoringModifiers,
                         modifiers: flags)
    }

    /// The named keys: key code, the character AppKit's own event carries (a function-key code for the arrows and the
    /// navigation keys) and the flags it comes with.
    static let named: [String: KeyStroke] = {
        func key(_ code: UInt16, _ scalar: Int, _ flags: NSEvent.ModifierFlags = []) -> KeyStroke {
            let text = String(Character(UnicodeScalar(UInt32(scalar))!))
            return KeyStroke(keyCode: code, characters: text, charactersIgnoringModifiers: text, modifiers: flags)
        }
        let arrow: NSEvent.ModifierFlags = [.numericPad, .function]
        return [
            "Enter": key(0x24, 0x0D), "Return": key(0x24, 0x0D), "Tab": key(0x30, 0x09), "Escape": key(0x35, 0x1B),
            "Backspace": key(0x33, 0x7F), "Delete": key(0x75, NSDeleteFunctionKey, .function), "Space": key(0x31, 0x20),
            "ArrowUp": key(0x7E, NSUpArrowFunctionKey, arrow), "ArrowDown": key(0x7D, NSDownArrowFunctionKey, arrow),
            "ArrowLeft": key(0x7B, NSLeftArrowFunctionKey, arrow), "ArrowRight": key(0x7C, NSRightArrowFunctionKey, arrow),
            "Home": key(0x73, NSHomeFunctionKey, .function), "End": key(0x77, NSEndFunctionKey, .function),
            "PageUp": key(0x74, NSPageUpFunctionKey, .function), "PageDown": key(0x79, NSPageDownFunctionKey, .function),
        ]
    }()

    /// The printable ASCII characters: the US layout's virtual key code and whether Shift is down.
    static let printable: [Character: (UInt16, Bool)] = {
        var map: [Character: (UInt16, Bool)] = [:]
        let letters: [(Character, UInt16)] = [
            ("a", 0x00), ("s", 0x01), ("d", 0x02), ("f", 0x03), ("h", 0x04), ("g", 0x05), ("z", 0x06), ("x", 0x07), ("c", 0x08),
            ("v", 0x09), ("b", 0x0B), ("q", 0x0C), ("w", 0x0D), ("e", 0x0E), ("r", 0x0F), ("y", 0x10), ("t", 0x11), ("o", 0x1F),
            ("u", 0x20), ("i", 0x22), ("p", 0x23), ("l", 0x25), ("j", 0x26), ("k", 0x28), ("n", 0x2D), ("m", 0x2E),
        ]
        for (letter, code) in letters {
            map[letter] = (code, false)
            map[Character(letter.uppercased())] = (code, true)
        }
        // Each key with its unshifted and shifted character.
        let keys: [(Character, Character, UInt16)] = [
            ("1", "!", 0x12), ("2", "@", 0x13), ("3", "#", 0x14), ("4", "$", 0x15), ("5", "%", 0x17), ("6", "^", 0x16),
            ("7", "&", 0x1A), ("8", "*", 0x1C), ("9", "(", 0x19), ("0", ")", 0x1D), ("-", "_", 0x1B), ("=", "+", 0x18),
            ("[", "{", 0x21), ("]", "}", 0x1E), ("\\", "|", 0x2A), (";", ":", 0x29), ("'", "\"", 0x27), (",", "<", 0x2B),
            (".", ">", 0x2F), ("/", "?", 0x2C), ("`", "~", 0x32),
        ]
        for (plain, shifted, code) in keys {
            map[plain] = (code, false)
            map[shifted] = (code, true)
        }
        map[" "] = (0x31, false)
        return map
    }()
}
