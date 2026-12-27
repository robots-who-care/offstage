import Foundation

/// The client's `initialize` request and `initialized` notification, kept so a new app instance
/// can be brought to the state the old one was in.
///
/// Claude Code at protocol 2026-07-28 sends neither (every request carries its own context), so
/// there is nothing to replay. At the older handshake revisions a restarted app would otherwise
/// refuse every call as "not initialized", because Claude believes its connection is still open.
struct HandshakeMemory {
    private(set) var initializeFrame: Data?
    private(set) var initializeID: RequestID?
    private(set) var initializedFrame: Data?

    var canReplay: Bool { initializeFrame != nil && initializeID != nil }

    mutating func observe(_ frame: Data, _ info: FrameInfo) {
        switch info.kind {
        case .request(method: "initialize"):
            initializeFrame = frame
            initializeID = info.id
        case .notification(method: "notifications/initialized"):
            initializedFrame = frame
        default:
            break
        }
    }
}
