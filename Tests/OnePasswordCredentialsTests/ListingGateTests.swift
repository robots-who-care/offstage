import Credentials
import Foundation
import OnePasswordBridge
import Synchronization
import Testing
@testable import OnePasswordCredentials

/// The gate itself, on a clock the test moves: one holder at a time, in order, and a waiter that gives up at its
/// deadline or when canceled. Nothing here touches a bridge.
@Suite("Call gate (ofs-cel)")
struct CallGateTests {
    @Test("one holder at a time, first come first served; leaving hands the gate to the oldest waiter")
    func inOrder() async {
        let clock = ManualClock()
        let gate = CallGate(clock: clock)
        #expect(await gate.enter(until: clock.now() + .seconds(30)))
        let order = Mutex<[Int]>([])
        let second = Task {
            let entered = await gate.enter(until: clock.now() + .seconds(30))
            order.withLock { $0.append(2) }
            return entered
        }
        #expect(await eventually { gate.snapshot.waiting == 1 })
        let third = Task {
            let entered = await gate.enter(until: clock.now() + .seconds(30))
            order.withLock { $0.append(3) }
            return entered
        }
        #expect(await eventually { gate.snapshot.waiting == 2 })
        gate.leave()
        #expect(await second.value)
        #expect(gate.snapshot.held && gate.snapshot.waiting == 1)
        gate.leave()
        #expect(await third.value)
        gate.leave()
        #expect(!gate.snapshot.held && gate.snapshot.waiting == 0)
        #expect(order.withLock { $0 } == [2, 3])
        #expect(await eventually { clock.pendingDelays.isEmpty }, "a granted waiter's deadline timer is gone")
    }

    @Test("a waiter gives up at its deadline without ever holding the gate; a canceled one at once")
    func givesUp() async {
        let clock = ManualClock()
        let gate = CallGate(clock: clock)
        #expect(await gate.enter(until: clock.now() + .seconds(30)))
        let late = Task { await gate.enter(until: clock.now() + .seconds(30)) }
        #expect(await clock.waitForSleeper(dueIn: .seconds(30)))
        clock.advance(by: .seconds(30))
        #expect(await late.value == false)
        #expect(gate.snapshot.held && gate.snapshot.waiting == 0, "still the first holder's")
        let canceled = Task { await gate.enter(until: clock.now() + .seconds(30)) }
        #expect(await eventually { gate.snapshot.waiting == 1 })
        canceled.cancel()
        #expect(await canceled.value == false)
        #expect(gate.snapshot.held && gate.snapshot.waiting == 0)
        gate.leave()
        #expect(!gate.snapshot.held && gate.snapshot.waiting == 0)
        #expect(await gate.enter(until: clock.now()), "a free gate is entered at once, even at the deadline")
    }
}

/// The provider's item lists, one at a time across accounts (ofs-cel), its ready state (ofs-o8t), and the scrubbed
/// detail of a failed call, over the stand-in bridge: nothing here creates an SDK client or contacts 1Password. Account
/// names, item titles and websites are made up.
@Suite("1Password provider: one item list at a time, ready after an answer, scrubbed failure details")
struct OnePasswordListingTests {
    static let personalItem = OnePasswordSeveralAccountsTests.personalItem
    static let workItem = OnePasswordSeveralAccountsTests.workItem

    static func handle(_ fixture: Fixture, _ account: String) throws -> UInt64 {
        try #require(fixture.bridge.handles(of: account).last)
    }

    static func lists(_ fixture: Fixture, client: UInt64) -> [Duration] {
        fixture.bridge.calls.compactMap { call in
            if case .list(let handle, let deadline) = call, handle == client { deadline } else { nil }
        }
    }

