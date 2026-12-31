import Credentials
import Foundation
import OnePasswordBridge
import Synchronization
import Testing
@testable import OnePasswordCredentials

/// A placeholder account name: a real one is personal and never appears in the repository.
let placeholderAccount = "placeholder-account"
/// A second made-up account, for the tests of several accounts.
let secondPlaceholderAccount = "second-placeholder"

/// A gate a stand-in call waits at until the test opens it, so the test can hold a bridge call "stuck in IPC".
final class Gate: Sendable {
    private let opened = DispatchSemaphore(value: 0)
    private let entered = DispatchSemaphore(value: 0)

    /// Called by the stand-in on the call's thread: signals that the call started, then blocks until `open()`.
    func pass() {
        entered.signal()
        opened.wait()
        opened.signal()
    }

    /// Waits (on a background thread, so the test task is not blocked) until the call reached the gate.
    func waitUntilEntered(timeout: Double = 5) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [entered] in
                let reached = entered.wait(timeout: .now() + timeout) == .success
                if reached { entered.signal() }
                continuation.resume(returning: reached)
            }
        }
    }

    func open() { opened.signal() }
}

/// What a stand-in call does: answer at once, or wait at a gate and then answer.
enum Behavior<Value: Sendable>: Sendable {
    case answer(Result<Value, BridgeFailure>)
    case block(Gate, then: Result<Value, BridgeFailure>)
}

/// The bridge seam with no bridge behind it: records every call with its deadline and plays scripted behaviors, per
/// account where a test scripts one (creations, item lists). Nothing here reaches the Go archive, the SDK or 1Password.
final class StandInBridge: OnePasswordBridging, Sendable {
    enum Call: Equatable, Sendable {
        case create(account: String, deadline: Duration)
        case release(UInt64)
        case list(client: UInt64, deadline: Duration)
        case details(client: UInt64, item: String, deadline: Duration)
        case password(client: UInt64, item: String, deadline: Duration)
        case totp(client: UInt64, item: String, deadline: Duration)

        var isSDKCall: Bool { if case .release = self { false } else { true } }
    }

    private struct State {
        var calls: [Call] = []
        var versions: (archive: Int32, header: Int32) = (2, 2)
        var nextHandle: UInt64 = 1
        var create: [Behavior<UInt64>] = []
        var list: [Behavior<[OnePasswordBridge.ItemOverview]>] = []
        var details: [Behavior<OnePasswordBridge.ItemDetails>] = []
        var password: [Behavior<ItemSecret>] = []
        var totp: [Behavior<ItemCode>] = []
        var defaultItems: [OnePasswordBridge.ItemOverview] = []
        var defaultDetails: OnePasswordBridge.ItemDetails?
        var defaultPassword = "fixture-password-1"
        var defaultWebsites = [OnePasswordBridge.Website(url: "https://login.example.test", label: "website", autofillBehavior: "AnywhereOnWebsite")]
        /// Creations scripted for one account, played before the shared `create` queue.
        var createByAccount: [String: [Behavior<UInt64>]] = [:]
        /// Items listed for the clients of one account, instead of `defaultItems`.
        var itemsByAccount: [String: [OnePasswordBridge.ItemOverview]] = [:]
        /// The account each client handle was created for.
        var handleAccounts: [UInt64: String] = [:]
        /// Item lists scripted for one account's clients, played before the shared `list` queue.
        var listByAccount: [String: [Behavior<[OnePasswordBridge.ItemOverview]>]] = [:]
        /// When set, an item list fails while another account's list overlaps it, as two lists at once did at a sitting
        /// (ofs-cel); each list then stays in the bridge this long, so an overlap has time to happen.
        var overlappingListsFail: Duration?
        var listsInFlight: [UInt64] = []
        var overlappedLists: Set<UInt64> = []
        /// The most item lists that were in the bridge at once.
        var mostListsAtOnce = 0
    }

    private let state = Mutex(State())

    var apiVersions: (archive: Int32, header: Int32) { state.withLock { $0.versions } }
    func setVersions(archive: Int32, header: Int32) { state.withLock { $0.versions = (archive, header) } }

    var calls: [Call] { state.withLock { $0.calls } }
    var sdkCalls: [Call] { calls.filter(\.isSDKCall) }
    var released: [UInt64] { calls.compactMap { if case .release(let handle) = $0 { handle } else { nil } } }
    var createCount: Int { calls.filter { if case .create = $0 { true } else { false } }.count }

