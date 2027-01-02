import Credentials
import Foundation
import HostShell
import MCPHost
import MCPTools
import OffstageEngine
import OffstageIdentity
import RelayWire
import WebKitEngine

/// The app's agent-owned passkeys (ofs-0y0.19): the shim on in every session, each answered from its profile's storage,
/// with the person's approval, and listed for Settings and `status`.
///
/// - **Per session** (`authenticators`): the engine asks once per new session. A persistent profile's session gets the
///   vault's store for its persistent store identifier, so the profile keeps its passkeys across sessions and relaunches;
///   a non-persistent session (a test harness's, or a profile whose store map cannot be used) gets an in-memory store of
///   its own, dropped with the session.
/// - **Approval**: `PasskeyPersonApproval` over the app's `PersonApprovals`, the session found by its browser in the
///   registry when the page asks; while the person has every session paused, every request is refused unasked.
/// - **Listing**: the vault's sites, each profile named through the store map; counts and dates only.
enum PasskeyWiring {
    /// The app's vault: Offstage's passkey items in the login keychain, keys in the Secure Enclave when the Mac has one,
    /// made and used only while the session's screen is unlocked (`SessionScreenLock`, ofs-ub8). Making it touches nothing.
    /// The items sit behind a marker in the state folder (`MarkedPasskeyItems`), so until the agent has made a passkey on
    /// this Mac, nothing (a page's sign-in, Settings, `status`) queries the Keychain.
    static func appVault(stateFolder: URL) -> PasskeyVault {
        let items = MarkedPasskeyItems(wrapping: KeychainPasskeyItems(service: OffstageIdentity.passkeyKeychainService),
                                       marker: stateFolder.appending(path: markerName))
        return PasskeyVault(items: items, keys: PasskeyKeys.system, screenLock: SessionScreenLock())
    }

    /// The marker's name in the state folder: present once a passkey has been made.
    static let markerName = "passkeys-made"

    /// The vault's name for a persistent store's passkeys.
    static func scope(of identifier: UUID) -> String {
        identifier.uuidString.lowercased()
    }

    /// What the engine asks for each new session (`WebKitEngine.passkeys`).
    static func authenticators(
        vault: PasskeyVault, approvals: any PersonApproving, claudeSession: @escaping @Sendable (SessionID) -> String?,
        isPaused: @escaping @Sendable () -> Bool, log: @escaping @Sendable (String) -> Void = { _ in }
    ) -> @MainActor (SessionID, SessionOptions.Storage) -> PasskeyAuthenticator? {
        { session, storage in
            let store: any PasskeyKeyStore = switch storage {
            case .ephemeral: InMemoryPasskeyKeyStore()
            case .persistent(let identifier): vault.store(scope: scope(of: identifier))
            }
            let approval = PasskeyPersonApproval(approver: approvals, session: { claudeSession(session) }, isPaused: isPaused,
                                                 log: log)
            return PasskeyAuthenticator(store: store, approval: approval, log: log)
        }
    }

    /// Each scope's profile name, from the store map's entries; empty without a map or when it cannot be read.
    static func profileNames(stores: ProfileStoreMap?) -> [String: String] {
        var names: [String: String] = [:]
        for (key, identifier) in stores?.entries() ?? [:] {
            if let identity = ProfileIdentity(storeKey: key) { names[scope(of: identifier)] = identity.shownName }
        }
        return names
    }

    /// The passkeys as `status` reports them: counts per site and profile, or why they could not be listed.
    static func status(of vault: PasskeyVault, names: [String: String]) -> PasskeyStatus {
        do {
            let sites = try vault.sites()
            return PasskeyStatus(total: sites.reduce(0) { $0 + $1.count },
                                 sites: sites.map { PasskeyStatus.Site(site: $0.relyingPartyID, profile: names[$0.scope], passkeys: $0.count) })
        } catch {
            return PasskeyStatus(total: 0, sites: [], problem: String(describing: error))
        }
    }

    /// The General pane's passkeys group: the sites, read again at each refresh, and Remove.
    @MainActor
    static func settingsSource(vault: PasskeyVault, stores: ProfileStoreMap?) -> SettingsPasskeysSource {
        SettingsPasskeysSource(
            sites: {
                vault.reload()
                let names = profileNames(stores: stores)
                do {
                    return SettingsPasskeys.Listing(rows: try vault.sites().map {
                        SettingsPasskeys.Site(site: $0.relyingPartyID, profile: names[$0.scope], count: $0.count, lastUsed: $0.lastUsed,
                                              scope: $0.scope)
                    })
                } catch {
                    return SettingsPasskeys.Listing(rows: [], problem: String(describing: error))
                }
            },
            remove: { site in
                do {
                    return try await vault.removeSite(site.site, scope: site.scope)
                } catch {
                    throw SettingsPasskeyRemoval(reason: String(describing: error))
                }
            })
    }
}

/// Why Settings could not remove a site's passkeys, in words.
struct SettingsPasskeyRemoval: Error, CustomStringConvertible {
    var reason: String
    var description: String { reason }
}
