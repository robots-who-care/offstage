import Credentials
import Foundation
import OnePasswordBridge
import Synchronization

/// The 1Password credential provider (ofs-57v.2): DesktopAuth through the SDK compiled into the app (ofs-1t4.11). The only module that names 1Password or the SDK's types, besides the bridge itself.
///
/// - **Every listed account** (ofs-o8t): `credentials.json` lists the person's accounts in order
///   (`OnePasswordAccounts`; Settings writes it, General > 1Password), each by the email 1Password lists it under (a
///   name or ID works too). The provider holds one `SharedClient` per listed
///   account, keyed by the account as typed, each created lazily by the first call that needs it and each with its own
///   1Password approval, deadlines and item overview cache. An account taken off the list drops its client (released)
///   at the next operation; nothing needs a relaunch. The file is read again on every call and every `state()`.
///   No file, no section or no account is `notConfigured`, pointing at Settings; a malformed file is `unavailable`.
/// - **Candidates from every account:** `searchCandidates` asks every listed account at once and merges what answered,
///   in list order; each candidate carries its account's label (the short name, else the account as typed) and an id
///   qualified by the account (`QualifiedItemID`), so `resolve` and `oneTimeCode` go to the account the item is in. An
///   account that does not answer is reported with why (`CandidateSearch.unanswered`); the search throws only when no
///   account answers, with the error of the first listed account.
/// - **One item list at a time** (ofs-cel): every account's item list (`listItems`) passes through one provider-wide
///   `CallGate`, so two accounts never list at once (at a sitting, a search that listed two accounts at once failed every
///   time, while one list beside another account's item reads worked). Item reads, secrets and codes still overlap. A
///   list waiting for the gate keeps its own deadline: the wait counts against it.
/// - **Failures diagnosable:** a call that fails with `failed` logs the bridge's scrubbed detail (its code, the step,
///   the SDK error's Go types, never the message) by position, and `scrubbedDetail(of:)` gives it for the error after it
///   was thrown (the dev probe's `error_detail`); when every account fails a search, the detail names each by position.
/// - **State:** `accountStatuses()` gives each listed account's state (for Settings); `state()` gives one for status:
///   ready when every account is ready, else the state of the account that most needs the person (unavailable before
///   needs approval), with every account's state, by position, in the detail. An account is ready only once a call on
///   its live client has succeeded in this run (`noApprovalYet` before). Logs and status name accounts by position
///   (account 1, account 2), never by name.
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
/// - **Item overviews** (`ItemOverviewCache`, one per account): the account's last item list (ids, titles, websites and
///   autofill rules, nothing secret) serves the next candidates for `Deadlines.overviewLifetime` while its client stays
///   approved and in use; a list with no match for the frame is listed again, so an item just added in 1Password is
///   found.
public final class OnePasswordProvider: CredentialProvider {
    /// The provider's name, and its section in `credentials.json`.
    public static let providerName = "1password"
    /// What a call fails with when 1Password's approval did not come in time or was refused (ofs-1t4.11).
    public static let approvalMessage = "approve Offstage in 1Password"
    /// What 1Password's approval panel names (the SDK's integration name).
    public static let integrationName = "Offstage"
    /// Where the person sets up accounts, in the words of every not-configured text.
    public static let settingsPlace = "Offstage Settings > General > 1Password"
    /// An account's state until a call on its client succeeds in this run: no client yet, a client that never came, or
    /// one that has not answered (Settings shows it as not checked yet).
    public static var noApprovalYet: CredentialProviderState { SharedClient.noApprovalYet }
    /// What the provider says while no account is listed (no file, no section, an empty list).
    public static let notSetUp = "1Password is not set up: add your 1Password account in \(settingsPlace)"
    /// How many matching items of each account `candidates` reads details for (username, one-time code); the rest
    /// come without.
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

    /// One listed account as Settings shows it.
    public struct AccountStatus: Equatable, Sendable {
        /// The account's place in the list, from 1.
        public var position: Int
        public var account: OnePasswordAccount
        /// What a call for this account would meet now, read without asking 1Password.
        public var state: CredentialProviderState

