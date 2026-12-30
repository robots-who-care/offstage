import Credentials
import Foundation
import OnePasswordBridge

/// The 1Password credential provider (ofs-57v.2): DesktopAuth through the SDK compiled into the app (docs/decisions.md
/// 2026-12-26, ofs-1t4.11). The only module that names 1Password or the SDK's types, besides the bridge itself.
///
/// - **One client per app process**, created lazily by the first call that needs one (`SharedClient`), so one
///   1Password approval covers every session. Constructing the provider, and `state()`, create nothing and call no SDK
///   function.
/// - **The account** comes from `credentials.json` in the state folder: `{"version": 1, "providers": {"1password":
///   {"account": "<account name as shown in 1Password's sidebar, or its ID>"}}}` (`CredentialsConfigFile`). No file,
///   or no section, is `notConfigured`; a malformed one is `unavailable`. The SDK keeps the first account it was
///   given for the life of the process, so a changed account needs a relaunch.
/// - **Locked Mac:** before every bridge call that could reach 1Password the screen lock is checked
///   (`SessionScreenLock`); when locked the call fails at once with "the Mac is locked; try again after unlocking" and
///   nothing is asked of 1Password.
/// - **Deadlines** (`Deadlines`): each bridge call carries its deadline to the Go side and runs off the caller's thread
///   under a watchdog (`DeadlineRunner`). On timeout the caller gets the error at once, the client is retired
///   (released when the stuck call returns) and recreated on the next call, and a late result is dropped.
/// - **Re-approval:** a call that finds the approval lapsed or revoked ("needs-approval": "invalid client id",
///   "Denied authorization for SDK client", ...) retires the client and waits for a new approval, a new client within
///   what is left of a 60 s window, then makes the call once more; without an approval in the window it fails with
///   "approve Offstage in 1Password".
/// - **Matching** (ofs-57v.4): `RegistrableDomainMatcher` against the target frame's origin, for candidates and again
///   on the websites read with every password, username and code, so a fill stays bound to its frame.
/// - **Item overviews** (`ItemOverviewCache`): the last item list (ids, titles, websites and autofill rules, nothing
///   secret) serves the next candidates for `Deadlines.overviewLifetime` while its client stays approved and in use;
///   a list with no match for the frame is listed again, so an item just added in 1Password is found.
public final class OnePasswordProvider: CredentialProvider {
    /// The provider's name, and its section in `credentials.json`.
    public static let providerName = "1password"
    /// What a call fails with when 1Password's approval did not come in time or was refused (ofs-1t4.11).
    public static let approvalMessage = "approve Offstage in 1Password"
    /// What 1Password's approval panel names (the SDK's integration name).
    public static let integrationName = "Offstage"
    /// How many matching items `candidates` reads details for (username, one-time code); the rest come without.
    public static let maximumDetailedCandidates = 10
    /// Where the SDK looks for 1Password's IPC library (internal.find1PasswordLibPath). Checked, never opened, by
    /// `state()` and before every call.
    static let libraryPaths = [
        "/Applications/1Password.app/Contents/Frameworks/libop_sdk_ipc_client.dylib",
        "~/Applications/1Password.app/Contents/Frameworks/libop_sdk_ipc_client.dylib",
    ]

    /// The provider's time limits.
    public struct Deadlines: Equatable, Sendable {
        /// A read on a client that succeeded within `possibleLapseAfter`. Spike 4's reads took 0.5 to 0.95 s; 30 s leaves room
        /// for a slow or busy 1Password.
        public var read: Duration
        /// How long a call waits for the person to approve in 1Password: creating a client, a read 1Password may
        /// re-authorize inside (after `possibleLapseAfter` unused), and a new client after a lapse (ofs-1t4.11: 60 s).
        public var approvalWindow: Duration
        /// After this long unused, a client's approval may have lapsed (1Password: 10 idle minutes; a minute less for
        /// margin), so its next read may wait on 1Password's panel.
        public var possibleLapseAfter: Duration
        /// How long an item list serves later candidates (`ItemOverviewCache`).
        public var overviewLifetime: Duration

        public init(read: Duration = .seconds(30), approvalWindow: Duration = .seconds(60), possibleLapseAfter: Duration = .seconds(9 * 60),
                    overviewLifetime: Duration = .seconds(5 * 60)) {
            self.read = read
            self.approvalWindow = approvalWindow
            self.possibleLapseAfter = possibleLapseAfter
            self.overviewLifetime = overviewLifetime
        }

