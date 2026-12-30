import Credentials
import MCPTools

/// The app's credential provider as `AppController` builds it: the selection between the providers this build carries
/// (ofs-57v.3), and, over it, the registration of every value they resolve in the process-wide redaction set (ofs-57v.6).
///
/// Every caller that resolves a value goes through `provider`: the dev credentials probe today, and the secret fill behind
/// `sign_in` and `fill_totp` (ofs-57v.8, .9). The dev hook switches `selectable`, which `provider` forwards to, so a switch
/// changes which provider answers and never skips the registration.
struct AppCredentials: Sendable {
    /// The selection the dev hook switches and status reads.
    let selectable: SelectableCredentialProvider
    /// The provider every resolving caller gets.
    let provider: RegisteringCredentialProvider

    /// `defaultProvider` first, then `alternatives`, each value they resolve registered in `redaction` (the app's
    /// `RedactionSet.shared`) with its spellings before the caller sees it: a password for the life of the
    /// process, a one-time code for its retention (`RegisteringCredentialProvider.oneTimeCodeRetention`).
    init(default defaultProvider: any CredentialProvider, alternatives: [any CredentialProvider], redaction: RedactionSet = .shared) {
        let selectable = SelectableCredentialProvider(default: defaultProvider, alternatives: alternatives)
        self.selectable = selectable
        provider = RegisteringCredentialProvider(selectable) { value, retention in
            redaction.registerResolved(value.revealedString(), keptFor: retention.duration)
        }
    }
}
