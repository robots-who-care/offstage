import AppKit

/// Whether VoiceOver is running, and a way to hear when that changes (ofs-t1w). The status menu builds its last items from
/// it: with VoiceOver running, the plain Settings… and Quit Offstage items; otherwise the icon row. A seam, so the tests
/// cover both states without VoiceOver and without the system's setting.
@MainActor
public protocol VoiceOverMonitoring: AnyObject {
    /// Whether VoiceOver is running now.
    var isRunning: Bool { get }
    /// Calls `handler`, on the main actor, with the new state each time it changes. One handler: a later call replaces it.
    func onChange(_ handler: @escaping @MainActor (Bool) -> Void)
}

/// The system's answer: `NSWorkspace.isVoiceOverEnabled`, observed through key-value observing, which the property
/// documents.
@MainActor
public final class SystemVoiceOverMonitor: VoiceOverMonitoring {
    private var observation: NSKeyValueObservation?
    private let workspace: NSWorkspace

    public init(workspace: NSWorkspace = .shared) {
        self.workspace = workspace
    }

    public var isRunning: Bool { workspace.isVoiceOverEnabled }

    public func onChange(_ handler: @escaping @MainActor (Bool) -> Void) {
        observation = workspace.observe(\.isVoiceOverEnabled, options: [.new]) { workspace, _ in
            // The change may be announced on any thread; the menu is the main actor's.
            let running = workspace.isVoiceOverEnabled
            DispatchQueue.main.async { MainActor.assumeIsolated { handler(running) } }
        }
    }
}

/// A monitor the caller sets by hand: for the tests, and for a run with no accessibility state to read.
@MainActor
public final class ManualVoiceOverMonitor: VoiceOverMonitoring {
    private var handler: (@MainActor (Bool) -> Void)?
    public private(set) var isRunning: Bool

    public init(isRunning: Bool = false) {
        self.isRunning = isRunning
    }

    public func onChange(_ handler: @escaping @MainActor (Bool) -> Void) {
        self.handler = handler
    }

    /// Sets the state and tells the handler when it changed.
    public func set(_ running: Bool) {
        guard running != isRunning else { return }
        isRunning = running
        handler?(running)
    }
}

/// An assistive technology other than VoiceOver that moves through the status menu's items and presses them through
/// AppKit's own elements (ofs-l9d). While any is on, the menu's card draws as plain rows, as it does under VoiceOver.
public enum AssistiveTechnology: String, Sendable, CaseIterable {
    case switchControl = "switch_control"
    case voiceControl = "voice_control"
    case fullKeyboardAccess = "full_keyboard_access"
}

/// Which of those assistive technologies are on, and a way to hear a change the system announces (ofs-l9d). A seam, so
/// the tests cover each without the system's settings.
@MainActor
public protocol AssistiveTechnologyMonitoring: AnyObject {
    /// The ones on now. The menu reads it each time it builds its items and each time it opens.
    var running: Set<AssistiveTechnology> { get }
    /// Calls `handler`, on the main actor, when a change is announced. One handler: a later call replaces it.
    func onChange(_ handler: @escaping @MainActor () -> Void)
}

/// The system's answer. Switch Control is `NSWorkspace.isSwitchControlEnabled`, observed through key-value observing,
/// which the property documents. Voice Control and the Accessibility pane's Full Keyboard Access have no public property
/// (`NSApplication.isFullKeyboardAccessEnabled` is the Keyboard pane's keyboard navigation, a different setting), so they
/// are read from the switches the Accessibility pane stores (`CommandAndControlEnabled` and `FullKeyboardAccessEnabled`
/// in `com.apple.Accessibility`) each time the menu opens; a switch that is missing or cannot be read counts as off, and
/// no change of either is announced.
@MainActor
public final class SystemAssistiveTechnologyMonitor: AssistiveTechnologyMonitoring {
    nonisolated static let preferencesDomain = "com.apple.Accessibility"
    nonisolated static let voiceControlKey = "CommandAndControlEnabled"
    nonisolated static let fullKeyboardAccessKey = "FullKeyboardAccessEnabled"

    private var observation: NSKeyValueObservation?
    private let workspace: NSWorkspace
    private let preference: (String) -> Bool

    /// - Parameter preference: reads one of the Accessibility pane's switches; the tests pass their own.
    public init(workspace: NSWorkspace = .shared, preference: @escaping (String) -> Bool = SystemAssistiveTechnologyMonitor.accessibilitySwitch) {
        self.workspace = workspace
        self.preference = preference
    }

    public var running: Set<AssistiveTechnology> {
        var on: Set<AssistiveTechnology> = []
        if workspace.isSwitchControlEnabled { on.insert(.switchControl) }
        if preference(Self.voiceControlKey) { on.insert(.voiceControl) }
        if preference(Self.fullKeyboardAccessKey) { on.insert(.fullKeyboardAccess) }
        return on
    }

    public func onChange(_ handler: @escaping @MainActor () -> Void) {
        observation = workspace.observe(\.isSwitchControlEnabled, options: [.new]) { _, _ in
            // The change may be announced on any thread; the menu is the main actor's.
            DispatchQueue.main.async { MainActor.assumeIsolated { handler() } }
        }
    }

    /// One of the Accessibility pane's switches, read fresh: true only for a stored true.
    public nonisolated static func accessibilitySwitch(_ key: String) -> Bool {
        let domain = preferencesDomain as CFString
        _ = CFPreferencesAppSynchronize(domain)
        return (CFPreferencesCopyAppValue(key as CFString, domain) as? NSNumber)?.boolValue ?? false
    }
}

/// A monitor the caller sets by hand: for the tests, and for a run with no accessibility state to read.
@MainActor
public final class ManualAssistiveTechnologyMonitor: AssistiveTechnologyMonitoring {
    private var handler: (@MainActor () -> Void)?
    public private(set) var running: Set<AssistiveTechnology>

    public init(running: Set<AssistiveTechnology> = []) {
        self.running = running
    }

    public func onChange(_ handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    /// Sets the state and tells the handler when it changed.
    public func set(_ running: Set<AssistiveTechnology>) {
        guard running != self.running else { return }
        self.running = running
        handler?()
    }
}
