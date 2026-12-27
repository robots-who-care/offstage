import CoreGraphics
import Foundation
import OffstageEngine
import SPIGuard
import WebKit

/// The NSEvent route's actions (ofs-5uz.3; `NSEventInputDriver` has the route's rules): at a ref, the point route's checked
/// point and guard for clicks and scrolls (`pointer(_:at:nsevents:)`), text entry's per-key steps for fills
/// (`enterTextByNSEvent`) and a focus from Offstage's private world for key presses; at a point, the point. A secret
/// action's errors are reduced to `SecretActionFailure`, as the other routes reduce theirs, and its summary is fixed.
extension ReaderBridge {
    func performByNSEvent(_ action: PageAction, sender: NSEventSender, sensitivity: ActionSensitivity,
                          redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        do {
            return try await runByNSEvent(action, sender: sender, sensitivity: sensitivity, redact: redact, timeout: timeout)
        } catch {
            guard sensitivity == .carriesSecret else { throw Self.redacting(error, redact) }
            throw SecretActionFailure.reduced(error)
        }
    }

    private func runByNSEvent(_ action: PageAction, sender: NSEventSender, sensitivity: ActionSensitivity,
                              redact: @escaping @Sendable (String) -> String, timeout: Duration) async throws(EngineError) -> ActionOutcome {
        let deadline = ContinuousClock.now + timeout
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "NSEvent input") }
            return left
        }
        let secret = sensitivity == .carriesSecret
        switch action {
        case .click(.ref(let ref)):
            return try await pointer(.click, at: ref, sensitivity: sensitivity, redact: redact, timeout: try remaining(), nsevents: sender)
        case .click(.point(let x, let y)):
            if await PickerRefusal.opensMenu(at: CGPoint(x: x, y: y), in: webView) {
                throw NSEventInput.gap(NSEventInput.menuReason, NSEventInput.menuDetail)
            }
            return try await sender.perform(action, deadline: deadline)
        case .scroll(.ref(let ref), let direction):
            return try await pointer(.scroll, at: ref, direction: direction, sensitivity: sensitivity, redact: redact,
                                     timeout: try remaining(), nsevents: sender)
        case .scroll(.point, _):
            return try await sender.perform(action, deadline: deadline)
        case .fill(.ref(let ref), let text, let replacing, let entry):
            return try await enterTextByNSEvent(ref, text: text, replacing: replacing, mode: entry, sensitivity: sensitivity,
                                                redact: redact, timeout: try remaining(), sender: sender)
        case .press(let keys, let target):
            let strokes = try NSEventKeys.strokes(for: keys)
            switch target {
            case nil: break
            case .point(let x, let y)?:
                if await PickerRefusal.opensMenu(at: CGPoint(x: x, y: y), in: webView) {
                    throw NSEventInput.gap(NSEventInput.menuReason, NSEventInput.menuDetail)
                }
                try await sender.click(at: CGPoint(x: x, y: y), deadline: deadline)
            case .ref(let ref)?:
                try await focusForKeys(ref, sender: sender, sensitivity: sensitivity, redact: redact, deadline: deadline)
            case .node?, .role?, .text?:
                throw .invalidRequest("the NSEvent route presses keys at a ref, a point or the focus")
            }
            // A key on a focused menu-style select (Space, an arrow) can open its menu.
            if await PickerRefusal.focusIsOnMenu(in: webView) {
                throw NSEventInput.gap(NSEventInput.focusedMenuReason)
            }
            try await sender.press(strokes, deadline: deadline)
            if secret { return ActionOutcome(summary: ActionOutcome.filledSummary) }
            let named = KeyChord.parse(keys) != nil || Keystrokes.namedKeys.contains(keys)
            let what = named ? "Pressed \(keys)" : "Typed \(strokes.count) key\(strokes.count == 1 ? "" : "s")"
            return ActionOutcome(summary: redact("\(what) with \(ActionRoute.nsevent.summary)."))
        case .hover:
            throw NSEventInput.gap(NSEventInput.hoverDetail)
        case .select:
            throw NSEventInput.gap(NSEventInput.selectDetail)
        default:
            throw .invalidRequest("the NSEvent route acts at refs and points")
        }
    }

    /// Moves the focus to the ref's element for a key press: from Offstage's private world, with no click and the caret
    /// left where it is; an element that takes no focus that way is clicked at its checked point instead, as the SPI route
    /// clicks a ref with no node id before its keys.
    private func focusForKeys(_ ref: String, sender: NSEventSender, sensitivity: ActionSensitivity,
                              redact: @escaping @Sendable (String) -> String, deadline: ContinuousClock.Instant) async throws(EngineError) {
        func remaining() throws(EngineError) -> Duration {
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw .timedOut(operation: "NSEvent input") }
            return left
        }
        let target = try await resolve(ref, timeout: try remaining())
        if let scriptRef = target.scriptRef, let frame = target.frame {
            let reply = try await callInFrame(TextEntryScript.expression("focus(ref, caret)"), ["ref": scriptRef, "caret": "keep"],
                                              frame: frame, ref: ref, timeout: try remaining())
            guard let object = reply as? [String: Any] else { throw .scriptFailed("the text entry script returned nothing") }
            try Self.throwIfStale(object, ref: ref)
            if object["focused"] as? Bool == true { return }
        }
        _ = try await pointer(.click, at: ref, sensitivity: sensitivity, redact: redact, timeout: try remaining(), nsevents: sender)
    }
}