    func script(create: Behavior<UInt64>...) { state.withLock { $0.create += create } }
    func script(list: Behavior<[OnePasswordBridge.ItemOverview]>...) { state.withLock { $0.list += list } }
    func script(details: Behavior<OnePasswordBridge.ItemDetails>...) { state.withLock { $0.details += details } }
    func script(password: Behavior<ItemSecret>...) { state.withLock { $0.password += password } }
    func script(totp: Behavior<ItemCode>...) { state.withLock { $0.totp += totp } }
    func setDefaultItems(_ items: [OnePasswordBridge.ItemOverview]) { state.withLock { $0.defaultItems = items } }
    func setDefaultDetails(_ details: OnePasswordBridge.ItemDetails) { state.withLock { $0.defaultDetails = details } }
    func setDefaultWebsites(_ websites: [OnePasswordBridge.Website]) { state.withLock { $0.defaultWebsites = websites } }
    func script(create: Behavior<UInt64>, forAccount account: String) { state.withLock { $0.createByAccount[account, default: []].append(create) } }
    func script(list: Behavior<[OnePasswordBridge.ItemOverview]>, forAccount account: String) {
        state.withLock { $0.listByAccount[account, default: []].append(list) }
    }
    /// Makes an item list fail with "failed" whenever another account's list is in the bridge at the same time; each list
    /// stays `hold` (real time) in the bridge.
    func failOverlappingLists(hold: Duration = .milliseconds(150)) { state.withLock { $0.overlappingListsFail = hold } }
    var mostListsAtOnce: Int { state.withLock { $0.mostListsAtOnce } }
    /// The failure an overlapping list gets: the SDK's words would be withheld; the detail is what the bridge says.
    static let overlapFailure = BridgeFailure(code: "failed", message: "Overlap Title Alpha could not be listed",
                                              detail: "step=items-list vault=1/1 sdk_error=*errors.errorString words=busy")
    func setItems(_ items: [OnePasswordBridge.ItemOverview], forAccount account: String) { state.withLock { $0.itemsByAccount[account] = items } }
    /// The handles created for an account, in order.
    func handles(of account: String) -> [UInt64] {
        state.withLock { state in state.handleAccounts.filter { $0.value == account }.keys.sorted() }
    }
    /// The account a client handle was created for.
    func account(of handle: UInt64) -> String? { state.withLock { $0.handleAccounts[handle] } }
    /// The accounts of the creations asked for, in order.
    var createdAccounts: [String] { calls.compactMap { if case .create(let account, _) = $0 { account } else { nil } } }

    private func play<Value>(_ behavior: Behavior<Value>?, default fallback: () -> Result<Value, BridgeFailure>) -> Result<Value, BridgeFailure> {
        switch behavior {
        case .answer(let result)?: return result
        case .block(let gate, let result)?:
            gate.pass()
            return result
        case nil: return fallback()
        }
    }

    func createClient(account: String, deadline: Duration) -> Result<UInt64, BridgeFailure> {
        let behavior: Behavior<UInt64>? = state.withLock { state in
            state.calls.append(.create(account: account, deadline: deadline))
            if var scripted = state.createByAccount[account], !scripted.isEmpty {
                let first = scripted.removeFirst()
                state.createByAccount[account] = scripted
                return first
            }
            return state.create.isEmpty ? nil : state.create.removeFirst()
        }
        let result = play(behavior) {
            .success(state.withLock { state in
                defer { state.nextHandle += 1 }
                return state.nextHandle
            })
        }
        if case .success(let handle) = result { state.withLock { $0.handleAccounts[handle] = account } }
        return result
    }

    func releaseClient(_ handle: UInt64) {
        state.withLock { $0.calls.append(.release(handle)) }
    }

    func listItems(client: UInt64, deadline: Duration) -> Result<[OnePasswordBridge.ItemOverview], BridgeFailure> {
        typealias Plan = (behavior: Behavior<[OnePasswordBridge.ItemOverview]>?, items: [OnePasswordBridge.ItemOverview], hold: Duration?)
        let (behavior, items, hold) = state.withLock { state -> Plan in
            state.calls.append(.list(client: client, deadline: deadline))
            let account = state.handleAccounts[client]
            let items = account.flatMap { state.itemsByAccount[$0] } ?? state.defaultItems
            if let hold = state.overlappingListsFail {
                if !state.listsInFlight.isEmpty { state.overlappedLists.formUnion(state.listsInFlight + [client]) }
                state.listsInFlight.append(client)
                state.mostListsAtOnce = max(state.mostListsAtOnce, state.listsInFlight.count)
                return (nil, items, hold)
            }
            state.mostListsAtOnce = max(state.mostListsAtOnce, 1)
            if let account, var scripted = state.listByAccount[account], !scripted.isEmpty {
                let first = scripted.removeFirst()
                state.listByAccount[account] = scripted
                return (first, items, nil)
            }
            return (state.list.isEmpty ? nil : state.list.removeFirst(), items, nil)
        }
        guard let hold else { return play(behavior) { .success(items) } }
        Thread.sleep(forTimeInterval: Double(hold.components.seconds) + Double(hold.components.attoseconds) / 1e18)
        let overlapped = state.withLock { state -> Bool in
            state.listsInFlight.removeAll { $0 == client }
            return state.overlappedLists.remove(client) != nil
        }
        return overlapped ? .failure(Self.overlapFailure) : .success(items)
    }

