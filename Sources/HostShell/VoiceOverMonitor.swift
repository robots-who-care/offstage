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
