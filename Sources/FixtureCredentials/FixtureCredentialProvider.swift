import Credentials
import Foundation

/// The fixture credential provider (ofs-57v.3): deterministic test items from `harness/fixtures/creds.json`, so the
/// credentials suite and harness/leaks.zsh run unattended, with no password manager behind them and nothing to approve.
///
/// - **Dev builds only.** The module is linked into the app only with the package trait `DevFixtureProvider`, which
///   scripts/swiftpm.zsh (the dev build and the tests) enables and the Homebrew formula's plain `swift build` does
///   not; scripts/check-no-fixture-provider.zsh builds that configuration and fails if this type's name or the file's
///   marker is in it. In a dev build the app starts with 1Password and switches only through the dev hook
///   `offstage-mcp --dev-credential-provider fixture` (Apple Development signatures only).
/// - **The file** is read again on every call, like `credentials.json`, from the checkout the build was compiled in
///   (`defaultFixtureURL`). It must carry `marker`, and every website must be on this Mac (`FixtureFile`), so the
///   provider can serve nothing but test data for loopback pages.
/// - **Matching** is the real provider's: the same `OriginMatching` (`RegistrableDomainMatcher` by default), so an
///   http frame off this Mac is refused before anything is read, a frame whose host or port no item names gets no
///   candidate (loopback hosts have no registrable domain, so the matcher compares them exactly), and a fill or a code
///   is refused with `originMismatch` when the item does not match the frame. The one difference is the fixture's `*`
///   port, which takes the frame's port (`FixtureFile.Website.matchable(for:)`).
/// - **One-time codes** are RFC 6238 codes from the item's secret at the injected clock's `currentDate()`.
/// - **State** is `ready` whenever the file can be used, `unavailable` with the reason otherwise. The screen lock is
///   not checked: nothing here waits on another app, and unattended runs often happen on a locked screen.
public final class FixtureCredentialProvider: CredentialProvider {
    /// The provider's name in status and in the dev hook.
    public static let providerName = "fixture"
    /// What `harness/fixtures/creds.json` must carry in `marker`. scripts/check-no-fixture-provider.zsh reads the
    /// marker from the file and searches the formula configuration's binaries for it.
    public static let marker = "offstage-fixture-credentials-v1: test data for dev builds; no value here is a real secret"
    /// Every item id this provider issues starts with this, so an id from another provider is refused as not its own.
    static let idPrefix = "fixture/"
    /// `harness/fixtures/creds.json` in the checkout this module was compiled from (`#filePath` is
    /// `<checkout>/Sources/FixtureCredentials/FixtureCredentialProvider.swift`).
    public static let defaultFixtureURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "harness/fixtures/creds.json")

    public let name = FixtureCredentialProvider.providerName
    /// The file the items come from.
    public let fixtureURL: URL
    private let clock: any CredentialClock
    private let matcher: any OriginMatching

    /// The provider the app runs: the checkout's `creds.json`, the system clock and the registrable-domain origin
    /// matcher. Constructing it reads nothing.
    public init(fixtureURL: URL = FixtureCredentialProvider.defaultFixtureURL, clock: any CredentialClock = SystemCredentialClock(),
                matcher: any OriginMatching = RegistrableDomainMatcher()) {
        self.fixtureURL = fixtureURL
        self.clock = clock
        self.matcher = matcher
    }

    // MARK: State

    public func state() -> CredentialProviderState {
        switch FixtureFile.load(from: fixtureURL) {
        case .success: .ready
        case .failure(let problem): .unavailable(problem.description)
        }
    }

    // MARK: Operations

    public func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
        try requireFillable(origin)
        return try loaded().items.filter { matches($0, origin: origin) }.map { item in
            CredentialCandidate(id: Self.id(of: item), title: item.title, websites: item.websites.map(\.shown),
                                username: item.username, hasOneTimeCode: item.totp != nil)
        }
    }

    public func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
        try requireFillable(request.origin)
        let item = try item(request.item)
        try requireMatch(item, origin: request.origin)
        switch request.field {
        case .password:
            guard let password = item.password else { throw .notFound("the item has no password") }
            return password
        case .username:
            guard let username = item.username else { throw .notFound("the item has no username") }
            return SecretValue(username)
        }
    }

    public func oneTimeCode(for id: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        try requireFillable(origin)
        let item = try item(id)
        try requireMatch(item, origin: origin)
        guard let totp = item.totp else { throw .notFound("the item has no one-time code") }
        return OneTimeCode(code: SecretValue(bytes: totp.code(at: clock.currentDate())), period: .seconds(totp.period))
    }

    // MARK: Pieces

    /// The file, or why it cannot be used; checked for cancellation first, as the real provider's calls are.
    private func loaded() throws(CredentialError) -> FixtureFile {
        if Task.isCancelled { throw .cancelled }
        switch FixtureFile.load(from: fixtureURL) {
        case .success(let file): return file
        case .failure(let problem): throw .unavailable(problem.description)
        }
    }

    /// The item an id names: an id without this provider's prefix is not one it issued; one with it that the file no
    /// longer holds is not found.
    private func item(_ id: CredentialItemID) throws(CredentialError) -> FixtureFile.Item {
        guard id.rawValue.hasPrefix(Self.idPrefix) else {
            throw .invalidRequest("\(id) is not an item id from the fixture provider's candidate list")
        }
        let itemID = String(id.rawValue.dropFirst(Self.idPrefix.count))
        guard let item = try loaded().items.first(where: { $0.id == itemID }) else {
            throw .notFound("the fixture file has no item \(itemID)")
        }
        return item
    }

    static func id(of item: FixtureFile.Item) -> CredentialItemID {
        CredentialItemID(rawValue: idPrefix + item.id)
    }

    private func matches(_ item: FixtureFile.Item, origin: CredentialOrigin) -> Bool {
        matcher.matches(item.websites.map { $0.matchable(for: origin) }, origin: origin)
    }

    private func requireFillable(_ origin: CredentialOrigin) throws(CredentialError) {
        guard matcher.canMatch(origin) else {
            throw .invalidRequest("\(origin) cannot be filled from the fixture provider: only https frames, or http on this Mac (localhost), can be")
        }
    }

    private func requireMatch(_ item: FixtureFile.Item, origin: CredentialOrigin) throws(CredentialError) {
        guard matches(item, origin: origin) else {
            throw .originMismatch(origin: origin, itemWebsites: item.websites.map(\.stored))
        }
    }
}