    func itemDetails(client: UInt64, item: ItemReference, deadline: Duration) -> Result<OnePasswordBridge.ItemDetails, BridgeFailure> {
        let (behavior, details, websites) = state.withLock { state in
            state.calls.append(.details(client: client, item: item.id.rawValue, deadline: deadline))
            return (state.details.isEmpty ? nil : state.details.removeFirst(), state.defaultDetails, state.defaultWebsites)
        }
        return play(behavior) {
            .success(details ?? OnePasswordBridge.ItemDetails(
                vaultId: item.vaultID, itemId: item.itemID, title: "Example", category: "Login", websites: websites,
                username: "user@example.test", hasPassword: true, hasTotp: false))
        }
    }

    func itemPassword(client: UInt64, item: ItemReference, deadline: Duration) -> Result<ItemSecret, BridgeFailure> {
        let (behavior, password, websites) = state.withLock { state in
            state.calls.append(.password(client: client, item: item.id.rawValue, deadline: deadline))
            return (state.password.isEmpty ? nil : state.password.removeFirst(), state.defaultPassword, state.defaultWebsites)
        }
        return play(behavior) { .success(ItemSecret(websites: websites, value: SecretValue(password))) }
    }

    func itemTOTP(client: UInt64, item: ItemReference, deadline: Duration) -> Result<ItemCode, BridgeFailure> {
        let (behavior, websites) = state.withLock { state in
            state.calls.append(.totp(client: client, item: item.id.rawValue, deadline: deadline))
            return (state.totp.isEmpty ? nil : state.totp.removeFirst(), state.defaultWebsites)
        }
        return play(behavior) { .success(ItemCode(websites: websites, code: SecretValue("123456"), periodSeconds: 30)) }
    }
}

/// A clock the test moves by hand. Sleepers wake when `advance` passes their deadline.
final class ManualClock: CredentialClock, Sendable {
    private struct State {
        var now: Duration = .seconds(1_000)
        var nextID = 0
        var sleepers: [Int: (deadline: Duration, continuation: CheckedContinuation<Void, any Error>)] = [:]
        var canceledEarly: Set<Int> = []
    }

    private let state = Mutex(State())

    func now() -> Duration { state.withLock { $0.now } }

    func sleep(until deadline: Duration) async throws {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Action { case wait, wake, cancel }
                let action: Action = state.withLock { state in
                    if state.canceledEarly.remove(id) != nil { return .cancel }
                    if deadline <= state.now { return .wake }
                    state.sleepers[id] = (deadline, continuation)
                    return .wait
                }
                switch action {
                case .wait: break
                case .wake: continuation.resume()
                case .cancel: continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let continuation = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                if let sleeper = state.sleepers.removeValue(forKey: id) { return sleeper.continuation }
                state.canceledEarly.insert(id)
                return nil
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now += duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.continuation)
        }
        for continuation in due { continuation.resume() }
    }

    /// The deadlines of the sleepers waiting now, relative to `now()`.
    var pendingDelays: [Duration] {
        state.withLock { state in state.sleepers.values.map { $0.deadline - state.now }.sorted() }
    }

    /// Waits (in real time, at most 5 s) until a sleeper is due exactly `delay` from now.
    func waitForSleeper(dueIn delay: Duration) async -> Bool {
        await eventually { self.pendingDelays.contains(delay) }
    }
}

/// A lock state the test sets.
final class StandInLock: ScreenLockChecking, Sendable {
    private let locked = Mutex(false)
    func isScreenLocked() -> Bool { locked.withLock { $0 } }
    func set(_ value: Bool) { locked.withLock { $0 = value } }
}

/// The provider's event lines, captured.
final class EventLog: Sendable {
    private let lines = Mutex<[String]>([])
    func record(_ line: String) { lines.withLock { $0.append(line) } }
    var all: [String] { lines.withLock { $0 } }
}

