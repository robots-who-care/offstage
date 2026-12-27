import Foundation

/// The listing `offstage-mcp --status` prints: the app, its live connections and every Claude
/// session it knows. It carries session ids and project paths, so only peers that pass the
/// code-signing check get it.
struct HostStatus: Codable, Equatable, Sendable {
    var appPID: Int
    var liveConnections: Int
    /// Peers the code-signing check turned away since the app started.
    var refusals: Int
    var sessions: [AttachmentLedger.SessionRecord]

    func jsonString() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
