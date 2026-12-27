import CoreServices
import Foundation

/// Builds and sends the quit Apple Event that loginwindow sends at a logout, restart or shutdown,
/// to this process only, for the dev hook `dev-quit-reason` (ofs-285.11). A real logout cannot be
/// tested on a Mac someone is using.
///
/// The event is addressed to this process by its pid. Measured on macOS 27.3: the Apple Event
/// Manager still hands it to AppKit's quit handler inside the send, so `applicationShouldTerminate`
/// runs within `send` (the terminate log says so, from `isSending`), in whatever context the send
/// ran; a real logout's event comes from loginwindow through AppKit's event loop instead. Either way
/// AppKit treats it as a session end: with the reason as an attribute it posts
/// `NSWorkspace.willPowerOffNotification` (documented for a logout or power-off) just before it
/// asks the delegate.
/// An Apple Event a process sends to itself needs no Automation consent (tccd logged no request
/// at the send), so nothing appears on screen. Nothing is ever sent to another process.
@MainActor
enum QuitEventSender {
    /// True while `send` runs: a terminate request seen meanwhile was delivered inside the send.
    private(set) static var isSending = false

    /// `kCoreEventClass`/`kAEQuitApplication` for this process, with `reason` in `kAEQuitReason`
    /// (as an attribute or a parameter), or with no reason at all (the control).
    nonisolated static func quitEvent(reason: QuitReason?, placement: QuitEventFacts.Placement = .attribute) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: getpid()),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let reason {
            let value = NSAppleEventDescriptor(enumCode: reason.code)
            switch placement {
            case .attribute: event.setAttribute(value, forKeyword: AEKeyword(kAEQuitReason))
            case .parameter: event.setParam(value, forKeyword: AEKeyword(kAEQuitReason))
            }
        }
        return event
    }

    /// Sends `event` without waiting for a reply.
    static func send(_ event: NSAppleEventDescriptor) throws {
        isSending = true
        defer { isSending = false }
        try event.sendEvent(options: [.noReply, .neverInteract], timeout: 5)
    }
}