/// A setting the test turns on and off (whether 1Password's IPC library is installed).
final class Switch: Sendable {
    private let value: Mutex<Bool>
    init(_ on: Bool) { value = Mutex(on) }
    var isOn: Bool { value.withLock { $0 } }
    func set(_ on: Bool) { value.withLock { $0 = on } }
}

/// A flag a task sets when it finishes, so a test can tell it is still waiting.
final class Flag: Sendable {
    private let value = Mutex(false)
    func set() { value.withLock { $0 = true } }
    var isSet: Bool { value.withLock { $0 } }
}

/// Polls `condition` in real time until it holds, at most `timeout` seconds.
func eventually(timeout: Double = 5, _ condition: @Sendable () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// A short real-time pause, for checking that a waiting task has not finished.
func settle() async {
    try? await Task.sleep(for: .milliseconds(60))
}

/// A provider over the stand-ins, with its own state folder holding `credentials.json`.
final class Fixture: Sendable {
    let folder: URL
    let bridge = StandInBridge()
    let clock = ManualClock()
    let lock = StandInLock()
    let events = EventLog()
    let installed = Switch(true)
    let provider: OnePasswordProvider

    static let standardConfig = #"{"version": 1, "providers": {"1password": {"account": "placeholder-account"}}}"#

    init(config: String? = Fixture.standardConfig, deadlines: OnePasswordProvider.Deadlines = .standard) {
        folder = FileManager.default.temporaryDirectory.appending(path: "offstage-1p-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let configFile = CredentialsConfigFile(stateFolder: folder)
        if let config { try? Data(config.utf8).write(to: configFile.url) }
        let installed = installed
        let events = events
        provider = OnePasswordProvider(
            config: configFile, bridge: bridge, screenLock: lock, clock: clock, matcher: RegistrableDomainMatcher(), deadlines: deadlines,
            isInstalled: { installed.isOn }, events: { events.record($0) })
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// The client of the standard account; the first operation makes it.
    var client: SharedClient {
        guard let slot = provider.slot(forAccount: placeholderAccount) else {
            Issue.record("no operation has used the account yet")
            return SharedClient(account: placeholderAccount, bridge: bridge, runner: DeadlineRunner(clock: clock), clock: clock,
                                possibleLapseAfter: .seconds(60), events: { _ in })
        }
        return slot.client
    }

    /// The item overview cache of the standard account.
    var overviews: ItemOverviewCache {
        provider.slot(forAccount: placeholderAccount)?.overviews ?? ItemOverviewCache(lifetime: .zero, clock: clock)
    }

    /// A configuration listing `accounts` (account, optional short name), in order.
    static func accountsConfig(_ accounts: [(String, String?)]) -> String {
        let entries = accounts.map { account, label in
            label.map { #"{"account": "\#(account)", "label": "\#($0)"}"# } ?? #"{"account": "\#(account)"}"#
        }
        return #"{"version": 1, "providers": {"1password": {"accounts": [\#(entries.joined(separator: ", "))]}}}"#
    }

    func writeConfig(_ text: String) {
        try? Data(text.utf8).write(to: CredentialsConfigFile(stateFolder: folder).url)
    }

    func removeConfig() {
        try? FileManager.default.removeItem(at: CredentialsConfigFile(stateFolder: folder).url)
    }
}

let loginOrigin = CredentialOrigin(scheme: "https", host: "login.example.test", port: nil)!
/// The standard account's item `vault1.itemA`, as candidates give it (qualified by the account's token, `a1`).
let itemA = CredentialItemID(rawValue: "a1.vault1.itemA")
/// The same item as the overview cache keeps it (vault and item only).
let cachedItemA = CredentialItemID(rawValue: "vault1.itemA")
let passwordRequest = SecretRequest(item: itemA, field: .password, origin: loginOrigin)

/// Runs a credential call and returns its outcome. The provider throws only `CredentialError` (typed throws); a test
/// closure's throws are untyped, so anything else is recorded as an issue.
func outcome<Value>(_ body: () async throws -> Value) async -> Result<Value, CredentialError> {
    do {
        return .success(try await body())
    } catch let error as CredentialError {
        return .failure(error)
    } catch {
        Issue.record("not a CredentialError: \(type(of: error))")
        return .failure(.failed("unexpected \(type(of: error))"))
    }
}

extension Result {
    var failure: Failure? { if case .failure(let error) = self { error } else { nil } }
    var value: Success? { if case .success(let value) = self { value } else { nil } }
}