        public static let standard = Deadlines()
    }

    public let name = OnePasswordProvider.providerName
    private let config: CredentialsConfigFile
    private let bridge: any OnePasswordBridging
    private let screenLock: any ScreenLockChecking
    private let clock: any CredentialClock
    private let matcher: any OriginMatching
    private let deadlines: Deadlines
    private let isInstalled: @Sendable () -> Bool
    private let events: @Sendable (String) -> Void
    let client: SharedClient
    let overviews: ItemOverviewCache

    /// The provider the app runs: the real bridge, the session's lock state, the continuous clock and the
    /// registrable-domain origin matcher. `events` receives fixed phrases about clients, approvals and timeouts (never
    /// a value or the account) for the app's credentials log.
    public convenience init(stateFolder: URL, appVersion: String, events: @escaping @Sendable (String) -> Void = { _ in }) {
        self.init(config: CredentialsConfigFile(stateFolder: stateFolder),
                  bridge: LiveBridge(integrationName: Self.integrationName, integrationVersion: appVersion),
                  screenLock: SessionScreenLock(), clock: SystemCredentialClock(), matcher: RegistrableDomainMatcher(),
                  deadlines: .standard, isInstalled: { Self.libraryInstalled() }, events: events)
    }

    init(config: CredentialsConfigFile, bridge: any OnePasswordBridging, screenLock: any ScreenLockChecking,
         clock: any CredentialClock, matcher: any OriginMatching, deadlines: Deadlines,
         isInstalled: @escaping @Sendable () -> Bool, events: @escaping @Sendable (String) -> Void = { _ in },
         spawn: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { body in Thread.detachNewThread(body) }) {
        self.config = config
        self.bridge = bridge
        self.screenLock = screenLock
        self.clock = clock
        self.matcher = matcher
        self.deadlines = deadlines
        self.isInstalled = isInstalled
        self.events = events
        client = SharedClient(bridge: bridge, runner: DeadlineRunner(clock: clock, spawn: spawn), clock: clock,
                              possibleLapseAfter: deadlines.possibleLapseAfter, events: events)
        overviews = ItemOverviewCache(lifetime: deadlines.overviewLifetime, clock: clock)
    }

    // MARK: State

    public func state() -> CredentialProviderState {
        let account: String
        switch configuredAccount() {
        case .success(let configured): account = configured
        case .failure(let problem): return problem.state
        }
        if let problem = bridgeProblem() { return .unavailable(problem) }
        if !isInstalled() { return .unavailable(Self.notInstalled) }
        if screenLock.isScreenLocked() { return .locked }
        return client.approvalState(account: account)
    }

    // MARK: Operations