        public init(position: Int, account: OnePasswordAccount, state: CredentialProviderState) {
            self.position = position
            self.account = account
            self.state = state
        }
    }

    /// What a Check from Settings found: counts only.
    public struct AccountCheck: Equatable, Sendable {
        /// The Login and Password items the account lists, across its vaults.
        public var items: Int

        public init(items: Int) {
            self.items = items
        }
    }

    /// One listed account's client and item list. Made the first time an operation needs the account, closed when the
    /// account leaves the list.
    final class AccountSlot: Sendable {
        let account: String
        /// What qualifies the account's item ids (`QualifiedItemID`): `a1`, `a2`... in the order accounts were first
        /// listed in this process, kept for the provider's life, so an id never moves to another account.
        let token: String
        let client: SharedClient
        let overviews: ItemOverviewCache
        private let place: Place

        /// The account's place in the list now, which the provider updates at each listing, for log lines.
        final class Place: Sendable {
            private let value: Mutex<Int>
            init(_ position: Int) { value = Mutex(position) }
            var position: Int { value.withLock { $0 } }
            func move(to position: Int) { value.withLock { $0 = position } }
        }

        init(account: String, token: String, position: Int, bridge: any OnePasswordBridging, runner: DeadlineRunner,
             clock: any CredentialClock, deadlines: Deadlines, notes: FailureNotes, events: @escaping @Sendable (String) -> Void) {
            self.account = account
            self.token = token
            let place = Place(position)
            self.place = place
            overviews = ItemOverviewCache(lifetime: deadlines.overviewLifetime, clock: clock)
            client = SharedClient(account: account, bridge: bridge, runner: runner, clock: clock,
                                  possibleLapseAfter: deadlines.possibleLapseAfter, notes: notes, noteKey: token,
                                  events: { line in events("account \(place.position): \(line)") })
        }

        var position: Int { place.position }

        func move(to position: Int) { place.move(to: position) }

        /// A line about this account for the provider's events.
        func line(_ text: String) -> String { "account \(position): \(text)" }
    }

    private struct Accounts {
        var slots: [String: AccountSlot] = [:]
        var tokens: [String: String] = [:]
        var nextToken = 1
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
    private let runner: DeadlineRunner
    private let accounts = Mutex(Accounts())
    /// The gate every account's item list passes through, so at most one runs at a time.
    let listingGate: CallGate
    private let notes = FailureNotes()

    /// The provider the app runs: the real bridge, the session's lock state, the continuous clock and the
    /// registrable-domain origin matcher. `events` receives fixed phrases about clients, approvals and timeouts (never
    /// a value or an account's name; accounts by position) for the app's credentials log.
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
        runner = DeadlineRunner(clock: clock, spawn: spawn)
        listingGate = CallGate(clock: clock)
    }

    // MARK: State

    public func state() -> CredentialProviderState {
        let listed: [OnePasswordAccount]
        switch configuredAccounts() {
        case .success(let configured): listed = configured
        case .failure(let problem): return problem.state
        }
        if let problem = environmentProblem() { return problem }
        return Self.overall(listed.enumerated().map { index, account in
            Self.scrubbed(approvalState(of: account.account), account: account.account, position: index + 1)
        })
    }

    /// Each listed account and its state, in list order, read without asking 1Password; empty when the file lists no
    /// account or cannot be used (then `state()` says why). A problem every account shares (the bridge, 1Password
    /// missing, a locked Mac) is every account's state.
    public func accountStatuses() -> [AccountStatus] {
        guard case .success(let listed) = configuredAccounts() else { return [] }
        let shared = environmentProblem()
        return listed.enumerated().map { index, account in
            AccountStatus(position: index + 1, account: account, state: shared ?? approvalState(of: account.account))
        }
    }

