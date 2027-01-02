import Foundation
import History
import HostShell
import MCPTools

/// The app's history store (ofs-5mq.6): `history.sqlite` in the state folder, opened and migrated at launch on the
/// store's own queue, closed at quit. Only the app itself makes one; the report runs never open the file.
enum HistoryWiring {
    /// How long the quit waits for the store's last write and close; the file is safe without it (WAL).
    static let closeBudget: Duration = .milliseconds(500)

    /// The store over `stateFolder`, redacting as every tool reply does: each value the credential provider resolved,
    /// then token parameters and fields by name.
    static func store(stateFolder: URL) -> HistoryStore {
        HistoryStore(
            folder: stateFolder,
            redaction: HistoryRedaction { TokenRedactor.redact(RedactionSet.shared.redact($0)) },
            log: { HostLog.history.notice("\($0, privacy: .public)") })
    }
}
