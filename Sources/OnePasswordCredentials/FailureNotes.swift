import Credentials
import Synchronization

/// The scrubbed details of the provider's recent `failed` errors (ofs-cel): what the bridge said about each failure
/// without its text (`BridgeFailure.scrubbedDetail`), kept by error so `OnePasswordProvider.scrubbedDetail(of:)` can
/// describe an error after it was thrown, for the credentials log and the dev probe. Each note also carries the key of
/// the account it came from (its token, never its name), so two accounts that failed with the same text keep their own
/// details. Holds the last `capacity` notes; the newest matching note wins. Never holds an error's text beyond the error
/// value itself.
final class FailureNotes: Sendable {
    static let capacity = 16

    private struct Note {
        let error: CredentialError
        let key: String
        let detail: String
    }

    private let notes = Mutex<[Note]>([])

    func record(_ error: CredentialError, detail: String, key: String = "") {
        notes.withLock { notes in
            notes.append(Note(error: error, key: key, detail: detail))
            if notes.count > Self.capacity { notes.removeFirst(notes.count - Self.capacity) }
        }
    }

    /// The newest note for `error` (from the account `key` names, when given), or nil.
    func detail(of error: CredentialError, key: String? = nil) -> String? {
        notes.withLock { notes in notes.last { $0.error == error && (key == nil || $0.key == key) }?.detail }
    }
}
