import Credentials
import Foundation
import HostShell
import OnePasswordCredentials

/// The app's side of the General pane's 1Password group (ofs-o8t): the 1Password accounts in `credentials.json`, read and
/// written with `OnePasswordAccounts` (written through `StateDirectory.write`: atomic, 0600, every key it does not set
/// kept), each account's live state from the provider, and Check through the provider. HostShell imports neither
/// credential module, so the pane gets closures.
///
/// The group talks to the 1Password provider itself, not the selectable one: it sets up 1Password whichever provider a
/// dev hook selected.
@MainActor
enum SettingsPasswordsWiring {
    static func source(provider: OnePasswordProvider, stateDirectory: StateDirectory) -> SettingsPasswordsSource {
        let file = CredentialsConfigFile(stateFolder: stateDirectory.root)
        return SettingsPasswordsSource(
            accounts: { accounts(OnePasswordAccounts.listing(of: file.contents())) },
            saveAccounts: { rows in
                let data = try OnePasswordAccounts.fileData(replacing: rows.map(row(_:)), over: file.contents())
                try stateDirectory.write(data, named: CredentialsConfigFile.fileName)
            },
            state: { account in
                if let status = provider.accountStatuses().first(where: { $0.account.account == account }) { return state(status.state) }
                // An account the provider does not list (the file cannot be used as it is): the provider's own state, but
                // never ready, since no call for this account has succeeded.
                let overall = provider.state()
                return state(overall == .ready ? OnePasswordProvider.noApprovalYet : overall)
            },
            check: { account in
                do throws(CredentialError) {
                    return .listed(items: try await provider.check(account: account).items)
                } catch {
                    return .failed(error.description)
                }
            },
            accountProblem: { OnePasswordAccounts.accountProblem($0) },
            labelProblem: { OnePasswordAccounts.labelProblem($0) })
    }

    static func accounts(_ listing: OnePasswordAccounts.Listing) -> SettingsPasswords.Accounts {
        SettingsPasswords.Accounts(
            rows: listing.rows.map { SettingsPasswords.Account(account: $0.account, label: $0.label, fileIndex: $0.fileIndex) },
            lockedReason: listing.lockedReason)
    }

    static func row(_ account: SettingsPasswords.Account) -> OnePasswordAccounts.Row {
        OnePasswordAccounts.Row(account: account.account, label: account.label, fileIndex: account.fileIndex)
    }

    /// What the pane says for an account no call has succeeded for yet in this run.
    static let notChecked = SettingsPasswords.State(kind: .notChecked, detail: "click Check")

    /// A provider state in the pane's words: not set up, not checked yet (no call has succeeded for the account in this
    /// run), needs approval, ready, locked or unavailable, with the detail.
    static func state(_ state: CredentialProviderState) -> SettingsPasswords.State {
        if state == OnePasswordProvider.noApprovalYet { return notChecked }
        return switch state {
        case .notConfigured(let text): SettingsPasswords.State(kind: .notSetUp, detail: text)
        case .needsApproval(let text): SettingsPasswords.State(kind: .needsApproval, detail: text)
        case .ready: SettingsPasswords.State(kind: .ready)
        case .locked: SettingsPasswords.State(kind: .locked, detail: state.detail)
        case .unavailable(let text): SettingsPasswords.State(kind: .unavailable, detail: text)
        }
    }
}