    public func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
        try requireFillable(origin)
        var matching = try cachedOverviews()?.filter { matcher.matches($0.websites, origin: origin) } ?? []
        if matching.isEmpty {
            matching = try await listOverviews().filter { matcher.matches($0.websites, origin: origin) }
        }
        let bridge = bridge
        var candidates: [CredentialCandidate] = []
        for (index, overview) in matching.enumerated() {
            guard let reference = ItemReference(overview.id) else { continue }
            var candidate = CredentialCandidate(id: overview.id, title: overview.title, websites: overview.websites,
                                                username: nil, hasOneTimeCode: nil)
            if index < Self.maximumDetailedCandidates {
                let details = try await withClient { client, deadline in bridge.itemDetails(client: client, item: reference, deadline: deadline) }
                candidate.username = details.username
                candidate.hasOneTimeCode = details.hasTotp
            }
            candidates.append(candidate)
        }
        return candidates
    }

    public func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
        try requireFillable(request.origin)
        let reference = try itemReference(request.item)
        let bridge = bridge
        switch request.field {
        case .password:
            let secret = try await withClient { client, deadline in bridge.itemPassword(client: client, item: reference, deadline: deadline) }
            // On a mismatch the value is dropped here (its buffer is zeroed when freed) and never leaves the provider.
            try requireMatch(secret.websites, origin: request.origin)
            return secret.value
        case .username:
            let details = try await withClient { client, deadline in bridge.itemDetails(client: client, item: reference, deadline: deadline) }
            try requireMatch(details.websites, origin: request.origin)
            guard let username = details.username, !username.isEmpty else { throw .notFound("the item has no username") }
            return SecretValue(username)
        }
    }

    public func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        try requireFillable(origin)
        let reference = try itemReference(item)
        let bridge = bridge
        let read = try await withClient { client, deadline in bridge.itemTOTP(client: client, item: reference, deadline: deadline) }
        try requireMatch(read.websites, origin: origin)
        return OneTimeCode(code: read.code, period: .seconds(read.periodSeconds))
    }

    // MARK: Item overviews

    /// The list the live client made within the overview lifetime, after the same preflight as a call (so a locked Mac
    /// still fails at once); nil when there is none, its client was retired, or the client is not `ready`.
    private func cachedOverviews() throws(CredentialError) -> [CachedItemOverview]? {
        guard overviews.hasFreshList else { return nil }
        let account = try preflight()
        guard let live = client.readyClient(account: account) else { return nil }
        return overviews.overviews(listedBy: live)
    }

    /// Lists the items through 1Password and keeps the list for the client that made it. Items whose ids this provider
    /// cannot encode are left out.
    private func listOverviews() async throws(CredentialError) -> [CachedItemOverview] {
        let bridge = bridge
        let (handle, items) = try await withClient { client, deadline in
            bridge.listItems(client: client, deadline: deadline).map { (client, $0) }
        }
        let listed = items.compactMap { item -> CachedItemOverview? in
            let reference = ItemReference(vaultID: item.vaultId, itemID: item.itemId)
            guard ItemReference(reference.id) != nil else { return nil }
            return CachedItemOverview(id: reference.id, title: item.title, websites: Self.websites(item.websites))
        }
        overviews.store(listed, listedBy: handle)
        return listed
    }

    // MARK: The call path

    /// Runs one bridge call on the shared client: preflight (configuration, bridge, installation, lock), then the call
    /// under its deadline; on a lapsed or revoked approval, one wait for a new approval within the approval window and
    /// the call once more.
    private func withClient<Value: Sendable>(
        _ operation: @escaping @Sendable (_ client: UInt64, _ deadline: Duration) -> Result<Value, BridgeFailure>
    ) async throws(CredentialError) -> Value {
        let account = try preflight()
        let approvalEnd = clock.now() + deadlines.approvalWindow
        let screenLock = screenLock
        let events = events
        let check: @Sendable () throws(CredentialError) -> Void = {
            if screenLock.isScreenLocked() {
                events("the Mac is locked; a credential call was refused without asking 1Password")
                throw .locked
            }
        }
        do throws(CallFailure) {
            return try await client.call(account: account, approvalEnd: approvalEnd, readDeadline: deadlines.read, check: check, operation)
        } catch {
            guard case .needsApproval = error else { throw Self.final(error) }
        }
        // The approval lapsed or was revoked and the client was retired: wait for the person. The lease creates a new
        // client (1Password asks again) within what is left of the window.
        events("waiting for 1Password's approval again")
        do throws(CallFailure) {
            return try await client.call(account: account, approvalEnd: approvalEnd, readDeadline: deadlines.read, check: check, operation)
        } catch {
            if case .needsApproval = error { throw .approvalRequired(Self.approvalMessage) }
            throw Self.final(error)
        }
    }

    private static func final(_ failure: CallFailure) -> CredentialError {
        switch failure {
        case .failed(let error): error
        case .needsApproval: .approvalRequired(approvalMessage)
        }
    }

    /// The account, or why there is none to use; then the bridge, 1Password's presence and the lock.
    private func preflight() throws(CredentialError) -> String {
        let account: String
        switch configuredAccount() {
        case .success(let configured): account = configured
        case .failure(let problem): throw problem.error
        }
        if let problem = bridgeProblem() { throw .unavailable(problem) }
        if !isInstalled() { throw .unavailable(Self.notInstalled) }
        if screenLock.isScreenLocked() {
            overviews.clear()
            events("the Mac is locked; a credential call was refused without asking 1Password")
            throw .locked
        }
        return account
    }

    private func requireFillable(_ origin: CredentialOrigin) throws(CredentialError) {
        guard matcher.canMatch(origin) else {
            throw .invalidRequest("\(origin) cannot be filled from 1Password: only https frames, or http on this Mac (localhost), can be")
        }
    }

    private func requireMatch(_ websites: [OnePasswordBridge.Website], origin: CredentialOrigin) throws(CredentialError) {
        guard matcher.matches(Self.websites(websites), origin: origin) else {
            throw .originMismatch(origin: origin, itemWebsites: websites.map(\.url))
        }
    }

    private func itemReference(_ id: CredentialItemID) throws(CredentialError) -> ItemReference {
        guard let reference = ItemReference(id) else {
            throw .invalidRequest("\(id) is not an item id from 1Password's candidate list")
        }
        return reference
    }

    // MARK: Configuration

    /// Why the provider cannot be used before anything is called.
    struct ConfigProblem: Error, Equatable {
        var state: CredentialProviderState
        var error: CredentialError {
            switch state {
            case .notConfigured(let text): .notConfigured(text)
            case .unavailable(let text): .unavailable(text)
            default: .failed(state.detail ?? "1Password is not set up")
            }
        }
    }

    /// The account from `credentials.json`, read again on every use.
    func configuredAccount() -> Result<String, ConfigProblem> {
        let place = Self.displayPath(config.url)
        let example = #"{"version": 1, "providers": {"1password": {"account": "<account name as shown in 1Password's sidebar, or its ID>"}}}"#
        switch config.section(for: Self.providerName) {
        case .missingFile:
            return .failure(ConfigProblem(state: .notConfigured("1Password is not set up: write \(place) with \(example)")))
        case .missingSection:
            return .failure(ConfigProblem(state: .notConfigured("1Password is not set up: \(place) has no \"1password\" provider; add \(example)")))
        case .malformed(let reason):
            return .failure(ConfigProblem(state: .unavailable("\(place) cannot be used: \(reason)")))
        case .section(let data):
            return Self.account(in: data).mapError { reason in
                ConfigProblem(state: .unavailable("\(place) cannot be used: \(reason)"))
            }
        }
    }

    /// The account in the provider's section: a non-empty string of at most 256 characters, with no control
    /// character and no white space at either end. Problems never quote the value (it is personal).
    static func account(in section: Data) -> Result<String, ConfigFailure> {
        guard let object = (try? JSONSerialization.jsonObject(with: section)) as? [String: Any] else {
            return .failure(ConfigFailure("its \"1password\" provider is not an object"))
        }
        guard let value = object["account"] else { return .failure(ConfigFailure("its \"1password\" provider has no \"account\"")) }
        guard let account = value as? String else { return .failure(ConfigFailure("its \"1password\" \"account\" is not a string")) }
        guard !account.isEmpty else { return .failure(ConfigFailure("its \"1password\" \"account\" is empty")) }
        guard account.count <= 256 else { return .failure(ConfigFailure("its \"1password\" \"account\" is longer than 256 characters")) }
        guard account.trimmingCharacters(in: .whitespacesAndNewlines) == account,
              !account.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return .failure(ConfigFailure("its \"1password\" \"account\" has white space at an end or a control character"))
        }
        return .success(account)
    }

    struct ConfigFailure: Error, Equatable, CustomStringConvertible {
        var description: String
        init(_ description: String) { self.description = description }
    }

    /// A path as status shows it: `~/...` under the home folder.
    static func displayPath(_ url: URL) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let path = url.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    // MARK: Environment

    /// Nil when the archive speaks the API this code was written against.
    private func bridgeProblem() -> String? {
        let versions = bridge.apiVersions
        guard versions.archive != versions.header else { return nil }
        return "the 1Password bridge archive speaks API \(versions.archive) and this build expects \(versions.header); rebuild it (scripts/build-opbridge.zsh build)"
    }

    static let notInstalled = "1Password is not installed (its SDK library is in neither /Applications/1Password.app nor ~/Applications/1Password.app)"

    /// Whether 1Password's IPC library is where the SDK looks for it. A file check: 1Password is not contacted.
    static func libraryInstalled() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return libraryPaths.contains { path in
            FileManager.default.fileExists(atPath: path.hasPrefix("~/") ? home + path.dropFirst(1) : path)
        }
    }

    static func websites(_ websites: [OnePasswordBridge.Website]) -> [CredentialWebsite] {
        websites.map { website in
            // An autofill rule this code does not know is read as Never: an item is never offered on a guess.
            let autofill: CredentialWebsite.Autofill = switch website.autofillBehavior {
            case "AnywhereOnWebsite": .anywhereOnWebsite
            case "ExactDomain": .exactDomain
            default: .never
            }
            return CredentialWebsite(url: website.url, autofill: autofill)
        }
    }

    // MARK: Dev hook

    /// The SDK core's self-test in this process (`opbridge_wasm_self_test`, `{"runtime":"sdk-core"}`), as JSON, for the
    /// app's `dev-opbridge-self-test` hook: proves the SDK's WebAssembly core runs in the signed bundle without
    /// contacting 1Password. It creates no client.
    public static func sdkCoreSelfTestJSON() -> String {
        OnePasswordBridge.sdkCoreSelfTestReport()
    }
}