    @Test("the stand-in bridge fails two item lists that overlap, as two accounts listing at once did at the sitting")
    func standInModelsTheOverlap() async {
        let bridge = StandInBridge()
        bridge.failOverlappingLists()
        async let first = Task.detached { bridge.listItems(client: 1, deadline: .seconds(30)) }.value
        async let second = Task.detached { bridge.listItems(client: 2, deadline: .seconds(30)) }.value
        let results = await [first, second]
        #expect(results.allSatisfy { $0.failure == StandInBridge.overlapFailure })
        #expect(bridge.mostListsAtOnce == 2)
        #expect(bridge.listItems(client: 1, deadline: .seconds(30)).failure == nil, "one list alone answers")
    }

    @Test("with two accounts and no kept lists, a search lists one account at a time and answers from both")
    func searchListsOneAtATime() async throws {
        let fixture = OnePasswordSeveralAccountsTests.twoAccounts()
        fixture.bridge.failOverlappingLists()
        for round in 1...3 {
            // A lock clears the kept lists, as at the sitting, so every round lists both accounts again.
            fixture.lock.set(true)
            _ = await outcome { try await fixture.provider.searchCandidates(for: loginOrigin) }
            fixture.lock.set(false)
            let search = try await fixture.provider.searchCandidates(for: loginOrigin)
            #expect(search.unanswered.isEmpty, "round \(round): \(search.unanswered.map(\.error.kind))")
            #expect(search.candidates.map(\.id) == [OnePasswordSeveralAccountsTests.personalID, OnePasswordSeveralAccountsTests.workID])
        }
        #expect(fixture.bridge.mostListsAtOnce == 1)
        let lists = fixture.bridge.calls.filter { if case .list = $0 { true } else { false } }
        #expect(lists.count == 6, "both accounts listed in every round")
    }

    @Test("item reads and secrets still run while another account's list holds the gate")
    func readsOverlapAList() async throws {
        let fixture = OnePasswordSeveralAccountsTests.twoAccounts()
        _ = try await fixture.provider.searchCandidates(for: loginOrigin)
        let gate = Gate()
        fixture.bridge.script(list: .block(gate, then: .success([Self.personalItem])), forAccount: placeholderAccount)
        let check = Task { await outcome { try await fixture.provider.check(account: placeholderAccount) } }
        #expect(await gate.waitUntilEntered())
        #expect(fixture.provider.listingGate.snapshot.held)
        let secret = await outcome {
            try await fixture.provider.resolve(SecretRequest(item: OnePasswordSeveralAccountsTests.workID, field: .password, origin: loginOrigin))
        }
        #expect(secret.value != nil, "the other account's password came while the list was held")
        let code = await outcome { try await fixture.provider.oneTimeCode(for: OnePasswordSeveralAccountsTests.workID, boundTo: loginOrigin) }
        #expect(code.value != nil)
        gate.open()
        #expect(await check.value.value == OnePasswordProvider.AccountCheck(items: 1))
        #expect(!fixture.provider.listingGate.snapshot.held && fixture.provider.listingGate.snapshot.waiting == 0)
    }

    @Test("a list that waited for the gate gets what is left of its deadline")
    func waitCountsAgainstTheDeadline() async throws {
        let fixture = OnePasswordSeveralAccountsTests.twoAccounts()
        _ = try await fixture.provider.check(account: placeholderAccount)
        _ = try await fixture.provider.check(account: secondPlaceholderAccount)
        let second = try Self.handle(fixture, secondPlaceholderAccount)
        let gate = Gate()
        fixture.bridge.script(list: .block(gate, then: .success([Self.personalItem])), forAccount: placeholderAccount)
        let first = Task { await outcome { try await fixture.provider.check(account: placeholderAccount) } }
        #expect(await gate.waitUntilEntered())
        let waiting = Task { await outcome { try await fixture.provider.check(account: secondPlaceholderAccount) } }
        #expect(await eventually { fixture.provider.listingGate.snapshot.waiting == 1 })
        // The first list's watchdog and the waiter's deadline, both 30 s.
        #expect(await eventually { fixture.clock.pendingDelays == [.seconds(30), .seconds(30)] })
        fixture.clock.advance(by: .seconds(10))
        gate.open()
        #expect(await first.value.value == OnePasswordProvider.AccountCheck(items: 1))
        #expect(await waiting.value.value == OnePasswordProvider.AccountCheck(items: 1))
        #expect(Self.lists(fixture, client: second) == [.seconds(30), .seconds(20)], "10 s waited, 20 s left for the call")
    }

