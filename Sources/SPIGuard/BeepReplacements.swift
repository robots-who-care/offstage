import AppKit
import ObjectiveC

/// A window Offstage keeps from becoming key: its parked host window (`NativePopupSuppression.HostWindow`).
/// AppKit delivers key events only to the key window, so a key WebKit re-sends for such a window
/// while it is not key would only beep; `AppKitPatches.suppressAlertBeeps()` drops it
/// (`replaceWindowlessKeySend`).
public protocol SilentKeyWindow: NSWindow {}

/// The AppKit methods `AppKitPatches.suppressAlertBeeps()` replaces. Each replacement keeps the
/// original behavior except the call to `NSBeep`.
extension AppKitPatches {
    /// Counts one swallowed beep, and credits the web view that contains `receiver`, if any.
    nonisolated static func countSuppressedBeep(receiver: AnyObject?, source: BeepLog.Source) {
        suppressedBeepTally.withLock { $0 += 1 }
        BeepLog.record(source: source, receiver: receiver)
        if let receiver { BeepAttribution.record(receiver: receiver) }
    }

    /// `noResponderFor:` is the end of the responder chain for a key event nothing handled.
    static func replaceNoResponderFor() -> [String] {
        let selector = #selector(NSResponder.noResponder(for:))
        let silent: @convention(block) (AnyObject, Selector) -> Void = { receiver, _ in
            countSuppressedBeep(receiver: receiver, source: .noResponder)
        }
        let implementation = imp_implementationWithBlock(silent)
        return [NSResponder.self, NSView.self, NSWindow.self, NSApplication.self].compactMap { cls in
            replace(selector, on: cls, with: implementation)
        }
    }

    /// `doCommandBySelector:` asks the responder chain to perform a command, and beeps when no
    /// responder does. The replacement asks the same chain and swallows the beep.
    static func replaceDoCommand() -> [String] {
        let selector = #selector(NSResponder.doCommand(by:))
        let performOrSwallow: @convention(block) (AnyObject, Selector) -> Void = { receiver, command in
            guard let responder = receiver as? NSResponder, !responder.tryToPerform(command, with: nil) else { return }
            countSuppressedBeep(receiver: receiver, source: .doCommand)
        }
        return [replace(selector, on: NSResponder.self, with: imp_implementationWithBlock(performOrSwallow))].compactMap { $0 }
    }

    /// `interpretKeyEvents:` runs key events through the text input system, which beeps for a
    /// view that cannot take text. Receivers that are text input clients keep the original.
    static func replaceInterpretKeyEvents() -> [String] {
        let selector = #selector(NSResponder.interpretKeyEvents(_:))
        guard definesOwnMethod(NSResponder.self, selector), let method = class_getInstanceMethod(NSResponder.self, selector) else {
            return []
        }
        typealias Original = @convention(c) (AnyObject, Selector, [NSEvent]) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let skipUnlessTextClient: @convention(block) (AnyObject, [NSEvent]) -> Void = { receiver, events in
            guard receiver is NSTextInputClient else { return countSuppressedBeep(receiver: receiver, source: .interpretKeys) }
            original(receiver, selector, events)
        }
        return [replace(selector, on: NSResponder.self, with: imp_implementationWithBlock(skipUnlessTextClient))].compactMap { $0 }
    }

    /// A key event reaches `-[NSApplication sendEvent:]` when WebKit re-sends a key its page left
    /// unhandled. AppKit delivers a key event to the key window, so one for a window that is not
    /// key has nowhere to go and the original only beeps. Two such cases are dropped and counted:
    /// a key with no window (a windowless view's), and a key for a `SilentKeyWindow` that is not
    /// key, which is Offstage's parked host window (an unbound chord such as Meta+S through the
    /// NSEvent route, `NSEventInputTests.metaChords`); the second is credited to the window's first
    /// responder. Every other event goes through unchanged: any key for the key window (a window the
    /// person made key, where `noResponderFor:` swallows a beep), and keys for other windows (menu
    /// tracking, panels), whose delivery this does not try to judge.
    static func replaceWindowlessKeySend() -> [String] {
        let selector = #selector(NSApplication.sendEvent(_:))
        guard definesOwnMethod(NSApplication.self, selector), let method = class_getInstanceMethod(NSApplication.self, selector) else {
            return []
        }
        typealias Original = @convention(c) (AnyObject, Selector, NSEvent) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
        let dropUndeliverableKeys: @convention(block) (AnyObject, NSEvent) -> Void = { application, event in
            guard event.type == .keyDown || event.type == .keyUp else { return original(application, selector, event) }
            guard event.windowNumber != 0 else { return countSuppressedBeep(receiver: event.window ?? application, source: .windowlessKey) }
            guard let window = event.window, window is SilentKeyWindow, !window.isKeyWindow else {
                return original(application, selector, event)
            }
            countSuppressedBeep(receiver: window.firstResponder, source: .silentWindowKey)
        }
        return [replace(selector, on: NSApplication.self, with: imp_implementationWithBlock(dropUndeliverableKeys))].compactMap { $0 }
    }

    /// Replaces `selector` on `cls` when the class defines its own copy; returns "Class.selector".
    private static func replace(_ selector: Selector, on cls: AnyClass, with implementation: IMP) -> String? {
        guard definesOwnMethod(cls, selector), let method = class_getInstanceMethod(cls, selector) else { return nil }
        method_setImplementation(method, implementation)
        return "\(cls).\(selector)"
    }
}