    /// The state of one account's client, or of an account with no client yet.
    private func approvalState(of account: String) -> CredentialProviderState {
        let slot = accounts.withLock { $0.slots[account] }
        return slot?.client.approvalState() ?? SharedClient.noApprovalYet
    }

    /// The state for status from the accounts' states, in list order: one account's state as it is; with several,
    /// ready when all are, else unavailable when any is, else needs approval, the detail giving every account's state by
    /// position ("account 1 ready; account 2 needs approval: ...").
    static func overall(_ states: [CredentialProviderState]) -> CredentialProviderState {
        guard states.count > 1 else { return states.first ?? .notConfigured(notSetUp) }
        if states.allSatisfy({ $0 == .ready }) { return .ready }
        let detail = states.enumerated().map { index, state in
            let words = state.name.replacing("_", with: " ")
            return "account \(index + 1) \(words)" + (state.detail.map { ": \($0)" } ?? "")
        }.joined(separator: "; ")
        if states.contains(where: { if case .unavailable = $0 { true } else { false } }) { return .unavailable(detail) }
        return .needsApproval(detail)
    }

    /// A state whose text could quote the account (1Password's own words in a failure) with the account replaced by its
    /// position, for status. The account is matched as a whole word, case-insensitively.
    static func scrubbed(_ state: CredentialProviderState, account: String, position: Int) -> CredentialProviderState {
        // Whole-word matches only, so a short account such as "work" does not mangle unrelated words.
        let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: account) + "(?![\\p{L}\\p{N}])"
        let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        let scrub = { (text: String) -> String in
            guard let regex else { return text }
            return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                  withTemplate: NSRegularExpression.escapedTemplate(for: "account \(position)"))
        }
        return switch state {
        case .needsApproval(let text): .needsApproval(scrub(text))
        case .unavailable(let text): .unavailable(scrub(text))
        case .notConfigured(let text): .notConfigured(scrub(text))
        case .ready, .locked: state
        }
    }

    // MARK: Operations

    public func candidates(for origin: CredentialOrigin) async throws(CredentialError) -> [CredentialCandidate] {
        try await searchCandidates(for: origin).candidates
    }

    public func searchCandidates(for origin: CredentialOrigin) async throws(CredentialError) -> CandidateSearch {
        try requireFillable(origin)
        let listed = try listedSlots()
        let results = await withTaskGroup(of: (Int, Result<[CredentialCandidate], CredentialError>).self) { group in
            for (index, entry) in listed.enumerated() {
                group.addTask { (index, await self.accountCandidates(entry.slot, label: entry.account.candidateLabel, origin: origin)) }
            }
            var results = [Result<[CredentialCandidate], CredentialError>](repeating: .failure(.canceled), count: listed.count)
            for await (index, result) in group { results[index] = result }
            return results
        }
        var candidates: [CredentialCandidate] = []
        var unanswered: [UnansweredAccount] = []
        for (index, result) in results.enumerated() {
            switch result {
            case .success(let found): candidates += found
            case .failure(let error):
                unanswered.append(UnansweredAccount(position: index + 1, label: listed[index].account.candidateLabel, error: error))
            }
        }
        if unanswered.count == listed.count, let first = unanswered.first {
            noteEveryAccount(unanswered, tokens: listed.map(\.slot.token), for: first.error)
            throw first.error
        }
        if !unanswered.isEmpty {
            let reasons = unanswered.map { "account \($0.position) (\($0.error.kind))" }.joined(separator: ", ")
            events("candidates from \(listed.count - unanswered.count) of \(listed.count) accounts; no answer from \(reasons)")
        }
        return CandidateSearch(candidates: candidates, unanswered: unanswered)
    }

    /// The scrubbed detail noted for a `failed` error this provider threw recently: the bridge's code and its description
    /// of the SDK error (the step, the error's Go types, words found; never the message). For a search no account
    /// answered, every account's kind and detail by position. Nil for an error with no note.
    public func scrubbedDetail(of error: CredentialError) -> String? {
        notes.detail(of: error)
    }

    /// When every account failed a search with more than one account: notes, for the error the search throws, each
    /// account's error kind and noted detail by position ("account 1 failed: bridge=failed ...; account 2 timed_out"),
    /// so the one error thrown still describes them all. Nothing is noted when no account has a detail.
    private func noteEveryAccount(_ unanswered: [UnansweredAccount], tokens: [String], for thrown: CredentialError) {
        guard unanswered.count > 1 else { return }
        let details = unanswered.map { account in
            (account, notes.detail(of: account.error, key: tokens.indices.contains(account.position - 1) ? tokens[account.position - 1] : nil))
        }
        guard details.contains(where: { $0.1 != nil }) else { return }
        let combined = details.map { account, detail in
            "account \(account.position) \(account.error.kind)" + (detail.map { ": \($0)" } ?? "")
        }.joined(separator: "; ")
        notes.record(thrown, detail: combined)
    }

    public func resolve(_ request: SecretRequest) async throws(CredentialError) -> SecretValue {
        try requireFillable(request.origin)
        let item = try qualifiedItem(request.item)
        let slot = try slot(for: item)
        let bridge = bridge
        let reference = item.reference
        switch request.field {
        case .password:
            let secret = try await withClient(slot) { client, deadline in bridge.itemPassword(client: client, item: reference, deadline: deadline) }
            // On a mismatch the value is dropped here (its buffer is zeroed when freed) and never leaves the provider.
            try requireMatch(secret.websites, origin: request.origin)
            return secret.value
        case .username:
            let details = try await withClient(slot) { client, deadline in bridge.itemDetails(client: client, item: reference, deadline: deadline) }
            try requireMatch(details.websites, origin: request.origin)
            guard let username = details.username, !username.isEmpty else { throw .notFound("the item has no username") }
            return SecretValue(username)
        }
    }

    public func oneTimeCode(for item: CredentialItemID, boundTo origin: CredentialOrigin) async throws(CredentialError) -> OneTimeCode {
        try requireFillable(origin)
        let qualified = try qualifiedItem(item)
        let slot = try slot(for: qualified)
        let bridge = bridge
        let reference = qualified.reference
        let read = try await withClient(slot) { client, deadline in bridge.itemTOTP(client: client, item: reference, deadline: deadline) }
        try requireMatch(read.websites, origin: origin)
        return OneTimeCode(code: read.code, period: .seconds(read.periodSeconds))
    }

    /// Settings' Check (ofs-o8t): the person's own first call for a listed account. It creates the account's client if
    /// there is none (1Password asks the person to approve Offstage) and lists the account's Login and Password items,
    /// which also fills the account's item overview cache. The answer is a count; nothing else of the items leaves.
    /// Fails as a call does, and with `notConfigured` for an account the file does not list.
    public func check(account: String) async throws(CredentialError) -> AccountCheck {
        let listed = try listedSlots()
        guard let entry = listed.first(where: { $0.account.account == account }) else {
            throw .notConfigured("this account is not saved yet; type its email in \(Self.settingsPlace)")
        }
        let items = try await listOverviews(entry.slot)
        events(entry.slot.line("checked from Settings: \(items.count) items listed"))
        return AccountCheck(items: items.count)
    }

    // MARK: Accounts

    /// The listed accounts with their slots, in list order, after the preflight (configuration, bridge, installation,
    /// lock). Makes the slot of an account listed for the first time; closes, and drops, the slot of an account no
    /// longer listed, which releases its client once no call holds it.
    private func listedSlots() throws(CredentialError) -> [(account: OnePasswordAccount, slot: AccountSlot)] {
        let listed: [OnePasswordAccount]
        switch configuredAccounts() {
        case .success(let configured): listed = configured
        case .failure(let problem): throw problem.error
        }
        try preflight()
        let bridge = bridge, runner = runner, clock = clock, deadlines = deadlines, events = events, notes = notes
        let (slots, dropped): ([AccountSlot], [AccountSlot]) = accounts.withLock { state in
            var slots: [AccountSlot] = []
            for (index, entry) in listed.enumerated() {
                if let slot = state.slots[entry.account] {
                    slot.move(to: index + 1)
                    slots.append(slot)
                    continue
                }
                let token: String
                if let known = state.tokens[entry.account] {
                    token = known
                } else {
                    token = "a\(state.nextToken)"
                    state.nextToken += 1
                    state.tokens[entry.account] = token
                }
                let slot = AccountSlot(account: entry.account, token: token, position: index + 1, bridge: bridge, runner: runner,
                                       clock: clock, deadlines: deadlines, notes: notes, events: events)
                state.slots[entry.account] = slot
                slots.append(slot)
            }
            let kept = Set(listed.map(\.account))
            let dropped = state.slots.filter { !kept.contains($0.key) }.map(\.value)
            for slot in dropped { state.slots[slot.account] = nil }
            return (slots, dropped)
        }
        for slot in dropped {
            slot.overviews.clear()
            slot.client.close()
            events("an account was taken off the list; its 1Password client is released")
        }
        return Array(zip(listed, slots))
    }

    /// The slot of the account a qualified id names, after the preflight; `notFound` when that account is no longer
    /// listed (or the token was never given).
    private func slot(for item: QualifiedItemID) throws(CredentialError) -> AccountSlot {
        let listed = try listedSlots()
        guard let entry = listed.first(where: { $0.slot.token == item.token }) else {
            throw .notFound("the item's 1Password account is no longer listed in \(Self.settingsPlace)")
        }
        return entry.slot
    }

    /// For tests and diagnostics: the slot of a listed account, if an operation made one.
    func slot(forAccount account: String) -> AccountSlot? {
        accounts.withLock { $0.slots[account] }
    }

    /// For tests and diagnostics: clients created across every account's slot.
    var clientsCreated: Int {
        accounts.withLock { state in state.slots.values.reduce(0) { $0 + $1.client.snapshot.created } }
    }

    // MARK: Candidates

    /// One account's candidates for `origin`, or why the account did not answer.
    private func accountCandidates(_ slot: AccountSlot, label: String, origin: CredentialOrigin) async -> Result<[CredentialCandidate], CredentialError> {
        do throws(CredentialError) {
            var matching = cachedOverviews(slot)?.filter { matcher.matches($0.websites, origin: origin) } ?? []
            if matching.isEmpty {
                matching = try await listOverviews(slot).filter { matcher.matches($0.websites, origin: origin) }
            }
            let bridge = bridge
            var candidates: [CredentialCandidate] = []
            for (index, overview) in matching.enumerated() {
                guard let reference = ItemReference(overview.id) else { continue }
                var candidate = CredentialCandidate(
                    id: QualifiedItemID(token: slot.token, reference: reference).id, title: overview.title, websites: overview.websites,
                    username: nil, hasOneTimeCode: nil, account: label)
                if index < Self.maximumDetailedCandidates {
                    let details = try await withClient(slot) { client, deadline in bridge.itemDetails(client: client, item: reference, deadline: deadline) }
                    candidate.username = details.username
                    candidate.hasOneTimeCode = details.hasTotp
                }
                candidates.append(candidate)
            }
            return .success(candidates)
        } catch {
            return .failure(error)
        }
    }

    /// The list the account's live client made within the overview lifetime; nil when there is none, its client was
    /// retired, or the client is not `ready`. The operation's preflight ran just before, so a locked Mac has failed
    /// already (and cleared the lists).
    private func cachedOverviews(_ slot: AccountSlot) -> [CachedItemOverview]? {
        guard slot.overviews.hasFreshList, let live = slot.client.readyClient() else { return nil }
        return slot.overviews.overviews(listedBy: live)
    }

    /// Lists the account's items through 1Password and keeps the list for the client that made it. Items whose ids this
    /// provider cannot encode are left out. The list call passes through `listingGate`, so no two accounts list at once.
    private func listOverviews(_ slot: AccountSlot) async throws(CredentialError) -> [CachedItemOverview] {
        let bridge = bridge
        let (handle, items) = try await withClient(slot, gate: listingGate) { client, deadline in
            bridge.listItems(client: client, deadline: deadline).map { (client, $0) }
        }
        let listed = items.compactMap { item -> CachedItemOverview? in
            let reference = ItemReference(vaultID: item.vaultId, itemID: item.itemId)
            guard ItemReference(reference.id) != nil else { return nil }
            return CachedItemOverview(id: reference.id, title: item.title, websites: Self.websites(item.websites))
        }
        slot.overviews.store(listed, listedBy: handle)
        return listed
    }

    // MARK: The call path

    /// Runs one bridge call on the account's client: the bridge, installation and lock checks, then the call under its
    /// deadline (through `gate` first, when given); on a lapsed or revoked approval, one wait for a new approval within
    /// the approval window and the call once more.
    private func withClient<Value: Sendable>(
        _ slot: AccountSlot, gate: CallGate? = nil,
        _ operation: @escaping @Sendable (_ client: UInt64, _ deadline: Duration) -> Result<Value, BridgeFailure>
    ) async throws(CredentialError) -> Value {
        try preflight()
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
            return try await slot.client.call(approvalEnd: approvalEnd, readDeadline: deadlines.read, gate: gate, check: check, operation)
        } catch {
            guard case .needsApproval = error else { throw Self.final(error) }
        }
        // The approval lapsed or was revoked and the client was retired: wait for the person. The lease creates a new
        // client (1Password asks again) within what is left of the window.
        events(slot.line("waiting for 1Password's approval again"))
        do throws(CallFailure) {
            return try await slot.client.call(approvalEnd: approvalEnd, readDeadline: deadlines.read, gate: gate, check: check, operation)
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

    /// The bridge, 1Password's presence and the lock, before anything reaches the bridge. A locked Mac drops every
    /// account's item list.
    private func preflight() throws(CredentialError) {
        if let problem = bridgeProblem() { throw .unavailable(problem) }
        if !isInstalled() { throw .unavailable(Self.notInstalled) }
        if screenLock.isScreenLocked() {
            for slot in accounts.withLock({ Array($0.slots.values) }) { slot.overviews.clear() }
            events("the Mac is locked; a credential call was refused without asking 1Password")
            throw .locked
        }
    }

    /// What `preflight` would refuse with, as a state, read without logging or clearing anything.
    private func environmentProblem() -> CredentialProviderState? {
        if let problem = bridgeProblem() { return .unavailable(problem) }
        if !isInstalled() { return .unavailable(Self.notInstalled) }
        if screenLock.isScreenLocked() { return .locked }
        return nil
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

    private func qualifiedItem(_ id: CredentialItemID) throws(CredentialError) -> QualifiedItemID {
        guard let item = QualifiedItemID(id) else {
            throw .invalidRequest("\(id) is not an item id from 1Password's candidate list")
        }
        return item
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

    /// The listed accounts from `credentials.json`, read again on every use. No file, no section and an empty list
    /// are not configured (pointing at Settings); a file that cannot be used is unavailable, with the reason.
    func configuredAccounts() -> Result<[OnePasswordAccount], ConfigProblem> {
        let place = Self.displayPath(config.url)
        switch config.section(for: Self.providerName) {
        case .missingFile, .missingSection:
            return .failure(ConfigProblem(state: .notConfigured(Self.notSetUp)))
        case .malformed(let reason):
            return .failure(ConfigProblem(state: .unavailable("\(place) cannot be used: \(reason)")))
        case .section(let data):
            switch OnePasswordAccounts.accounts(in: data) {
            case .failure(let reason):
                return .failure(ConfigProblem(state: .unavailable("\(place) cannot be used: \(reason)")))
            case .success(let listed) where listed.isEmpty:
                return .failure(ConfigProblem(state: .notConfigured(Self.notSetUp)))
            case .success(let listed):
                return .success(listed)
            }
        }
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