    @Test("a list still waiting at its deadline gives up without reaching the bridge or retiring its client")
    func waiterGivesUpAtItsDeadline() async throws {
        let fixture = OnePasswordSeveralAccountsTests.twoAccounts()
        _ = try await fixture.provider.check(account: placeholderAccount)
        _ = try await fixture.provider.check(account: secondPlaceholderAccount)
        // Both clients go idle past the lapse margin, so their next call may wait on 1Password's panel (the approval
        // window, 60 s); a read makes the second account's client fresh again (30 s).
        fixture.clock.advance(by: .seconds(10 * 60))
        _ = try await fixture.provider.resolve(SecretRequest(item: OnePasswordSeveralAccountsTests.workID, field: .password, origin: loginOrigin))
        let second = try Self.handle(fixture, secondPlaceholderAccount)
        let gate = Gate()
        fixture.bridge.script(list: .block(gate, then: .success([Self.personalItem])), forAccount: placeholderAccount)
        let first = Task { await outcome { try await fixture.provider.check(account: placeholderAccount) } }
        #expect(await gate.waitUntilEntered())
        let waiting = Task { await outcome { try await fixture.provider.check(account: secondPlaceholderAccount) } }
        #expect(await eventually { fixture.clock.pendingDelays == [.seconds(30), .seconds(60)] })
        fixture.clock.advance(by: .seconds(30))
        #expect(await waiting.value.failure == .timedOut("another 1Password account's item list did not finish within 30 s; try again"))
        #expect(Self.lists(fixture, client: second) == [.seconds(30)], "the waiter never reached the bridge")
        let client = try #require(fixture.provider.slot(forAccount: secondPlaceholderAccount)?.client)
        #expect(client.snapshot.live == second && client.snapshot.released.isEmpty, "nothing reached the client, so it is kept")
        #expect(fixture.events.all.contains("account 2: a 1Password call waited 30 s for another account's item list and gave up"))
        gate.open()
        #expect(await first.value.value == OnePasswordProvider.AccountCheck(items: 1))
        #expect(try await fixture.provider.check(account: secondPlaceholderAccount) == OnePasswordProvider.AccountCheck(items: 1))
    }

    @Test("an account is ready only once a call on its client has succeeded: not after a creation alone, nor while its first call runs")
    func readyAfterAnAnswer() async throws {
        let fixture = Fixture()
        fixture.bridge.setDefaultItems([Self.personalItem])
        #expect(fixture.provider.state() == OnePasswordProvider.noApprovalYet)
        // The client is created, but its first call fails without retiring it: still no approval known.
        fixture.bridge.script(list: .answer(.failure(BridgeFailure(code: "failed", message: "Made Up Item failed"))))
        _ = await outcome { try await fixture.provider.check(account: placeholderAccount) }
        #expect(fixture.bridge.createCount == 1 && fixture.client.snapshot.live != nil)
        #expect(fixture.provider.state() == OnePasswordProvider.noApprovalYet)
        #expect(fixture.provider.accountStatuses().map(\.state) == [OnePasswordProvider.noApprovalYet])
        // Its next call is in flight: 1Password may be asking.
        let gate = Gate()
        fixture.bridge.script(list: .block(gate, then: .success([Self.personalItem])))
        let check = Task { await outcome { try await fixture.provider.check(account: placeholderAccount) } }
        #expect(await gate.waitUntilEntered())
        #expect(fixture.provider.state() == .needsApproval("waiting for approval in 1Password"))
        gate.open()
        #expect(await check.value.value == OnePasswordProvider.AccountCheck(items: 1))
        #expect(fixture.provider.state() == .ready)
        // A new client after a lapse is not ready until it answers either.
        fixture.bridge.script(password: .answer(.failure(BridgeFailure(code: "needs-approval", message: "invalid client id"))),
                              .answer(.failure(BridgeFailure(code: "failed", message: "Made Up Item failed"))))
        _ = await outcome { try await fixture.provider.resolve(passwordRequest) }
        #expect(fixture.bridge.createCount == 2)
        #expect(fixture.provider.state() == OnePasswordProvider.noApprovalYet)
    }

