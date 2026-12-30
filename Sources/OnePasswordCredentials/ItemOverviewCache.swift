import Credentials
import Synchronization

/// An item as the overview cache keeps it (ofs-57v.4): its id, its title, and its websites with their autofill rules.
/// Nothing else: there is no field for a password, a one-time code or its secret, a username or any other field value,
/// and every stored property is a plain string or the autofill rule, so the cache cannot hold a secret by construction
/// (OnePasswordProviderTests reads the stored properties).
struct CachedItemOverview: Equatable, Sendable {
    /// The provider's id for the item (`<vault>.<item>`).
    let id: CredentialItemID
    let title: String
    /// The websites as the item stores them, with the autofill rule the provider read for each.
    let websites: [CredentialWebsite]
}

/// The 1Password provider's copy of the last item list (ofs-57v.4; docs/feasibility.md section 5: neither the SDK nor
/// 1Password searches by URL, so the provider lists the items and matches them itself). It lets the candidates for the
/// next page skip a list call, which reaches 1Password and takes about a second.
///
/// - It keeps only `CachedItemOverview`s: ids, titles, website URLs and autofill rules, never a secret or a field value.
///   Usernames and whether an item has a one-time code are read per item, uncached; passwords and codes are read at
///   each fill and never kept.
/// - A list serves only the client that listed it, while that client is approved and in use (`SharedClient` reports it
///   `ready`), and only for `lifetime` after it was listed. A retired client, a lapsed approval or a locked Mac (the
///   provider clears the cache when it finds the Mac locked) means the next candidates list again.
/// - It narrows nothing that matters for binding: every fill and code re-reads the item's websites from 1Password and
///   matches them again, so a stale list can only offer a candidate that the fill then refuses.
final class ItemOverviewCache: Sendable {
    private struct Entry {
        var overviews: [CachedItemOverview]
        var client: UInt64
        var listedAt: Duration
    }

    /// How long a list serves after it was listed.
    let lifetime: Duration
    private let clock: any CredentialClock
    private let entry = Mutex<Entry?>(nil)

    init(lifetime: Duration, clock: any CredentialClock) {
        self.lifetime = lifetime
        self.clock = clock
    }

    /// Whether a list younger than `lifetime` is kept, whichever client listed it.
    var hasFreshList: Bool {
        let now = clock.now()
        return entry.withLock { entry in entry.map { now - $0.listedAt < lifetime } ?? false }
    }

    /// The list `client` made within `lifetime`; nil when there is none, it is older, or another client listed it.
    func overviews(listedBy client: UInt64) -> [CachedItemOverview]? {
        let now = clock.now()
        return entry.withLock { entry in
            guard let kept = entry, kept.client == client, now - kept.listedAt < lifetime else { return nil }
            return kept.overviews
        }
    }

    /// Keeps a list `client` just made, replacing the one kept before.
    func store(_ overviews: [CachedItemOverview], listedBy client: UInt64) {
        let now = clock.now()
        entry.withLock { $0 = Entry(overviews: overviews, client: client, listedAt: now) }
    }

    /// Drops the kept list.
    func clear() {
        entry.withLock { $0 = nil }
    }
}