    @Test("a failed call notes the bridge's detail, scrubbed, logs it by position, and never the message")
    func failedDetail() async throws {
        let fixture = Fixture()
        let failure = BridgeFailure(code: "failed", message: "Made Up Title at https://made-up.example.test failed",
                                    detail: "step=items-list vault=2/3 sdk_error=*errors.errorString words=busy")
        fixture.bridge.script(list: .answer(.failure(failure)))
        let error = try #require(await outcome { try await fixture.provider.check(account: placeholderAccount) }.failure)
        #expect(error == .failed("1Password failed: Made Up Title at https://made-up.example.test failed"))
        let expected = "bridge=failed step=items-list vault=2/3 sdk_error=*errors.errorString words=busy"
        #expect(fixture.provider.scrubbedDetail(of: error) == expected)
        #expect(fixture.events.all.contains("account 1: a 1Password call failed (\(expected))"))
        let log = fixture.events.all.joined(separator: "\n")
        for word in ["Made Up", "made-up.example", placeholderAccount] { #expect(!log.contains(word), "\(word)") }
        #expect(fixture.provider.scrubbedDetail(of: .failed("another text")) == nil)
        #expect(fixture.provider.scrubbedDetail(of: .locked) == nil)
        // Wrappers forward it.
        let wrapped = RegisteringCredentialProvider(SelectableCredentialProvider(default: fixture.provider)) { _, _ in }
        #expect(wrapped.scrubbedDetail(of: error) == expected)
        // A refusal by the bridge itself says so; characters outside the narrow set are dropped.
        #expect(BridgeFailure(code: "bad-request", message: "x", isBadRequest: true).scrubbedDetail == "bridge=bad-request bad_request")
        #expect(BridgeFailure.scrub("step=items-list\n\"x\" <y> é") == "step=items-listx y> ")
    }

    @Test("when every account fails a search, the thrown error's detail gives each account's kind and its own detail by position")
    func everyAccountFailed() async throws {
        let fixture = OnePasswordSeveralAccountsTests.twoAccounts()
        // The same text from both accounts: each keeps its own detail.
        let message = "Made Up Title failed"
        fixture.bridge.script(list: .answer(.failure(BridgeFailure(code: "failed", message: message, detail: "step=vaults-list sdk_error=*errors.errorString"))),
                              forAccount: placeholderAccount)
        fixture.bridge.script(list: .answer(.failure(BridgeFailure(code: "failed", message: message,
                                                                   detail: "step=items-list vault=1/2 sdk_error=*fmt.wrapError>*errors.errorString ipc_return_code=-9"))),
                              forAccount: secondPlaceholderAccount)
        let error = try #require(await outcome { try await fixture.provider.searchCandidates(for: loginOrigin) }.failure)
        #expect(error == .failed("1Password failed: \(message)"))
        #expect(fixture.provider.scrubbedDetail(of: error) == "account 1 failed: bridge=failed step=vaults-list sdk_error=*errors.errorString; "
            + "account 2 failed: bridge=failed step=items-list vault=1/2 sdk_error=*fmt.wrapError>*errors.errorString ipc_return_code=-9")
        #expect(!fixture.events.all.joined(separator: "\n").contains("Made Up"))
    }
}
